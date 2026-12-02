package pg

import (
	"context"
	"slices"
	"strings"
	"unicode/utf16"
	"unicode/utf8"

	"github.com/SelfHold/cellar/core/rpc/pb"
)

// maxCompletions is how many suggestions a reply holds.
const maxCompletions = 100

// Complete suggests what can be typed at the cursor. A database that
// does not answer is no error: keywords are suggested without it.
func (m *Manager) Complete(ctx context.Context, r *pb.CompleteRequest) *pb.CompleteReply {
	return Suggest(m.catalog(ctx, r.ConnectionId, r.Database), r.Schema, r.Sql, int(r.Cursor), r.Explicit)
}

// Suggest works out the completions of sql at cursor (UTF-16 offset).
// cat may be nil; schema is searched before public. Unless explicit, it
// stays silent until something is typed.
func Suggest(cat *Catalog, schema, sql string, cursor int, explicit bool) *pb.CompleteReply {
	at := utf16ToByte(sql, cursor)
	reply := &pb.CompleteReply{Start: int32(ByteToUTF16(sql, at)), End: int32(ByteToUTF16(sql, at))}
	s := &suggester{scope: scope{cat: cat}}
	for _, p := range []string{schema, "public", "pg_catalog"} {
		if p != "" && !slices.Contains(s.path, p) {
			s.path = append(s.path, p)
		}
	}

	// The statement at the cursor, and the identifier being typed.
	toks := lex(sql)
	first, last := 0, len(toks)
	for i, t := range toks {
		if t.kind == tokPunct && t.text == ";" {
			if t.end <= at {
				first = i + 1
			} else if t.start >= at {
				last = i
				break
			}
		}
	}
	toks = toks[first:last]
	start, end := at, at
	typed := -1
	for i, t := range toks {
		if t.start >= at || t.end < at || t.end == at && t.closed && t.kind != tokWord && t.kind != tokNumber {
			continue
		}
		switch t.kind {
		case tokString, tokComment, tokNumber:
			return reply
		case tokWord:
			start, typed = t.start, i
			s.prefix = sql[start:at]
		case tokQuoted:
			start, typed = t.start, i
			s.quoted = true
			s.prefix = strings.ReplaceAll(sql[start+1:at], `""`, `"`)
			if t.closed {
				end = t.end
			}
		}
	}
	if typed >= 0 {
		toks = slices.Delete(slices.Clone(toks), typed, typed+1)
	}
	reply.Start, reply.End = int32(ByteToUTF16(sql, start)), int32(ByteToUTF16(sql, end))

	// A database name typed without its quotes: my-data is one name.
	if !s.quoted {
		n := 0
		for n < len(toks) && toks[n].start < start {
			n++
		}
		if from := hyphenated(toks[:n], start); from < n {
			start = toks[from].start
			s.prefix = sql[start:at]
			toks = slices.Delete(slices.Clone(toks), from, n)
			reply.Start = int32(ByteToUTF16(sql, start))
		}
	}

	// The qualifier: "s." or "s.t." right before.
	k := 0
	for k < len(toks) && toks[k].start < start {
		k++
	}
	var qual []string
	for j := k - 1; j >= 1 && toks[j].kind == tokPunct && toks[j].text == "." && toks[j-1].ident(); j -= 2 {
		qual = append([]string{toks[j-1].name()}, qual...)
	}
	if n := len(qual); n > 0 {
		toks = slices.Delete(slices.Clone(toks), k-2*n, k)
	} else if k > 0 && toks[k-1].kind == tokPunct && toks[k-1].text == "." {
		return reply // (expression).attribute
	}
	if len(qual) == 0 && s.prefix == "" && !s.quoted && !explicit {
		return reply
	}
	s.b, s.pos = nest(toks, start)
	s.qual = qual
	// DELETE TABLE: what is meant is DROP TABLE, so DELETE goes too.
	if s.b.parent == nil && s.pos == 1 && s.b.word(0) == "delete" && s.insteadOfDelete() {
		start = s.b.items[0].start
		reply.Start = int32(ByteToUTF16(sql, start))
	} else {
		s.suggest()
	}
	reply.Items = s.ranked()
	return reply
}

