package access_test

import (
	"path/filepath"
	"testing"
	"time"

	"github.com/MaxAnderson95/tally/api"
	"github.com/MaxAnderson95/tally/internal/access"
)

func TestPairingCodes(t *testing.T) {
	now := time.Now()
	path := filepath.Join(t.TempDir(), "clients.json")
	open := func() *access.Store {
		s, err := access.Open(path, "owner", func() time.Time { return now })
		if err != nil {
			t.Fatal(err)
		}
		return s
	}
	s := open()
	newCode := func() string {
		code, err := s.NewCode(api.AccessRead)
		if err != nil {
			t.Fatal(err)
		}
		return code.Code
	}
	code := newCode()
	client, token, err := s.Pair(api.PairRequest{Code: code, Name: "Phone"})
	if err != nil {
		t.Fatal(err)
	}
	if _, _, err := s.Pair(api.PairRequest{Code: code, Name: "Again"}); err == nil {
		t.Error("a code worked twice")
	}
	if got, ok := open().Authenticate(token); !ok || got.ID != client.ID || got.Access != api.AccessRead {
		t.Errorf("after a restart the token gives %+v, %v", got, ok)
	}
	if _, err := s.Revoke(func(c api.Client) bool { return c.ID == client.ID }); err != nil {
		t.Fatal(err)
	}
	if _, ok := s.Authenticate(token); ok {
		t.Error("a revoked token still works")
	}

	code = newCode()
	now = now.Add(11 * time.Minute)
	if _, _, err := s.Pair(api.PairRequest{Code: code, Name: "Late"}); err == nil {
		t.Error("an expired code worked")
	}
	code = newCode()
	for range 10 {
		_, _, _ = s.Pair(api.PairRequest{Code: "AAAA-AAAA", Name: "Guess"})
	}
	if _, _, err := s.Pair(api.PairRequest{Code: code, Name: "Guess"}); err == nil {
		t.Error("guessing did not cancel the open code")
	}
	code = newCode()
	if _, _, err := s.Pair(api.PairRequest{Code: code, Name: "Server", MachineID: "machine_x"}); err == nil {
		t.Error("a read-only code linked a machine")
	}
}
