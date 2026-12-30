package fleet_test

import (
	"reflect"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/MaxAnderson95/tally/api"
)

func signedOut(state api.State, loginID string) *string {
	for _, m := range state.Machines {
		for _, l := range m.Logins {
			if l.ID == loginID && l.NeedsSignIn {
				return l.Notice
			}
		}
	}
	return nil
}

// pass lets this much time go by, and then reads every account.
func (m *machine) pass(d time.Duration) {
	m.ahead.Add(int64(d))
	m.Refresh(m.t.Context())
}

func TestADeadLoginIsShownOnItsOwnMachineOnly(t *testing.T) {
	a, b, _ := pair(t)
	// Both machines are signed in to one account, and a's keeps working.
	b.db.Exec("DELETE FROM credential WHERE id = 'b-shared'")
	b.db.Add("b-shared", "anthropic", "shared", false, map[string]any{"type": "oauth", "access": "shared", "refresh": "r", "expires": time.Now().Add(time.Minute).UnixMilli()})
	b.Refresh(t.Context())
	path := "/api/v2/machines/machine_b/observations"
	if status, body := b.call("POST", path, "owner-token-0123456789", `{"loginId":"b-shared","windows":[],"renewalRefused":true}`); status != 204 {
		t.Fatal(status, body)
	}
	for _, m := range []*machine{a, b} {
		state := m.eventually("told", func(s api.State) bool { return signedOut(s, "b-shared") != nil })
		if got := *signedOut(state, "b-shared"); got != "Claude account “shared” is signed out on b. Run /claude-login in OpenCode there." {
			t.Errorf("notice = %q", got)
		}
		if signedOut(state, "a-shared") != nil {
			t.Error("the working login on a looks signed out")
		}
		if sub := byName(state, "shared"); sub.Reading.Error != nil || sub.Usage == nil {
			t.Errorf("a's reading of the account is lost: %+v", sub.Reading)
		}
	}
}

func TestFailoverLeavesADeadLoginAndNeverPicksOne(t *testing.T) {
	p := newProviders()
	m := newMachine(t, "a", p)
	names := []string{"main", "stale", "spare"}
	for _, name := range names {
		p.set(name, "10")
		m.oauth(name, name, name == "main")
	}
	m.eventually("read", func(s api.State) bool {
		return byName(s, "main").Usage != nil && byName(s, "stale").Usage != nil && byName(s, "spare").Usage != nil
	})
	rule := api.FailoverSettings{Enabled: true, ThresholdPercent: 2, LoginIDs: []string{"stale"}}
	if err := m.SetFailover("anthropic", rule); err != nil {
		t.Fatal(err)
	}

	// Both die at once. Tally still believes in the second when it leaves the first.
	p.refuse("main", true)
	p.refuse("stale", true)
	m.pass(2 * time.Minute)
	if signedOut(m.Snapshot(), "main") != nil {
		t.Error("one refusal counts as signed out")
	}
	m.pass(time.Minute)
	state := m.eventually("explained", func(s api.State) bool { return s.Machines[0].Failover[0].Problem != nil })
	if got := active(state, m.id); got != "main" {
		t.Errorf("switched to %s, which is signed out", got)
	}
	if got := state.Machines[0].Failover[0].Problem.Message; got != "main is signed out, and no account in the list has allowance left." {
		t.Errorf("problem = %q", got)
	}

	rule.LoginIDs = []string{"stale", "spare"}
	if err := m.SetFailover("anthropic", rule); err != nil {
		t.Fatal(err)
	}
	state = m.eventually("switched", func(s api.State) bool { return active(s, m.id) == "spare" && s.Machines[0].Failover[0].Last != nil })
	if got := state.Machines[0].Failover[0].Last.Reason; got != "main is signed out." {
		t.Errorf("reason = %q", got)
	}

	// After a new sign-in, Tally goes back up the list.
	p.refuse("stale", false)
	m.pass(15 * time.Minute)
	m.eventually("back", func(s api.State) bool { return active(s, m.id) == "stale" })
}