// databaseStatements are the statements that name a database after the
// word DATABASE.
var databaseStatements = wordSet("create alter drop delete grant revoke comment reindex")

// afterDatabase reports whether the last word is DATABASE, or the
// IF EXISTS that may follow it.
func afterDatabase(n int, word func(int) string) bool {
	if n == 0 || !databaseStatements[word(0)] {
		return false
	}
	if word(n-1) == "exists" && word(n-2) == "if" {
		n -= 2
	}
	return word(n-1) == "database"
}

// hyphenated finds where the database name starts that the last tokens
// are parts of; len(toks) when they are not.
func hyphenated(toks []token, end int) int {
	i := len(toks)
	for i > 0 && toks[i-1].end == end && (toks[i-1].kind == tokWord || toks[i-1].kind == tokNumber || toks[i-1].text == "-") {
		i--
		end = toks[i].start
	}
	word := func(j int) string {
		if j < 0 {
			return ""
		}
		return toks[j].word()
	}
	if i < len(toks) && toks[i].kind == tokWord && afterDatabase(i, word) {
		return i
	}
	return len(toks)
}

// insteadOfDelete suggests DROP for the objects DELETE does not delete.
func (s *suggester) insteadOfDelete() bool {
	p := strings.ToLower(s.prefix)
	if s.quoted || p == "" || strings.HasPrefix("from", p) {
		return false
	}
	for _, w := range strings.Split("DATABASE, TABLE, SCHEMA, VIEW, MATERIALIZED VIEW, INDEX, SEQUENCE, TYPE, FUNCTION, ROLE, USER", ", ") {
		if strings.HasPrefix(strings.ToLower(w), p) {
			text := s.kw("DROP " + w)
			s.out = append(s.out, suggestion{&pb.Completion{Kind: pb.Completion_KEYWORD, Label: text, Insert: text}, w, 0})
		}
	}
	return len(s.out) > 0
}

func (s *suggester) databases(prio int) {
	if s.cat == nil {
		return
	}
	for _, n := range s.cat.Databases {
		s.add(pb.Completion_DATABASE, prio, n, "database", s.ident(n), 0)
	}
}

type suggestion struct {
	item  *pb.Completion
	match string // what the prefix is compared with
	prio  int    // smaller is better
}

type suggester struct {
	scope
	prefix string
	quoted bool // the prefix starts with a double quote
	qual   []string
	b      *block
	pos    int // items of b before the cursor
	out    []suggestion
}

func (s *suggester) add(kind pb.Completion_Kind, prio int, label, detail, insert string, back int) {
	s.out = append(s.out, suggestion{&pb.Completion{Kind: kind, Label: label, Detail: detail, Insert: insert, CaretBack: int32(back)}, label, prio})
}

func (s *suggester) ident(n string) string {
	if s.quoted {
		return `"` + strings.ReplaceAll(n, `"`, `""`) + `"`
	}
	return Ident(n)
}

// kw writes a keyword the way the user types: lower case stays lower.
func (s *suggester) kw(w string) string {
	if s.prefix != "" && s.prefix == strings.ToLower(s.prefix) {
		return strings.ToLower(w)
	}
	return w
}

func (s *suggester) keywords(prio int, list string) {
	if s.quoted {
		return
	}
	for _, w := range strings.Split(list, ",") {
		w = s.kw(strings.TrimSpace(w))
		s.add(pb.Completion_KEYWORD, prio, w, "", w, 0)
	}
}

// template adds a piece of a query; "|" marks the caret.
func (s *suggester) template(prio int, label, text string) {
	if s.quoted {
		return
	}
	text = s.kw(text)
	before, after, _ := strings.Cut(text, "|")
	s.add(pb.Completion_TEMPLATE, prio, s.kw(label), "", before+after, utf16Len(after))
}

