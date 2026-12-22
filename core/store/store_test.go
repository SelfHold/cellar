package store

import (
	"bytes"
	"os"
	"path/filepath"
	"testing"

	"github.com/SelfHold/cellar/core/keychain"
)

func openTest(t *testing.T, dir string) *Store {
	t.Helper()
	seal, err := LoadSealer(dir, keychain.NewMemory())
	if err != nil {
		t.Fatal(err)
	}
	// One key for every reopen of dir.
	if err := os.WriteFile(filepath.Join(dir, "local.key"), seal.key[:], 0o600); err != nil {
		t.Fatal(err)
	}
	st, err := Open(dir, seal)
	if err != nil {
		t.Fatal(err)
	}
	return st
}

func direct(name string) Connection {
	return Connection{Name: name, Host: "localhost", User: "postgres"}
}

func TestDirectConnectionStaysOnDevice(t *testing.T) {
	dir := t.TempDir()
	st := openTest(t, dir)
	srv, err := st.SaveServer(Server{Name: "db", Host: "db.example.com", User: "deploy", Auth: AuthAgent})
	if err != nil {
		t.Fatal(err)
	}
	via, err := st.SaveConnection(Connection{Name: "via", ServerID: srv.ID, Host: "127.0.0.1", User: "postgres"})
	if err != nil {
		t.Fatal(err)
	}
	loc, err := st.SaveConnection(direct("local"))
	if err != nil {
		t.Fatal(err)
	}
	if bytes.Contains(st.Bytes(), []byte(loc.ID)) {
		t.Fatal("a direct connection is in the synced document")
	}
	if !bytes.Contains(st.Bytes(), []byte(via.ID)) {
		t.Fatal("a connection through a server is not in the synced document")
	}
	if n := len(st.Connections()); n != 2 {
		t.Fatalf("Connections: %d, want 2", n)
	}

	st = openTest(t, dir)
	if _, err := st.Connection(loc.ID); err != nil {
		t.Fatalf("after reopen: %v", err)
	}

	// Through a server -> direct: it leaves the document under a tombstone.
	via.ServerID = ""
	if _, err := st.SaveConnection(via); err != nil {
		t.Fatal(err)
	}
	d := st.Doc()
	if len(d.Connections) != 0 || len(d.Removed) != 1 || d.Removed[0].ID != via.ID {
		t.Fatalf("doc after the switch: %+v", d)
	}
	// And back.
	via.ServerID = srv.ID
	if _, err := st.SaveConnection(via); err != nil {
		t.Fatal(err)
	}
	if d := st.Doc(); len(d.Connections) != 1 || len(d.Removed) != 0 {
		t.Fatalf("doc after switching back: %+v", d)
	}
	if n := len(st.Connections()); n != 2 {
		t.Fatalf("Connections: %d, want 2", n)
	}

	if err := st.DeleteConnection(loc.ID); err != nil {
		t.Fatal(err)
	}
	if _, err := st.Connection(loc.ID); err != ErrNotFound {
		t.Fatalf("deleted: %v", err)
	}
}

func TestOpenMovesOldDirectConnections(t *testing.T) {
	dir := t.TempDir()
	st := openTest(t, dir)
	old := direct("old")
	old.ID, old.Kind, old.UpdatedMs = "c1", KindPostgres, 100
	// As an older version wrote it: in the synced document.
	if err := st.write(DocFile, Encode(Doc{Connections: []Connection{old}})); err != nil {
		t.Fatal(err)
	}
	st = openTest(t, dir)
	if len(st.Doc().Connections) != 0 {
		t.Fatal("still in the document")
	}
	if d := st.Doc(); len(d.Removed) != 1 || d.Removed[0].ID != "c1" {
		t.Fatalf("no tombstone: %+v", d)
	}
	if c, err := st.Connection("c1"); err != nil || c.Name != "old" {
		t.Fatalf("moved: %+v %v", c, err)
	}
	// A copy from a device still on the older version does not come back.
	merged := Merge(st.Doc(), Doc{Connections: []Connection{old}})
	if len(merged.Connections) != 0 {
		t.Fatalf("merge brought it back: %+v", merged)
	}
	if ok, _, err := st.ReplaceIf(st.Bytes(), merged); !ok || err != nil {
		t.Fatal(ok, err)
	}
	if n := len(st.Connections()); n != 1 {
		t.Fatalf("Connections: %d, want 1", n)
	}
}

func TestMergeDropsDirectConnections(t *testing.T) {
	c := direct("x")
	c.ID, c.UpdatedMs = "c1", 50
	m := Merge(Doc{Connections: []Connection{c}})
	if len(m.Connections) != 0 || len(m.Removed) != 1 || m.Removed[0].AtMs != 50 {
		t.Fatalf("%+v", m)
	}
	if !bytes.Equal(Encode(Merge(m)), Encode(m)) {
		t.Fatal("Merge is not idempotent")
	}
}