func TestFailoverAsksBeforeItSwitches(t *testing.T) {
	p := newProviders()
	m := newMachine(t, "a", p)
	for _, name := range []string{"main", "stale", "spare"} {
		p.set(name, "10")
		m.oauth(name, name, name == "main")
	}
	m.db.Thread("backed", "", "", `{"sessionAccount":{"anthropic":"main"},"tallyBackupAccounts":{"anthropic":["stale","spare"]}}`)
	m.eventually("read", func(s api.State) bool {
		return byName(s, "main").Usage != nil && byName(s, "stale").Usage != nil && byName(s, "spare").Usage != nil
	})
	if err := m.SetFailover("anthropic", api.FailoverSettings{Enabled: true, ThresholdPercent: 2, LoginIDs: []string{"stale", "spare"}}); err != nil {
		t.Fatal(err)
	}
	p.set("main", "99")
	p.refuse("stale", true) // Tally's last reading says that it works
	m.ahead.Add(int64(90 * time.Second))
	if err := m.Observe(t.Context(), api.Observation{LoginID: "main", Windows: []api.ObservedWindow{{ID: "session", UsedPercent: 99}}}); err != nil {
		t.Fatal(err)
	}
	time.Sleep(200 * time.Millisecond)
	if got, on := active(m.Snapshot(), m.id), pins(t, m); got != "main" || !reflect.DeepEqual(on["backed"], []string{"> main", "stale", "spare"}) {
		t.Errorf("moved to a refused login: active %s, pins %v", got, on)
	}
	m.pass(time.Minute)
	m.eventually("on the spare", func(s api.State) bool { return active(s, m.id) == "spare" })
	deadline := time.Now().Add(10 * time.Second)
	for want := []string{"main", "stale", "> spare"}; !reflect.DeepEqual(pins(t, m)["backed"], want); time.Sleep(10 * time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatalf("pins = %v", pins(t, m))
		}
	}
}

// askedFirst has a main account at its limit, and a next one whose last reading looks fine.
func askedFirst(t *testing.T, next func(p *providers, m *machine)) (*machine, func() []string) {
	t.Helper()
	p := newProviders()
	m := newMachine(t, "a", p)
	for _, name := range []string{"main", "next", "spare"} {
		p.set(name, "10")
	}
	m.oauth("main", "main", true)
	m.oauth("spare", "spare", false)
	m.db.Add("next", "anthropic", "next", false, map[string]any{"type": "oauth", "access": "next", "refresh": "r", "expires": time.Now().Add(6 * time.Minute).UnixMilli()})
	m.db.Thread("backed", "", "", `{"sessionAccount":{"anthropic":"main"},"tallyBackupAccounts":{"anthropic":["next","spare"]}}`)
	m.eventually("read", func(s api.State) bool {
		return byName(s, "main").Usage != nil && byName(s, "next").Usage != nil && byName(s, "spare").Usage != nil
	})
	if err := m.SetFailover("anthropic", api.FailoverSettings{Enabled: true, ThresholdPercent: 2, LoginIDs: []string{"next", "spare"}}); err != nil {
		t.Fatal(err)
	}
	p.set("main", "99")
	next(p, m)
	if err := m.Observe(t.Context(), api.Observation{LoginID: "main", Windows: []api.ObservedWindow{{ID: "session", UsedPercent: 99}}}); err != nil {
		t.Fatal(err)
	}
	return m, func() []string { return pins(t, m)["backed"] }
}

func TestAnAccountThatTurnsOutUsedUpIsSkipped(t *testing.T) {
	m, pin := askedFirst(t, func(p *providers, m *machine) {
		p.set("next", "99")
		m.ahead.Add(int64(70 * time.Second))
	})
	state := m.eventually("switched", func(s api.State) bool { return active(s, m.id) != "main" })
	if got := active(state, m.id); got != "spare" {
		t.Errorf("switched to %s, which is used up", got)
	}
	deadline := time.Now().Add(10 * time.Second)
	for want := []string{"main", "next", "> spare"}; !reflect.DeepEqual(pin(), want); time.Sleep(10 * time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatalf("pin = %v", pin())
		}
	}
}