const (
	afterTable = "WHERE, JOIN, LEFT JOIN, RIGHT JOIN, INNER JOIN, FULL JOIN, CROSS JOIN, LEFT JOIN LATERAL, ON, USING, GROUP BY, ORDER BY, LIMIT, OFFSET, HAVING, WINDOW, UNION, UNION ALL, INTERSECT, EXCEPT, RETURNING, SET, AS, FOR UPDATE, TABLESAMPLE"
	exprWords  = "AND, OR, NOT, IN, IS NULL, IS NOT NULL, IS DISTINCT FROM, LIKE, ILIKE, BETWEEN, EXISTS, CASE, WHEN, THEN, ELSE, END, NULL, TRUE, FALSE, ANY, ALL, ARRAY, CAST, INTERVAL, OVER, PARTITION BY, FILTER, COLLATE, AT TIME ZONE, CURRENT_DATE, CURRENT_TIMESTAMP, CURRENT_USER"
	clauses    = "FROM, WHERE, GROUP BY, ORDER BY, HAVING, LIMIT, OFFSET, UNION, UNION ALL, INTERSECT, EXCEPT, RETURNING, AS, ASC, DESC, NULLS FIRST, NULLS LAST, JOIN, LEFT JOIN, ON CONFLICT, DO NOTHING, DO UPDATE SET, VALUES, SET, SELECT, DISTINCT, FOR UPDATE"
	statements = "SELECT, INSERT INTO, UPDATE, DELETE FROM, WITH, CREATE TABLE, CREATE VIEW, CREATE INDEX, CREATE SCHEMA, CREATE TYPE, CREATE FUNCTION, ALTER TABLE, CREATE DATABASE, ALTER DATABASE, DROP DATABASE, DROP SCHEMA, DROP TABLE, DROP VIEW, DROP INDEX, TRUNCATE, BEGIN, COMMIT, ROLLBACK, SAVEPOINT, EXPLAIN, EXPLAIN ANALYZE, VALUES, MERGE INTO, GRANT, REVOKE, SET, SHOW, ANALYZE, VACUUM, REINDEX, REFRESH MATERIALIZED VIEW, COMMENT ON, COPY, CALL, DO, LISTEN, NOTIFY"
	ddlWords   = "TABLE, VIEW, MATERIALIZED VIEW, INDEX, UNIQUE INDEX, SCHEMA, SEQUENCE, TYPE, DOMAIN, FUNCTION, PROCEDURE, TRIGGER, EXTENSION, ROLE, USER, DATABASE, TEMPORARY, OR REPLACE, IF EXISTS, IF NOT EXISTS, CONCURRENTLY, ADD COLUMN, DROP COLUMN, ALTER COLUMN, RENAME TO, RENAME COLUMN, ADD CONSTRAINT, DROP CONSTRAINT, OWNER TO, SET DEFAULT, DROP DEFAULT, SET NOT NULL, DROP NOT NULL, PRIMARY KEY, FOREIGN KEY, REFERENCES, UNIQUE, CHECK, DEFAULT, NOT NULL, GENERATED ALWAYS AS IDENTITY, ON DELETE CASCADE, ON DELETE SET NULL, ON UPDATE CASCADE, CASCADE, RESTRICT, USING, ON, AS"
)

// clauseWords are the words that decide what may follow them.
var clauseWords = wordSet(`select from join where on and or having by set into update table view index sequence schema returning
	values using call limit offset when then else truncate references type as with`)

