package opencode_test

import (
	"errors"
	"path/filepath"
	"testing"
	"time"

	"github.com/MaxAnderson95/tally/api"
	"github.com/MaxAnderson95/tally/internal/opencode"
	"github.com/MaxAnderson95/tally/internal/testkit"
)

func TestReadCredentials(t *testing.T) {
	db := testkit.NewDatabase(t)
	oauth := func(access string, expires int64) map[string]any {
		return map[string]any{"type": "oauth", "methodID": "device", "access": access, "refresh": "r", "expires": expires}
	}
	key := map[string]any{"type": "key", "key": "k"}
	db.Add("a1", "anthropic", "Work", true, oauth("t1", 2_000_000_000_000))
	db.Add("a2", "anthropic", "API", false, key)
	db.Add("g1", "opencode-go", "Go", false, key)
	db.Add("g2", "opencode-go", "Go newer", false, key)
	db.Add("x1", "xai", "Signed out", true, oauth("", 0))
	db.Add("c1", "github-copilot", "Ignored", true, oauth("t", 0))
	db.Add("e1", "openai", "External", true, map[string]any{"type": "external", "methodID": "m"})

	got, err := opencode.ReadCredentials(t.Context(), db.Path)
	if err != nil {
		t.Fatal(err)
	}
	want := []struct {
		id     string
		kind   api.Kind
		active bool
		usable bool
	}{
		{"a1", api.KindSubscription, true, true},
		{"a2", api.KindAPIKey, false, true},
		{"g1", api.KindSubscription, false, true},
		{"g2", api.KindSubscription, true, true}, // the newest is active when no row is marked
		{"x1", api.KindSubscription, true, false},
	}
	if len(got) != len(want) {
		t.Fatalf("got %d credentials, want %d", len(got), len(want))
	}
	now := time.UnixMilli(1_900_000_000_000)
	for i, w := range want {
		if g := got[i]; g.ID != w.id || g.Kind != w.kind || g.Active != w.active || g.Usable(now) != w.usable {
			t.Errorf("credential %d = %s %s active=%v usable=%v, want %+v", i, g.ID, g.Kind, g.Active, g.Usable(now), w)
		}
	}
	if got[0].Usable(time.UnixMilli(2_000_000_000_001)) {
		t.Error("an expired token is usable")
	}
}

func TestReadCredentialsFaults(t *testing.T) {
	db := testkit.NewDatabase(t)
	db.Exec("ALTER TABLE credential RENAME COLUMN value TO secret")
	for path, code := range map[string]string{
		db.Path:                    "opencode_incompatible",
		t.TempDir() + "/absent.db": "opencode_unavailable",
	} {
		_, err := opencode.ReadCredentials(t.Context(), path)
		var fault *api.Fault
		if !errors.As(err, &fault) || fault.Code != code {
			t.Errorf("%s: got %v, want %s", path, err, code)
		}
	}
}

func TestAnAutomaticMoveLeavesAPinThatWasReplaced(t *testing.T) {
	db := testkit.NewDatabase(t)
	service := filepath.Join(t.TempDir(), "service.json")
	t.Cleanup(db.Service(service).Close)
	db.Thread("one", "", "", `{"sessionAccount":{"anthropic":"b"},"tallyBackupAccounts":{"anthropic":["c"]},"tallyPreferredAccounts":{"anthropic":["a"]}}`)
	was := api.ThreadPin{SessionID: "one", Integration: "anthropic", LoginID: "b", BackupLoginIDs: []string{"c"}, PreferredLoginIDs: []string{"a"}}
	next := api.ThreadPin{SessionID: "one", Integration: "anthropic", LoginID: "a", BackupLoginIDs: []string{"b", "c"}}

	// A person pins the same account without the others, after the move was decided.
	if err := opencode.SetThreadPin(t.Context(), service, api.ThreadPin{SessionID: "one", Integration: "anthropic", LoginID: "b"}, nil); err != nil {
		t.Fatal(err)
	}
	replaced := db.Metadata("one")
	if err := opencode.SetThreadPin(t.Context(), service, next, &was); err != nil || db.Metadata("one") != replaced {
		t.Errorf("pin = %s, %v, want %s", db.Metadata("one"), err, replaced)
	}
	if err := opencode.SetThreadPin(t.Context(), service, was, nil); err != nil {
		t.Fatal(err)
	}
	if err := opencode.SetThreadPin(t.Context(), service, next, &was); err != nil || db.Metadata("one") != `{"sessionAccount":{"anthropic":"a"},"tallyBackupAccounts":{"anthropic":["b","c"]}}` {
		t.Errorf("pin = %s, %v, want it moved", db.Metadata("one"), err)
	}
}