func TestATokenRefusedBeforeItsRenewalDoesNotTakeOver(t *testing.T) {
	m, pin := askedFirst(t, func(p *providers, m *machine) {
		p.refuse("next", true)
		m.ahead.Add(int64(2 * time.Minute)) // four minutes before its expiry
	})
	time.Sleep(300 * time.Millisecond)
	if got := active(m.Snapshot(), m.id); got != "main" || !reflect.DeepEqual(pin(), []string{"> main", "next", "spare"}) {
		t.Errorf("active %s, pin %v", got, pin())
	}
	if signedOut(m.Snapshot(), "next") != nil {
		t.Error("a token that is due for renewal counts as signed out")
	}
}

func TestAPinnedThreadLeavesADeadLogin(t *testing.T) {
	p := newProviders()
	m := newMachine(t, "a", p)
	for _, name := range []string{"main", "pinned", "backup"} {
		p.set(name, "10")
		m.oauth(name, name, name == "main")
	}
	m.db.Thread("backed", "", "", `{"sessionAccount":{"anthropic":"pinned"},"tallyBackupAccounts":{"anthropic":["backup"]}}`)
	m.db.Thread("alone", "", "", `{"sessionAccount":{"anthropic":"pinned"}}`)
	m.eventually("read", func(s api.State) bool {
		return byName(s, "main").Usage != nil && byName(s, "pinned").Usage != nil && byName(s, "backup").Usage != nil
	})
	settled := func(want map[string][]string) {
		t.Helper()
		deadline := time.Now().Add(10 * time.Second)
		for got := pins(t, m); !reflect.DeepEqual(got, want); got = pins(t, m) {
			if time.Now().After(deadline) {
				t.Fatalf("pins = %v, want %v", got, want)
			}
			time.Sleep(10 * time.Millisecond)
		}
	}
	p.refuse("pinned", true)
	m.pass(2 * time.Minute)
	m.pass(time.Minute)
	settled(map[string][]string{"backed": {"pinned", "> backup"}, "alone": {"pinned", "> "}})
	p.refuse("pinned", false)
	m.pass(15 * time.Minute)
	settled(map[string][]string{"backed": {"> pinned", "backup"}, "alone": {"> pinned"}})
}

func TestAnAccountKeepsItsPlaceWhenANewSignInReplacesItsLogin(t *testing.T) {
	p := newProviders()
	m := newMachine(t, "a", p)
	for _, name := range []string{"main", "work", "spare"} {
		p.set(name, "10")
		m.oauth(name, name, name == "main")
	}
	m.db.Thread("pinned", "", "", `{"sessionAccount":{"anthropic":"work"},"tallyBackupAccounts":{"anthropic":["spare"]}}`)
	m.db.Thread("backed", "", "", `{"sessionAccount":{"anthropic":"main"},"tallyBackupAccounts":{"anthropic":["work","spare"]}}`)
	m.eventually("read", func(s api.State) bool {
		return byName(s, "main").Usage != nil && byName(s, "work").Usage != nil && byName(s, "spare").Usage != nil
	})
	if err := m.SetFailover("anthropic", api.FailoverSettings{ThresholdPercent: 2, LoginIDs: []string{"work", "spare"}}); err != nil {
		t.Fatal(err)
	}

	// OpenCode is without the account for a while, and Tally restarts meanwhile.
	m.db.Exec("DELETE FROM credential WHERE id = 'work'")
	m.Refresh(t.Context())
	m.stop()
	m.start(p)
	m.eventually("gone", func(s api.State) bool {
		return m.Ready() && reflect.DeepEqual(s.Machines[0].Failover[0].LoginIDs, []string{"spare"})
	})
	m.oauth("work-again", "work", false)
	m.Refresh(t.Context())

	m.eventually("back in the list", func(s api.State) bool {
		return reflect.DeepEqual(s.Machines[0].Failover[0].LoginIDs, []string{"work-again", "spare"})
	})
	deadline := time.Now().Add(10 * time.Second)
	for want := map[string][]string{"pinned": {"> work-again", "spare"}, "backed": {"> main", "work-again", "spare"}}; !reflect.DeepEqual(pins(t, m), want); time.Sleep(10 * time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatalf("pins = %v, want %v", pins(t, m), want)
		}
	}
}