func (s *suggester) suggest() {
	if len(s.qual) > 0 {
		s.qualified()
		return
	}
	b, i := s.b, s.pos
	prev := b.word(i - 1)
	afterComma := b.punct(i-1) == ","
	// The clause the cursor is in.
	clause, clauseAt := "", -1
	for j := i - 1; j >= 0; j-- {
		w := b.word(j)
		if w == "from" && b.word(j-1) == "distinct" && (b.word(j-2) == "is" || b.word(j-2) == "not") {
			continue
		}
		if clauseWords[w] {
			clause, clauseAt = w, j
			break
		}
	}
	first := b.word(0)
	ddl := first == "create" || first == "alter" || first == "drop"

	if b.parent == nil {
		switch {
		case afterDatabase(i, b.word):
			if first != "create" { // a new name
				s.databases(0)
			}
			if first == "drop" && prev == "database" {
				s.keywords(1, "IF EXISTS")
			}
			return
		case first == "create" && b.word(1) == "database":
			if prev == "template" || prev == "" && b.punct(i-1) == "=" && b.word(i-2) == "template" {
				s.databases(0)
				return
			}
			s.keywords(0, "WITH, OWNER, TEMPLATE, ENCODING, LOCALE, TABLESPACE, CONNECTION LIMIT")
			return
		case first == "drop" && b.word(1) == "database":
			s.keywords(0, "WITH (FORCE)")
			return
		case first == "alter" && b.word(1) == "database" && i == 3:
			s.keywords(0, "RENAME TO, OWNER TO, SET, RESET, SET TABLESPACE, WITH, CONNECTION LIMIT")
			return
		case first == "delete" && i == 1:
			s.keywords(0, "FROM")
			return
		case first == "reindex" && i == 1:
			s.keywords(0, "TABLE, INDEX, SCHEMA, DATABASE, SYSTEM")
			return
		case prev == "on" && (first == "grant" || first == "revoke" || first == "comment"):
			s.keywords(0, "TABLE, DATABASE, SCHEMA, SEQUENCE, FUNCTION, TYPE, VIEW, MATERIALIZED VIEW, COLUMN, ALL TABLES IN SCHEMA")
			s.relations(1, "")
			return
		}
	}
	if b.punct(i-1) == "::" {
		s.types(0)
		return
	}
	switch {
	case i == 0 && b.parent == nil:
		s.statementStart()
		return
	case i == 0:
		s.inParens()
		return
	case prev == "explain" || prev == "analyze" && first == "explain":
		s.statementStart()
		return
	case first == "with" && clause != "select" && (b.child(i-1) != nil || prev == "as"):
		s.keywords(0, "SELECT, INSERT INTO, UPDATE, DELETE FROM, AS, MATERIALIZED, NOT MATERIALIZED")
		return
	}
	switch clause {
	case "as":
		if prev == "as" {
			if ddl {
				s.statementStart()
			} else if p := b.parent; p != nil && p.word(b.parentPos-1) == "cast" {
				s.types(0)
			}
			return // a new name
		}
		// After "expr AS name": whatever the clause around it allows.
		for j := clauseAt - 1; j >= 0; j-- {
			if w := b.word(j); w != "as" && clauseWords[w] {
				clause, clauseAt = w, j
				break
			}
		}
	case "with":
		return
	}
	switch clause {
	case "from", "join", "into", "update", "table", "truncate", "references", "using", "view", "index", "sequence":
		fresh := clauseAt == i-1 || prev == "only" || prev == "lateral" || prev == "exists" || afterComma
		if clause == "using" && first == "create" {
			s.keywords(0, "BTREE, HASH, GIN, GIST, BRIN")
			return
		}
		if fresh && (first != "create" || clause != "table" && clause != "view" && clause != "index") {
			if afterComma && ddl && clause == "table" && first == "alter" {
				s.keywords(0, ddlWords)
				return
			}
			s.relations(0, clause)
			s.keywords(3, "ONLY, LATERAL, IF EXISTS, IF NOT EXISTS, CONCURRENTLY, UNNEST")
			if clause == "from" || clause == "join" {
				s.functions(4)
				s.templateSubquery()
			}
			return
		}
		switch {
		case ddl:
			s.keywords(0, ddlWords)
			if first == "alter" {
				s.columns(1)
				s.types(3)
			}
		case clause == "into":
			s.insertColumns()
			s.keywords(1, "VALUES, SELECT, DEFAULT VALUES, ON CONFLICT, RETURNING, OVERRIDING SYSTEM VALUE")
		case clause == "update":
			s.keywords(0, "SET, AS")
		default:
			s.keywords(0, afterTable)
			s.keywords(1, "DISTINCT, ASC, DESC, NOWAIT, SKIP LOCKED")
		}
		return
	case "schema":
		s.schemas(0)
		return
	case "type":
		s.types(0)
		s.keywords(1, ddlWords)
		return
	case "call":
		s.functions(0)
		s.schemas(1)
		return
	case "set":
		// UPDATE t SET column = ..., column = ...
		if prev == "set" || afterComma {
			if first == "set" {
				return
			}
			s.ownColumns(0)
			return
		}
	case "on":
		if first == "create" {
			if prev == "on" {
				s.relations(0, "on")
				return
			}
			s.keywords(0, ddlWords)
			return
		}
		if prev == "on" {
			if b.word(i-2) == "insert" || first == "insert" {
				s.keywords(0, "CONFLICT")
			}
			s.joinConditions()
		}
	case "":
		if ddl {
			s.keywords(0, ddlWords)
			s.types(2)
			return
		}
		if first == "grant" || first == "revoke" || first == "comment" || first == "refresh" || first == "copy" {
			s.keywords(0, "ON, TO, FROM, IS, SELECT, INSERT, UPDATE, DELETE, ALL PRIVILEGES, ALL TABLES IN SCHEMA, TABLE, COLUMN, VIEW, MATERIALIZED VIEW")
			s.relations(1, "")
			return
		}
	case "limit", "offset":
		s.keywords(0, "LIMIT, OFFSET, ALL, FOR UPDATE, UNION, UNION ALL")
	}
	s.expression()
}

