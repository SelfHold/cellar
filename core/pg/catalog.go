package pg

import (
	"context"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"
)

// Catalog is what completion knows about a database.
type Catalog struct {
	Schemas     []string
	Databases   []string // of the whole server
	Relations   []*Relation
	Functions   []Function
	Types       []TypeName
	ForeignKeys []ForeignKey
}

// Relation is a table, view or sequence.
type Relation struct {
	Schema, Name string
	Kind         string // pg_class.relkind
	Columns      []CatColumn
}

// CatColumn is a column of a relation.
type CatColumn struct {
	Name, Type string
	// Generated: it cannot be written.
	Generated bool
}

// Function is a function, aggregate or procedure (overloads are one).
type Function struct {
	Schema, Name, Args string
}

// TypeName is a data type.
type TypeName struct{ Schema, Name string }

// ForeignKey links columns of two relations, pairwise.
type ForeignKey struct {
	Schema, Table       string
	Columns             []string
	RefSchema, RefTable string
	RefColumns          []string
}

const (
	// An older catalog is still used, and loaded again behind it.
	catalogTTL = time.Minute
	// After a failed load the next one waits.
	catalogRetry = 10 * time.Second
	// How long completion waits for the first load before it answers
	// with keywords only.
	catalogWait    = 1500 * time.Millisecond
	catalogTimeout = 30 * time.Second
)

// catalogEntry is guarded by Manager.mu.
type catalogEntry struct {
	cat     *Catalog
	stale   time.Time // when to load again
	loading chan struct{}
	dirty   bool // changed while loading
}

