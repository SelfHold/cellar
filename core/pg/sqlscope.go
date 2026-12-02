package pg

import "strings"

// This file reads just enough of an unfinished statement for completion:
// its tokens, its nesting, and which tables each level sees.

type tokKind int

const (
	tokWord tokKind = iota
	tokQuoted
	tokString
	tokNumber
	tokComment
	tokPunct
)

type token struct {
	kind       tokKind
	start, end int // bytes
	text       string
	closed     bool // strings, quoted identifiers, comments
}

// word is the lower-case text of a bare word ("" for anything else).
func (t token) word() string {
	if t.kind == tokWord {
		return strings.ToLower(t.text)
	}
	return ""
}

// name is the identifier a word or quoted identifier stands for.
func (t token) name() string {
	if t.kind == tokQuoted {
		s := strings.TrimPrefix(t.text, `"`)
		if t.closed {
			s = strings.TrimSuffix(s, `"`)
		}
		return strings.ReplaceAll(s, `""`, `"`)
	}
	return strings.ToLower(t.text)
}

func (t token) ident() bool { return t.kind == tokWord || t.kind == tokQuoted }

// lex cuts SQL into tokens; it follows the same rules as Split.
func lex(sql string) []token {
	var out []token
	n := len(sql)
	for i := 0; i < n; {
		c := sql[i]
		start := i
		kind, closed := tokPunct, true
		switch {
		case c == ' ' || c == '\t' || c == '\r' || c == '\n':
			i++
			continue
		case c == '\'' || c == '"':
			esc := false
			if c == '"' {
				kind = tokQuoted
			} else {
				kind = tokString
				if k := len(out); k > 0 && out[k-1].end == i {
					esc = out[k-1].word() == "e"
				}
			}
			closed = false
			for i++; i < n; i++ {
				if esc && sql[i] == '\\' {
					i++
				} else if sql[i] == c {
					if i+1 < n && sql[i+1] == c {
						i++
						continue
					}
					closed = true
					i++
					break
				}
			}
			i = min(i, n)
		case strings.HasPrefix(sql[i:], "--"):
			// Open to its right: a cursor at the end is still inside.
			kind, closed = tokComment, false
			for i < n && sql[i] != '\n' {
				i++
			}
		case strings.HasPrefix(sql[i:], "/*"):
			kind = tokComment
			depth := 1
			for i += 2; i < n && depth > 0; {
				switch {
				case strings.HasPrefix(sql[i:], "/*"):
					depth++
					i += 2
				case strings.HasPrefix(sql[i:], "*/"):
					depth--
					i += 2
				default:
					i++
				}
			}
			closed = depth == 0
		case isIdent(c) && (c < '0' || c > '9'):
			kind = tokWord
			for i < n && (isIdent(sql[i]) || sql[i] == '$') {
				i++
			}
		case c >= '0' && c <= '9':
			kind = tokNumber
			for i < n && (isIdent(sql[i]) || sql[i] == '.') {
				i++
			}
		case c == '$':
			if tag, ok := dollarTag(sql[i:]); ok {
				kind = tokString
				if j := strings.Index(sql[i+len(tag):], tag); j < 0 {
					i, closed = n, false
				} else {
					i += 2*len(tag) + j
				}
			} else {
				kind = tokNumber // $1
				for i++; i < n && sql[i] >= '0' && sql[i] <= '9'; i++ {
				}
			}
		case strings.HasPrefix(sql[i:], "::"):
			i += 2
		default:
			i++
		}
		out = append(out, token{kind: kind, start: start, end: i, text: sql[start:i], closed: closed})
	}
	return out
}

// block is one nesting level of a statement: the statement itself, what
// is between parentheses, or one arm of a UNION.
type block struct {
	items  []item
	parent *block
	// How many items of the parent come before this block.
	parentPos int
}

// item is a token, or a parenthesis with what is inside.
type item struct {
	token
	child *block
}

func (b *block) word(i int) string {
	if i < 0 || i >= len(b.items) || b.items[i].child != nil {
		return ""
	}
	return b.items[i].word()
}

func (b *block) punct(i int) string {
	if i < 0 || i >= len(b.items) || b.items[i].child != nil || b.items[i].kind != tokPunct {
		return ""
	}
	return b.items[i].text
}

// ident reports whether item i is an identifier.
func (b *block) ident(i int) bool {
	return i >= 0 && i < len(b.items) && b.items[i].child == nil && b.items[i].token.ident()
}

func (b *block) child(i int) *block {
	if i < 0 || i >= len(b.items) {
		return nil
	}
	return b.items[i].child
}