// statementStart suggests whole statements.
func (s *suggester) statementStart() {
	s.keywords(0, statements)
	s.template(1, "SELECT * FROM …", "SELECT * FROM |")
	s.template(1, "SELECT * FROM … LIMIT 100", "SELECT * FROM | LIMIT 100;")
	s.template(1, "SELECT count(*) FROM …", "SELECT count(*) FROM |")
	s.template(1, "SELECT … GROUP BY … ORDER BY", "SELECT |, count(*)\nFROM \nGROUP BY 1\nORDER BY 2 DESC;")
	s.template(1, "INSERT INTO … VALUES", "INSERT INTO | () VALUES ();")
	s.template(1, "UPDATE … SET … WHERE", "UPDATE | SET  WHERE ;")
	s.template(1, "DELETE FROM … WHERE", "DELETE FROM | WHERE ;")
	s.template(1, "WITH … AS (SELECT …)", "WITH | AS (\n  SELECT \n)\nSELECT * FROM ;")
	s.template(1, "CREATE TABLE … (…)", "CREATE TABLE | (\n  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY\n);")
	s.template(1, "CREATE INDEX … ON", "CREATE INDEX ON | ();")
	s.template(1, "ALTER TABLE … ADD COLUMN", "ALTER TABLE | ADD COLUMN ;")
}

func (s *suggester) templateSubquery() {
	s.template(5, "(SELECT …)", "(SELECT |)")
}

// inParens suggests the first thing between parentheses.
func (s *suggester) inParens() {
	p, at := s.b.parent, s.b.parentPos
	switch before := p.word(at - 1); {
	case before == "from" || before == "join" || before == "as" || before == "lateral" || before == "exists":
		s.keywords(0, "SELECT, WITH, VALUES")
		return
	case before == "in" || before == "any" || before == "all":
		s.keywords(0, "SELECT")
	case before == "using" && p.word(0) != "create":
		s.columns(0)
		return
	}
	switch p.word(0) {
	case "insert":
		// INSERT INTO t (|): the target's columns; not VALUES (|).
		for j := range at {
			if w := p.word(j); w == "values" || w == "select" || w == "conflict" {
				s.expression()
				return
			}
		}
		s.ownColumns(0)
		return
	case "create":
		if p.word(1) == "table" || p.word(2) == "table" {
			s.keywords(0, "CONSTRAINT, PRIMARY KEY, FOREIGN KEY, UNIQUE, CHECK, LIKE")
			return
		}
	}
	s.keywords(4, "SELECT")
	s.expression()
}