// catalog returns the cached catalog of a database, starting a load when
// it is missing or old. nil: not there (yet).
func (m *Manager) catalog(ctx context.Context, connID, db string) *Catalog {
	key := poolKey{connID, db}
	m.mu.Lock()
	e := m.catalogs[key]
	if e == nil {
		e = &catalogEntry{}
		m.catalogs[key] = e
	}
	if e.loading == nil && time.Now().After(e.stale) {
		e.loading = make(chan struct{})
		e.dirty = false
		go m.loadInto(e, key)
	}
	cat, loading := e.cat, e.loading
	m.mu.Unlock()
	if cat != nil || loading == nil {
		return cat
	}
	t := time.NewTimer(catalogWait)
	defer t.Stop()
	select {
	case <-loading:
	case <-t.C:
	case <-ctx.Done():
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	return e.cat
}

func (m *Manager) loadInto(e *catalogEntry, key poolKey) {
	ctx, cancel := context.WithTimeout(context.Background(), catalogTimeout)
	defer cancel()
	var cat *Catalog
	err := m.Acquire(ctx, key.conn, key.db, func(c *pgx.Conn) (err error) {
		cat, err = loadCatalog(ctx, c)
		return err
	})
	m.mu.Lock()
	defer m.mu.Unlock()
	if err == nil {
		e.cat = cat
		e.stale = time.Now().Add(catalogTTL)
		if e.dirty {
			e.stale = time.Time{}
		}
	} else {
		e.stale = time.Now().Add(catalogRetry)
	}
	close(e.loading)
	e.loading = nil
}

// ForgetCatalog makes completion load the connection's catalogs again;
// the old ones serve until then.
func (m *Manager) ForgetCatalog(connID string) {
	m.mu.Lock()
	defer m.mu.Unlock()
	for k, e := range m.catalogs {
		if k.conn == connID {
			e.stale = time.Time{}
			e.dirty = true
		}
	}
}

// changesCatalog tells from a command tag whether objects may have
// changed. COMMIT and ROLLBACK publish or undo what came before; DO and
// CALL can run anything.
func changesCatalog(tag string) bool {
	w, _, _ := strings.Cut(tag, " ")
	switch w {
	case "CREATE", "ALTER", "DROP", "COMMIT", "ROLLBACK", "DO", "CALL", "IMPORT":
		return true
	}
	return false
}

func loadCatalog(ctx context.Context, c *pgx.Conn) (*Catalog, error) {
	cat := &Catalog{}
	each := func(sql string, scan func(pgx.Rows) error) error {
		rows, err := c.Query(ctx, sql)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			if err := scan(rows); err != nil {
				return err
			}
		}
		return rows.Err()
	}
	const visible = `n.nspname NOT LIKE 'pg\_toast%' AND n.nspname NOT LIKE 'pg\_temp\_%'`
	err := each(`SELECT n.nspname::text FROM pg_namespace n WHERE `+visible+` ORDER BY 1`, func(r pgx.Rows) error {
		var s string
		err := r.Scan(&s)
		cat.Schemas = append(cat.Schemas, s)
		return err
	})
	if err != nil {
		return nil, err
	}
	err = each(`SELECT datname::text FROM pg_database ORDER BY datistemplate, datname`, func(r pgx.Rows) error {
		var s string
		err := r.Scan(&s)
		cat.Databases = append(cat.Databases, s)
		return err
	})
	if err != nil {
		return nil, err
	}
	rels := map[int64]*Relation{}
	err = each(`SELECT c.oid::int8, n.nspname::text, c.relname::text, c.relkind::text
		FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
		WHERE c.relkind IN ('r','v','m','S','f','p') AND `+visible+`
		AND NOT c.relispartition
		ORDER BY c.relname, n.nspname`, func(r pgx.Rows) error {
		var oid int64
		rel := &Relation{}
		err := r.Scan(&oid, &rel.Schema, &rel.Name, &rel.Kind)
		rels[oid] = rel
		cat.Relations = append(cat.Relations, rel)
		return err
	})
	if err != nil {
		return nil, err
	}
	generated := "a.attgenerated <> ''"
	if Major(c) < 12 {
		generated = "false"
	}
	err = each(`SELECT a.attrelid::int8, a.attname::text, format_type(a.atttypid, a.atttypmod), `+generated+`
		FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid JOIN pg_namespace n ON n.oid = c.relnamespace
		WHERE a.attnum > 0 AND NOT a.attisdropped AND c.relkind IN ('r','v','m','f','p') AND `+visible+`
		AND NOT c.relispartition
		ORDER BY a.attrelid, a.attnum`, func(r pgx.Rows) error {
		var oid int64
		var col CatColumn
		err := r.Scan(&oid, &col.Name, &col.Type, &col.Generated)
		if rel := rels[oid]; rel != nil {
			rel.Columns = append(rel.Columns, col)
		}
		return err
	})
	if err != nil {
		return nil, err
	}
	// Functions people call: no operator or type internals.
	err = each(`SELECT n.nspname::text, p.proname::text, min(pg_get_function_identity_arguments(p.oid))
		FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
		WHERE `+visible+` AND n.nspname <> 'information_schema'
		AND p.prorettype NOT IN ('internal'::regtype, 'cstring'::regtype, 'trigger'::regtype)
		AND NOT ('internal'::regtype = ANY(p.proargtypes::oid[]) OR 'cstring'::regtype = ANY(p.proargtypes::oid[]))
		AND (n.nspname <> 'pg_catalog' OR NOT EXISTS (SELECT 1 FROM pg_operator o WHERE o.oprcode = p.oid)
			OR p.proname IN ('starts_with', 'timezone'))
		GROUP BY 1, 2 ORDER BY 2, 1`, func(r pgx.Rows) error {
		var f Function
		err := r.Scan(&f.Schema, &f.Name, &f.Args)
		cat.Functions = append(cat.Functions, f)
		return err
	})
	if err != nil {
		return nil, err
	}
	// Built-in types under the names SQL uses (integer, not int4).
	err = each(`SELECT n.nspname::text, CASE WHEN n.nspname = 'pg_catalog' THEN format_type(t.oid, NULL) ELSE t.typname::text END
		FROM pg_type t JOIN pg_namespace n ON n.oid = t.typnamespace
		WHERE `+visible+` AND n.nspname <> 'information_schema' AND t.typtype IN ('b','e','d','c','r','m')
		AND t.typelem = 0 AND t.typname !~ '^_'
		AND (t.typrelid = 0 OR (SELECT cl.relkind FROM pg_class cl WHERE cl.oid = t.typrelid) = 'c')
		ORDER BY 2, 1`, func(r pgx.Rows) error {
		var t TypeName
		err := r.Scan(&t.Schema, &t.Name)
		cat.Types = append(cat.Types, t)
		return err
	})
	if err != nil {
		return nil, err
	}
	const names = `(SELECT array_agg(a.attname::text ORDER BY k.ord) FROM unnest(%KEY%) WITH ORDINALITY AS k(num, ord)
		JOIN pg_attribute a ON a.attrelid = %REL% AND a.attnum = k.num)`
	cols := func(key, rel string) string { return strings.NewReplacer("%KEY%", key, "%REL%", rel).Replace(names) }
	err = each(`SELECT n.nspname::text, c.relname::text, `+cols("co.conkey", "co.conrelid")+`,
		rn.nspname::text, rc.relname::text, `+cols("co.confkey", "co.confrelid")+`
		FROM pg_constraint co
		JOIN pg_class c ON c.oid = co.conrelid JOIN pg_namespace n ON n.oid = c.relnamespace
		JOIN pg_class rc ON rc.oid = co.confrelid JOIN pg_namespace rn ON rn.oid = rc.relnamespace
		WHERE co.contype = 'f' ORDER BY co.conname`, func(r pgx.Rows) error {
		var f ForeignKey
		err := r.Scan(&f.Schema, &f.Table, &f.Columns, &f.RefSchema, &f.RefTable, &f.RefColumns)
		cat.ForeignKeys = append(cat.ForeignKeys, f)
		return err
	})
	if err != nil {
		return nil, err
	}
	return cat, nil
}