func TestAPinWaitsForAReplacedLoginThatWorks(t *testing.T) {
	p := newProviders()
	m := newMachine(t, "a", p)
	p.set("main", "100")
	p.set("work", "10")
	m.oauth("main", "main", true)
	m.oauth("work", "work", false)
	m.eventually("read", func(s api.State) bool { return byName(s, "main").Usage != nil && byName(s, "work").Usage != nil })
	m.db.Exec("DELETE FROM credential WHERE id = 'work'")
	m.oauth("work-again", "work", false)
	m.Refresh(t.Context())
	m.eventually("replaced", func(s api.State) bool {
		logins := s.Machines[0].Logins
		return len(logins) == 2 && slices.ContainsFunc(logins, func(l api.Login) bool { return l.ID == "work-again" }) && len(s.Subscriptions) == 2
	})

	stays := func(id, when string) {
		t.Helper()
		m.db.Thread(id, "", "", `{"sessionAccount":{"anthropic":"work"}}`)
		m.Refresh(t.Context())
		time.Sleep(300 * time.Millisecond)
		if got := pins(t, m)[id]; !reflect.DeepEqual(got, []string{"> work"}) {
			t.Errorf("%s, pin = %v", when, got)
		}
	}
	p.refuse("work", true)
	m.pass(11 * time.Minute)
	stays("first", "after one refusal")
	m.pass(2 * time.Minute)
	m.eventually("signed out", func(s api.State) bool { return signedOut(s, "work-again") != nil })
	stays("later", "signed out")

	p.refuse("work", false)
	m.pass(16 * time.Minute)
	deadline := time.Now().Add(10 * time.Second)
	for want := []string{"> work-again"}; !reflect.DeepEqual(pins(t, m)["first"], want) || !reflect.DeepEqual(pins(t, m)["later"], want); time.Sleep(10 * time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatalf("pins = %v", pins(t, m))
		}
	}
}

func TestAClaudeSignInWarnsBeforeItEnds(t *testing.T) {
	p := newProviders()
	p.set("main", "10")
	m := newMachine(t, "a", p)
	ends := time.Now().AddDate(0, 0, 30)
	m.db.Add("main", "anthropic", "main", true, map[string]any{"type": "oauth", "access": "main", "refresh": "r", "expires": 0,
		"metadata": map[string]any{"refreshExpires": ends.UnixMilli()}})
	m.eventually("read", func(s api.State) bool { return byName(s, "main").Usage != nil })
	notice := func() string {
		login := m.Snapshot().Machines[0].Logins[0]
		if login.NeedsSignIn {
			t.Error("a login that still works needs a sign-in")
		}
		if login.Notice == nil {
			return ""
		}
		return *login.Notice
	}
	day := func(t time.Time) string { return t.Format("Jan 2") }
	for _, step := range []struct {
		after time.Duration
		want  string
	}{
		{23 * 24 * time.Hour, ""},
		{25 * time.Hour, "between " + day(ends.Add(-3*24*time.Hour)) + " and " + day(ends) + "."},
		{3 * 24 * time.Hour, "by " + day(ends) + "."},
		{3 * 24 * time.Hour, "any day now."},
	} {
		m.ahead.Add(int64(step.after))
		if got := notice(); step.want == "" && got != "" || !strings.Contains(got, step.want) {
			t.Errorf("notice = %q, want %q", got, step.want)
		}
	}
}