// nest builds the blocks of one statement and finds the cursor in them:
// the block and how many of its items come before.
func nest(toks []token, cursor int) (cur *block, pos int) {
	b := &block{}
	for _, t := range toks {
		if cur == nil && t.start >= cursor {
			cur, pos = b, len(b.items)
		}
		w := t.word()
		switch {
		case t.kind == tokComment:
		case t.kind == tokPunct && t.text == "(":
			c := &block{parent: b, parentPos: len(b.items)}
			b.items = append(b.items, item{token: t, child: c})
			b = c
		case t.kind == tokPunct && t.text == ")":
			if b.parent != nil {
				b = b.parent
			}
		case w == "union" || w == "intersect" || w == "except":
			// A new arm sees the outer levels, not the arm before it. An
			// arm of the top level keeps that level as its parent when the
			// statement starts with WITH.
			arm := &block{parent: b.parent, parentPos: b.parentPos}
			if b.word(0) == "with" {
				arm.parent, arm.parentPos = withOnly(b), 0
			}
			b = arm
			// ALL / DISTINCT stay in front of the arm's SELECT.
		default:
			b.items = append(b.items, item{token: t})
		}
	}
	if cur == nil {
		cur, pos = b, len(b.items)
	}
	return cur, pos
}

// withOnly is b cut down to its WITH list.
func withOnly(b *block) *block {
	out := &block{parent: b.parent, parentPos: b.parentPos}
	for i, it := range b.items {
		if w := b.word(i); w == "select" || w == "insert" || w == "update" || w == "delete" || w == "merge" {
			break
		}
		out.items = append(out.items, it)
	}
	return out
}

// source is a table (or CTE, or subquery) a statement reads.
type source struct {
	schema, name string
	alias        string
	rel          *Relation // nil: derived (or unknown)
	columns      []CatColumn
}

// label is how the statement refers to the source.
func (s source) label() string {
	if s.alias != "" {
		return s.alias
	}
	return s.name
}

// scope resolves names against a catalog.
type scope struct {
	cat  *Catalog
	path []string // schemas searched for a bare name

	byName map[[2]string]*Relation // made on first use
}

func (sc *scope) relation(schema, name string) *Relation {
	if sc.cat == nil {
		return nil
	}
	path := []string{schema}
	if schema == "" {
		path = sc.path
	}
	if sc.byName == nil {
		sc.byName = make(map[[2]string]*Relation, len(sc.cat.Relations))
		for _, r := range sc.cat.Relations {
			sc.byName[[2]string{r.Schema, r.Name}] = r
		}
	}
	for _, p := range path {
		if r := sc.byName[[2]string{p, name}]; r != nil {
			return r
		}
	}
	return nil
}

// maxDepth bounds the recursion through subqueries and CTEs.
const maxDepth = 12

// visible lists the sources a block sees, its own first.
func (sc *scope) visible(b *block) []source {
	var out []source
	for d := 0; b != nil && d < maxDepth; d++ {
		out = append(out, sc.sources(b, 0)...)
		b = b.parent
	}
	return out
}

// ctes lists the WITH queries a block sees.
func (sc *scope) ctes(b *block, depth int) []source {
	var out []source
	for ; b != nil && depth < maxDepth; b = b.parent {
		if b.word(0) != "with" {
			continue
		}
		i := 1
		if b.word(i) == "recursive" {
			i++
		}
		for b.ident(i) {
			s := source{name: b.items[i].name()}
			i++
			var named []CatColumn
			if c := b.child(i); c != nil {
				for k := range c.items {
					if c.ident(k) {
						named = append(named, CatColumn{Name: c.items[k].name()})
					}
				}
				i++
			}
			if b.word(i) != "as" {
				break
			}
			i++
			if b.word(i) == "not" {
				i++
			}
			if b.word(i) == "materialized" {
				i++
			}
			c := b.child(i)
			if c == nil {
				break
			}
			s.columns = named
			if named == nil {
				s.columns = sc.output(c, depth+1)
			}
			out = append(out, s)
			i++
			if b.punct(i) != "," {
				break
			}
			i++
		}
		depth++
	}
	return out
}

