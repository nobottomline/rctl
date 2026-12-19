package relay

import (
	"errors"
	"os"
	"path/filepath"
	"testing"
)

func TestPrepareDatabaseDirectory(t *testing.T) {
	work := t.TempDir()
	t.Chdir(work)
	for _, name := range []string{"relay.db", "./data/relay.db", filepath.Join(work, "nested", "data", "relay.db")} {
		if err := prepareDatabaseDirectory(name); err != nil {
			t.Fatal(err)
		}
		if _, err := os.Stat(filepath.Dir(name)); err != nil {
			t.Fatal(err)
		}
		if _, err := os.Stat(name); !errors.Is(err, os.ErrNotExist) {
			t.Fatal("directory setup must leave database creation to SQLite")
		}
	}
	for _, name := range []string{":memory:", "file:memory?mode=memory", "file:dir/relay.db"} {
		if err := prepareDatabaseDirectory(name); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := os.Stat("file:dir"); !errors.Is(err, os.ErrNotExist) {
		t.Fatal("SQLite URI treated as a directory")
	}
	if err := prepareDatabaseDirectory("../relay.db"); err == nil {
		t.Fatal("expected a relative path outside the working directory to be refused")
	}
	outside := t.TempDir()
	if err := os.Symlink(outside, "link"); err != nil {
		t.Fatal(err)
	}
	if err := prepareDatabaseDirectory("link/data/relay.db"); err == nil {
		t.Fatal("directory created outside the configured root")
	}
	if _, err := os.Stat(filepath.Join(outside, "data")); !errors.Is(err, os.ErrNotExist) {
		t.Fatal("unexpected directory outside the configured root")
	}
}

func TestPackageLoadFailureKeepsDiagnosticsLocal(t *testing.T) {
	for _, tc := range []struct {
		err  error
		want string
	}{
		{nil, "unexpected architecture"},
		{&os.PathError{Op: "open", Path: "sample.deb", Err: os.ErrNotExist}, "file not found"},
		{os.ErrPermission, "permission denied"},
		{errors.New("package metadata"), "unreadable or invalid package"},
	} {
		if got := packageLoadFailure(tc.err); got != tc.want {
			t.Errorf("got %q, want %q", got, tc.want)
		}
	}
}
