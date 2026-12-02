package pg

import (
	"slices"
	"strings"
	"testing"

	"github.com/SelfHold/cellar/core/rpc/pb"
)

var testCatalog = &Catalog{
	Schemas:   []string{"public", "analytics", "pg_catalog"},
	Databases: []string{"currency-rates-gateway", "demo"},
	Relations: []*Relation{
		{Schema: "public", Name: "customers", Kind: "r", Columns: []CatColumn{{Name: "id", Type: "integer"}, {Name: "name", Type: "text"}, {Name: "fullName", Type: "text", Generated: true}}},
		{Schema: "public", Name: "orders", Kind: "r", Columns: []CatColumn{{Name: "id", Type: "bigint"}, {Name: "customer_id", Type: "integer"}, {Name: "total", Type: "numeric"}}},
		{Schema: "public", Name: "Order Lines", Kind: "r", Columns: []CatColumn{{Name: "qty", Type: "integer"}}},
		{Schema: "analytics", Name: "events", Kind: "r", Columns: []CatColumn{{Name: "at", Type: "timestamptz"}, {Name: "kind", Type: "text"}}},
		{Schema: "pg_catalog", Name: "pg_class", Kind: "r", Columns: []CatColumn{{Name: "relname", Type: "name"}}},
	},
	Functions:   []Function{{"pg_catalog", "count", `"any"`}, {"public", "order_count", "cid integer"}, {"analytics", "rollup_day", ""}},
	Types:       []TypeName{{"pg_catalog", "integer"}, {"pg_catalog", "timestamp with time zone"}, {"public", "mood"}},
	ForeignKeys: []ForeignKey{{"public", "orders", []string{"customer_id"}, "public", "customers", []string{"id"}}},
}

// suggestAt completes at the "|" of sql.
func suggestAt(t *testing.T, sql string) *pb.CompleteReply {
	t.Helper()
	before, after, ok := strings.Cut(sql, "|")
	if !ok {
		t.Fatalf("no cursor in %q", sql)
	}
	return Suggest(testCatalog, "", before+after, utf16Len(before), true)
}

func inserts(r *pb.CompleteReply) []string {
	var out []string
	for _, i := range r.Items {
		out = append(out, i.Insert)
	}
	return out
}

func TestSuggest(t *testing.T) {
	for _, c := range []struct {
		sql       string
		want, not string // inserts, separated by ";"
	}{
		{"sel|", "select;select * from ", "customers"},
		{"SEL|", "SELECT", "select"},
		{"select * from cus|", "customers", "name"},
		{"select * from |", "customers;orders;analytics.events;analytics;\"Order Lines\"", "id;pg_class;where"},
		{"select * from pg_c|", "pg_class", ""},
		{"select * from analytics.|", "events", "customers"},
		{"select * from \"Ord|\"", `"Order Lines"`, ""},
		{"select * from customers wh|", "where", "customers"},
		{"select * from customers where na|", "name", ""},
		{"select | from customers", `name;"fullName"`, "customer_id"},
		{"select c.| from customers c join orders o on true", "name", "total;customers"},
		{"select * from customers c join orders o on c.id = o.cu|", "customer_id", ""},
		{"select * from customers c join orders o on |", "o.customer_id = c.id", ""},
		{"select * from customers c join orders o where id|", "c.id;o.id", "id"},
		{"select * from customers; select | from orders", "total", "name"},
		{"select * from orders where id in (select | from customers)", "name;total", ""},
		{"select name from customers union select | from orders", "total", "name"},
		{"with big as (select id, total t from orders) select * from b|", "big", ""},
		{"with big as (select id, total t from orders) select b.| from big b", "id;t", "total"},
		{"with big(x) as (select 1) select | from big", "x", ""},
		{"with a as (select * from orders), b as (select |from a) select 1", "total", ""},
		{"select s.| from (select count(*), o.total from orders o) s", "count;total", "id"},
		{"insert into customers |", `(id, name) VALUES ()`, ""},
		{"insert into customers (id, |)", "name", "customers;total"},
		{"update orders set | where id = 1", "total", "name"},
		{"update orders set total = 1, cus|", "customer_id", ""},
		{"delete from orders where t|", "total", ""},
		{"insert into orders values (1) on conflict (id) do update set total = excluded.|", "total", ""},
		{"select 1::int|", "integer", "id"},
		{"select cast(1 as |)", "integer;mood", ""},
		{"select cou|", "count()", ""},
		{"select roll|", "analytics.rollup_day()", ""},
		{"select a is distinct from na| from customers", "name", "customers"},
		{"select extract(year from |) from orders", "", "nosuch"},
		{"select * from orders order by to|", "total", ""},
		{"select customers.|", "name", ""},
		{"alter table orders |", "ADD COLUMN", ""},
		{"select * from customers as |", "", "customers;name"},
		{"select '|'", "", "customers"},
		{"select 1 -- cus|", "", "customers"},
		{"select \"fu|\" from customers", `"fullName"`, ""},
		{"select $$ cus| $$", "", "customers"},
		{"select * from (|", "SELECT", "customers"},
		{"select 'a;b', | from orders", "total", ""},
		{"explain |", "SELECT", ""},
		{"DROP DAT|", "DATABASE", ""},
		{"drop database |", `"currency-rates-gateway";demo;IF EXISTS`, "customers"},
		{"drop database if exists de|", "demo", ""},
		{`DROP DATABASE "currency-|"`, `"currency-rates-gateway"`, "demo"},
		{`DELETE DATABASE "currency-|"`, `"currency-rates-gateway"`, ""},
		{"drop database rates|", `"currency-rates-gateway"`, ""},
		{"drop database demo |", "WITH (FORCE)", "demo"},
		{"alter database de|", "demo", ""},
		{"create database de|", "", "demo"},
		{"create database x template de|", "demo", ""},
		{"grant connect on data|", "database", ""},
		{"grant connect on database de|", "demo", ""},
		{"comment on database de|", "demo", ""},
		{"DELETE DATA|", "DROP DATABASE", ""},
		{"delete f|", "from", "drop function"},
		{"select database de| from orders", "", "demo"},
		{"drop dat|", "database", ""},
	} {
		got := inserts(suggestAt(t, c.sql))
		for _, w := range strings.Split(c.want, ";") {
			if w != "" && !slices.Contains(got, w) {
				t.Errorf("%s: no %q in %q", c.sql, w, got)
			}
		}
		for _, w := range strings.Split(c.not, ";") {
			if w != "" && slices.Contains(got, w) {
				t.Errorf("%s: unwanted %q", c.sql, w)
			}
		}
	}
}