// sources lists the tables a block names itself.
func (sc *scope) sources(b *block, depth int) []source {
	if depth >= maxDepth {
		return nil
	}
	var out []source
	for i := 0; i < len(b.items); i++ {
		list := false
		switch b.word(i) {
		case "from":
			// IS DISTINCT FROM is an operator.
			if b.word(i-1) == "distinct" && (b.word(i-2) == "is" || b.word(i-2) == "not") {
				continue
			}
			list = true
		case "using":
			// DELETE ... USING t, MERGE ... USING t; JOIN ... USING (c).
			if b.child(i+1) != nil || b.word(0) != "delete" && b.word(0) != "merge" {
				continue
			}
			list = true
		case "join", "into":
		case "table":
			if b.word(i-1) != "alter" && b.word(i-1) != "truncate" {
				continue
			}
		case "truncate":
			if b.word(i+1) == "table" {
				continue
			}
			list = true
		case "on":
			// CREATE INDEX ... ON t (columns)
			if b.word(0) != "create" {
				continue
			}
		case "update":
			if w := b.word(i - 1); w == "for" || w == "do" || w == "on" || w == "key" {
				continue
			}
		default:
			continue
		}
		into := b.word(i) == "into" || b.word(i) == "on"
		for {
			i++
			for w := b.word(i); w == "only" || w == "lateral" || w == "if" || w == "exists"; w = b.word(i) {
				i++
			}
			var s source
			if c := b.child(i); c != nil {
				s.columns = sc.output(c, depth+1)
				i++
			} else if b.ident(i) && !(b.items[i].kind == tokWord && endsTable[b.word(i)]) {
				s.name = b.items[i].name()
				i++
				for b.punct(i) == "." && b.ident(i+1) {
					s.schema, s.name = s.name, b.items[i+1].name()
					i += 2
				}
				if c := b.child(i); c != nil && !into {
					s.name, s.schema = "", "" // a function's result
					i++
				} else if s.columns = nil; s.schema == "" {
					for _, cte := range sc.ctes(b, depth) {
						if cte.name == s.name {
							s.columns = cte.columns
							goto found
						}
					}
				}
				if s.name != "" {
					if s.rel = sc.relation(s.schema, s.name); s.rel != nil {
						s.columns = s.rel.Columns
					}
				}
			} else {
				i--
				break
			}
		found:
			if b.word(i) == "as" {
				i++
			}
			if b.ident(i) && !(b.items[i].kind == tokWord && endsTable[b.word(i)]) {
				s.alias = b.items[i].name()
				i++
			}
			if s.label() != "" {
				out = append(out, s)
			}
			if !list || b.punct(i) != "," {
				i--
				break
			}
		}
	}
	return out
}

// endsTable are the words that can follow a table in a statement, so
// they are no alias.
var endsTable = wordSet(`select from where on join left right inner outer full cross natural using group order by having limit
	offset fetch for union intersect except window returning set values default as and or not when then else end with
	tablesample lateral add drop alter rename owner overriding is in like ilike between cascade restrict column do only`)

func wordSet(s string) map[string]bool {
	out := map[string]bool{}
	for _, w := range strings.Fields(s) {
		out[w] = true
	}
	return out
}

// output lists the columns a subquery returns, as far as they have names.
func (sc *scope) output(b *block, depth int) []CatColumn {
	if depth >= maxDepth {
		return nil
	}
	i := 0
	for i < len(b.items) && b.word(i) != "select" && b.word(i) != "returning" {
		i++
	}
	if i == len(b.items) {
		return nil
	}
	i++
	if b.word(i) == "distinct" || b.word(i) == "all" {
		i++
	}
	srcs := sc.sources(b, depth+1)
	types := func(q, name string) string {
		for _, s := range srcs {
			if q != "" && s.label() != q {
				continue
			}
			for _, c := range s.columns {
				if c.Name == name {
					return c.Type
				}
			}
		}
		return ""
	}
	var out []CatColumn
	for start := i; i <= len(b.items); i++ {
		end := i == len(b.items) || b.word(i) == "from" || b.word(i) == "where"
		if !end && b.punct(i) != "," {
			continue
		}
		if last := i - 1; last >= start {
			switch {
			case b.punct(last) == "*" && last == start:
				for _, s := range srcs {
					out = append(out, s.columns...)
				}
			case b.punct(last) == "*" && b.punct(last-1) == "." && last-2 >= start && b.ident(last-2):
				for _, s := range srcs {
					if s.label() == b.items[last-2].name() {
						out = append(out, s.columns...)
					}
				}
			case b.ident(last) && b.word(last) != "end":
				col := CatColumn{Name: b.items[last].name()}
				if last == start {
					col.Type = types("", col.Name)
				} else if last == start+2 && b.punct(last-1) == "." && b.ident(start) {
					col.Type = types(b.items[start].name(), col.Name)
				}
				out = append(out, col)
			case b.child(last) != nil && b.ident(last-1):
				out = append(out, CatColumn{Name: b.items[last-1].name()}) // count(*)
			}
		}
		if end {
			break
		}
		start = i + 1
	}
	return out
}