// expression suggests what a value can be made of.
func (s *suggester) expression() {
	b := s.b
	// Column definitions: CREATE TABLE t (name type ...).
	if p := b.parent; p != nil && p.word(0) == "create" && (p.word(1) == "table" || p.word(2) == "table") {
		if b.punct(s.pos-1) == "," {
			s.keywords(0, "CONSTRAINT, PRIMARY KEY, FOREIGN KEY, UNIQUE, CHECK")
			return
		}
		s.types(0)
		s.keywords(1, ddlWords)
		return
	}
	// The other column names of INSERT INTO t (a, |).
	if p := b.parent; p != nil && p.word(0) == "insert" && p.ident(b.parentPos-1) && !endsTable[p.word(b.parentPos-1)] && p.word(b.parentPos-1) != "conflict" {
		isList := true
		for j := range b.parentPos {
			if w := p.word(j); w == "values" || w == "select" {
				isList = false
			}
		}
		if isList {
			s.ownColumns(0)
			return
		}
	}
	s.columns(0)
	s.aliases(1)
	s.keywords(2, exprWords)
	s.keywords(2, clauses)
	s.functions(3)
	if len(s.visible(b)) == 0 {
		s.relations(5, "")
	}
	if p := s.b.word(s.pos - 1); p != "select" {
		return
	}
	// SELECT |: every column at once.
	var names []string
	srcs := s.visibleOwn()
	for _, src := range srcs {
		for _, c := range src.columns {
			n := Ident(c.Name)
			if len(srcs) > 1 {
				n = Ident(src.label()) + "." + n
			}
			names = append(names, n)
		}
	}
	if len(names) > 1 && !s.quoted {
		text := strings.Join(names, ", ")
		s.out = append(s.out, suggestion{&pb.Completion{Kind: pb.Completion_TEMPLATE, Label: "* → all columns", Detail: short(text), Insert: text}, "all columns", 1})
	}
}

func (s *suggester) visibleOwn() []source { return s.sources(s.b, 0) }

// qualified suggests what follows "alias.", "schema." or "schema.table.".
func (s *suggester) qualified() {
	last := s.qual[len(s.qual)-1]
	if len(s.qual) >= 2 {
		if r := s.relation(s.qual[len(s.qual)-2], last); r != nil {
			s.columnsOf(r.Columns, r.Name, 0)
		}
		return
	}
	seen := false
	for _, src := range s.visible(s.b) {
		if src.label() == last {
			s.columnsOf(src.columns, "", 0)
			seen = true
			break
		}
	}
	// excluded.column in ON CONFLICT DO UPDATE; new / old have no scope here.
	if last == "excluded" && s.b.word(0) == "insert" {
		s.ownColumns(0)
		return
	}
	if s.cat == nil {
		return
	}
	if slices.Contains(s.cat.Schemas, last) {
		for _, r := range s.cat.Relations {
			if r.Schema == last {
				s.relationItem(r, 1, false)
			}
		}
		for _, f := range s.cat.Functions {
			if f.Schema == last {
				s.functionItem(f, 2)
			}
		}
		for _, t := range s.cat.Types {
			if t.Schema == last {
				s.add(pb.Completion_TYPE, 3, t.Name, "", s.ident(t.Name), 0)
			}
		}
		return
	}
	if !seen {
		// "table." while the statement does not name the table yet.
		if r := s.relation("", last); r != nil {
			s.columnsOf(r.Columns, "", 0)
		}
	}
}

func (s *suggester) columnsOf(cols []CatColumn, from string, prio int) {
	for _, c := range cols {
		detail := c.Type
		if from != "" {
			detail = strings.TrimSpace(detail + " · " + from)
		}
		s.add(pb.Completion_COLUMN, prio, c.Name, detail, s.ident(c.Name), 0)
	}
}

// columns suggests the columns of every visible table. A name that
// several tables of the statement have is suggested with its table.
func (s *suggester) columns(prio int) {
	srcs := s.visible(s.b)
	count := map[string]int{}
	for _, src := range srcs {
		for _, c := range src.columns {
			count[c.Name]++
		}
	}
	for _, src := range srcs {
		for _, c := range src.columns {
			insert := s.ident(c.Name)
			if count[c.Name] > 1 && !s.quoted {
				insert = Ident(src.label()) + "." + insert
			}
			s.add(pb.Completion_COLUMN, prio, c.Name, strings.TrimSpace(c.Type+" · "+src.label()), insert, 0)
		}
	}
}

// ownColumns suggests the columns of the table a statement writes.
func (s *suggester) ownColumns(prio int) {
	for b := s.b; b != nil; b = b.parent {
		if srcs := s.sources(b, 0); len(srcs) > 0 {
			s.columnsOf(srcs[0].columns, "", prio)
			return
		}
	}
}