func TestSuggestRange(t *testing.T) {
	// UTF-16 offsets; the quotes are replaced too.
	r := suggestAt(t, `select '😀'; select * from "Ord|"`)
	if r.Start != 27 || r.End != 32 {
		t.Fatalf("range %d..%d", r.Start, r.End)
	}
	r = suggestAt(t, "select * from cus|tom")
	if r.Start != 14 || r.End != 17 {
		t.Fatalf("range %d..%d", r.Start, r.End)
	}
}

func TestSuggestDatabaseRange(t *testing.T) {
	for sql, want := range map[string]string{
		"select 1; drop database currency-|":   `select 1; drop database "currency-rates-gateway"`,
		"drop database if exists currency-ra|": `drop database if exists "currency-rates-gateway"`,
		"drop database currency-rates-gat|":    `drop database "currency-rates-gateway"`,
		`DELETE DATABASE "currency-|"`:         `DELETE DATABASE "currency-rates-gateway"`,
		"select 1; DELETE DATAB|":              "select 1; DROP DATABASE",
	} {
		r := suggestAt(t, sql)
		text := strings.Replace(sql, "|", "", 1)
		if len(r.Items) == 0 {
			t.Errorf("%s: nothing", sql)
		} else if got := text[:r.Start] + r.Items[0].Insert + text[r.End:]; got != want {
			t.Errorf("%s: %s", sql, got)
		}
	}
	if r := Suggest(testCatalog, "", "select a -", 10, false); len(r.Items) != 0 {
		t.Errorf("minus: %q", inserts(r))
	}
}

func TestSuggestRank(t *testing.T) {
	for sql, want := range map[string]string{
		"select * from o|":                                 "orders",
		"select * from customers where n|":                 "name",
		"select * from customers c join orders o on |":     "o.customer_id = c.id",
		"select * from customers c join orders o on c.id|": "id",
		"sel|": "select",
	} {
		if got := inserts(suggestAt(t, sql)); len(got) == 0 || got[0] != want {
			t.Errorf("%s: %q, want %q first", sql, got[:min(len(got), 5)], want)
		}
	}
}

func TestSuggestSilent(t *testing.T) {
	if r := Suggest(testCatalog, "", "select ", 7, false); len(r.Items) != 0 {
		t.Fatalf("suggested %q with nothing typed", inserts(r))
	}
	// No catalog: keywords only, no panic.
	if r := Suggest(nil, "", "sel", 3, false); len(r.Items) == 0 {
		t.Fatal("no keywords without a catalog")
	}
}

// Any cursor in any broken text must be survived.
func TestSuggestAnywhere(t *testing.T) {
	texts := []string{
		"with recursive a(x) as (select 1 union all select x from a) insert into t (a, b) select * from a, lateral (select $1) q on conflict do update set a = excluded.a returning *;",
		`select E'\'`, `select "`, "((((", "))))", "select 'ж😀' from \"ж", "with", "with a as", "from from from", "a.b.c.d.", "..", "$", "$$", "$a$", "/* /* */", "insert into", "update", "case when 1 then x end from",
	}
	for _, s := range texts {
		for i := 0; i <= utf16Len(s); i++ {
			Suggest(testCatalog, "analytics", s, i, true)
			Suggest(nil, "", s, i, true)
		}
		for i := range s {
			Suggest(testCatalog, "", s[:i], utf16Len(s[:i]), true)
		}
	}
}

func TestChangesCatalog(t *testing.T) {
	for tag, want := range map[string]bool{"CREATE TABLE": true, "DROP VIEW": true, "ROLLBACK": true, "SELECT 3": false, "INSERT 0 1": false, "": false} {
		if changesCatalog(tag) != want {
			t.Errorf("%q", tag)
		}
	}
}