func (s *suggester) aliases(prio int) {
	for _, src := range s.visible(s.b) {
		if l := src.label(); l != "" {
			detail := ""
			if src.alias != "" {
				detail = src.name
			}
			s.add(pb.Completion_ALIAS, prio, l, detail, s.ident(l), 0)
		}
	}
}

func (s *suggester) relations(prio int, clause string) {
	for _, c := range s.ctes(s.b, 0) {
		s.add(pb.Completion_ALIAS, prio, c.name, "WITH", s.ident(c.name), 0)
	}
	s.schemas(prio + 2)
	if s.cat == nil {
		return
	}
	for _, r := range s.cat.Relations {
		p := prio
		onPath := slices.Contains(s.path, r.Schema)
		switch r.Schema {
		case "pg_catalog":
			// Hundreds of them: only when asked for.
			if !strings.HasPrefix(strings.ToLower(s.prefix), "pg") {
				continue
			}
			p += 2
		case "information_schema":
			continue
		default:
			if !onPath {
				p++
			}
		}
		if clause == "sequence" && r.Kind != "S" || clause == "view" && r.Kind != "v" && r.Kind != "m" {
			continue
		}
		if r.Kind == "S" && (clause == "into" || clause == "update" || clause == "references" || clause == "join") {
			continue
		}
		s.relationItem(r, p, !onPath || s.relation("", r.Name) != r)
	}
}

func (s *suggester) relationItem(r *Relation, prio int, withSchema bool) {
	kind := pb.Completion_TABLE
	switch r.Kind {
	case "v", "m":
		kind = pb.Completion_VIEW
	case "S":
		kind = pb.Completion_SEQUENCE
		prio++
	}
	insert := s.ident(r.Name)
	if withSchema {
		insert = s.ident(r.Schema) + "." + insert
	}
	s.add(kind, prio, r.Name, r.Schema, insert, 0)
}

func (s *suggester) schemas(prio int) {
	if s.cat == nil {
		return
	}
	for _, n := range s.cat.Schemas {
		s.add(pb.Completion_SCHEMA, prio, n, "schema", s.ident(n), 0)
	}
}

func (s *suggester) functions(prio int) {
	if s.cat == nil || s.quoted && s.prefix == "" {
		return
	}
	for _, f := range s.cat.Functions {
		p := prio
		if f.Schema == "pg_catalog" {
			// Thousands of them: only when something is typed.
			if s.prefix == "" {
				continue
			}
			if strings.HasPrefix(f.Name, "pg_") {
				p++
			}
		}
		s.functionItem(f, p)
	}
}

func (s *suggester) functionItem(f Function, prio int) {
	insert := s.ident(f.Name)
	if len(s.qual) == 0 && !slices.Contains(s.path, f.Schema) {
		insert = s.ident(f.Schema) + "." + insert
	}
	s.add(pb.Completion_FUNCTION, prio, f.Name, "("+short(f.Args)+")", insert+"()", 1)
}

func (s *suggester) types(prio int) {
	if s.cat == nil {
		return
	}
	for _, t := range s.cat.Types {
		insert := t.Name // built-in names may have spaces: never quoted
		p := prio + 1
		if t.Schema != "pg_catalog" {
			p = prio
			insert = s.ident(t.Name)
			if !slices.Contains(s.path, t.Schema) {
				insert = s.ident(t.Schema) + "." + insert
			}
		}
		s.add(pb.Completion_TYPE, p, t.Name, t.Schema, insert, 0)
	}
}

// joinConditions suggests ON conditions from the foreign keys between
// the table just joined and the ones before it.
func (s *suggester) joinConditions() {
	if s.cat == nil || s.quoted {
		return
	}
	before := &block{items: s.b.items[:s.pos], parent: s.b.parent, parentPos: s.b.parentPos}
	srcs := s.sources(before, 0)
	if len(srcs) < 2 {
		return
	}
	joined := srcs[len(srcs)-1]
	if joined.rel == nil {
		return
	}
	is := func(src source, schema, table string) bool {
		return src.rel != nil && src.rel.Schema == schema && src.rel.Name == table
	}
	for _, f := range s.cat.ForeignKeys {
		for _, other := range srcs[:len(srcs)-1] {
			var left, right source
			switch {
			case is(joined, f.Schema, f.Table) && is(other, f.RefSchema, f.RefTable):
				left, right = joined, other
			case is(other, f.Schema, f.Table) && is(joined, f.RefSchema, f.RefTable):
				left, right = other, joined
			default:
				continue
			}
			var conds []string
			for i := range f.Columns {
				conds = append(conds, Ident(left.label())+"."+Ident(f.Columns[i])+" = "+Ident(right.label())+"."+Ident(f.RefColumns[i]))
			}
			text := strings.Join(conds, " AND ")
			s.add(pb.Completion_TEMPLATE, -1, text, "foreign key", text, 0)
		}
	}
}

// insertColumns suggests the column list of INSERT INTO t.
func (s *suggester) insertColumns() {
	srcs := s.visibleOwn()
	if s.quoted || len(srcs) == 0 || s.b.child(s.pos-1) != nil {
		return
	}
	var names []string
	for _, c := range srcs[0].columns {
		if !c.Generated {
			names = append(names, Ident(c.Name))
		}
	}
	if len(names) > 0 {
		text := "(" + strings.Join(names, ", ") + ") " + s.kw("VALUES") + " ()"
		s.out = append(s.out, suggestion{&pb.Completion{Kind: pb.Completion_TEMPLATE, Label: "(…) " + s.kw("VALUES") + " ()", Detail: short(text), Insert: text, CaretBack: 1}, "values", -1})
	}
}

// ranked sorts the suggestions that match the prefix, best first.
func (s *suggester) ranked() []*pb.Completion {
	type scored struct {
		suggestion
		q int
	}
	var hits []scored
	seen := map[string]bool{}
	p := strings.ToLower(s.prefix)
	for _, x := range s.out {
		q := matchQuality(p, strings.ToLower(x.match))
		key := x.item.Kind.String() + "\x00" + x.item.Label + "\x00" + x.item.Insert
		if q < 0 || seen[key] {
			continue
		}
		seen[key] = true
		hits = append(hits, scored{x, q})
	}
	slices.SortStableFunc(hits, func(a, b scored) int {
		if a.q != b.q {
			return a.q - b.q
		}
		if a.prio != b.prio {
			return a.prio - b.prio
		}
		// Columns keep the order of the table.
		if a.item.Kind == pb.Completion_COLUMN && b.item.Kind == pb.Completion_COLUMN && p == "" {
			return 0
		}
		if p != "" && len(a.match) != len(b.match) {
			return len(a.match) - len(b.match)
		}
		return 0
	})
	var out []*pb.Completion
	for _, h := range hits[:min(len(hits), maxCompletions)] {
		out = append(out, h.item)
	}
	return out
}

// matchQuality compares a lower-case prefix with a name: 0 starts with
// it, 1 a part does (cust_id: id), 2 contains it, 3 has its letters in
// order, starting with the first; -1 no match.
func matchQuality(p, name string) int {
	if strings.HasPrefix(name, p) {
		return 0
	}
	for i := 0; i < len(name); i++ {
		if name[i] == '_' || name[i] == ' ' || name[i] == '-' {
			if strings.HasPrefix(name[i+1:], p) {
				return 1
			}
		}
	}
	if len(p) < 2 {
		return -1
	}
	if strings.Contains(name, p) {
		return 2
	}
	if len(p) < 3 || name == "" || name[0] != p[0] {
		return -1
	}
	k := 0
	for i := 0; i < len(name) && k < len(p); i++ {
		if name[i] == p[k] {
			k++
		}
	}
	if k == len(p) {
		return 3
	}
	return -1
}

// short cuts a detail to what fits in a list.
func short(s string) string {
	if r := []rune(s); len(r) > 60 {
		return string(r[:59]) + "…"
	}
	return s
}

func utf16Len(s string) int { return ByteToUTF16(s, len(s)) }

// utf16ToByte converts a UTF-16 offset of s to a byte offset.
func utf16ToByte(s string, off int) int {
	b := 0
	for n := 0; b < len(s) && n < off; {
		r, size := utf8.DecodeRuneInString(s[b:])
		n += utf16.RuneLen(r)
		b += size
	}
	return b
}
