package collector_test

import (
	"context"
	"log/slog"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/MaxAnderson95/tally/api"
	"github.com/MaxAnderson95/tally/internal/collector"
	"github.com/MaxAnderson95/tally/internal/provider"
	"github.com/MaxAnderson95/tally/internal/testkit"
)

const goUsage = "opencode.ai/zen/go/v1/usage"

func TestT3ReadWarnings(t *testing.T) {
	w := newWorld(t)
	var log strings.Builder
	w.config.Log = slog.New(slog.NewTextHandler(&log, nil))
	w.config.T3 = t.TempDir()
	c := collector.New(w.config)
	w.refresh(c)
	if log.Len() != 0 {
		t.Fatalf("missing T3 installation: %s", log.String())
	}
	dir := filepath.Join(w.config.T3, "userdata")
	if err := os.Mkdir(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "server-runtime.json"), []byte("invalid"), 0o600); err != nil {
		t.Fatal(err)
	}
	w.refresh(c)
	w.refresh(c)
	if strings.Count(log.String(), "invalid T3 Code runtime") != 1 {
		t.Fatalf("expected a single warning with the cause: %s", log.String())
	}
}

type world struct {
	t         *testing.T
	db        *testkit.Database
	providers *testkit.Providers
	now       time.Time
	config    collector.Config
}

func newWorld(t *testing.T) *world {
	w := &world{t: t, db: testkit.NewDatabase(t), providers: testkit.NewProviders(), now: time.Date(2030, 1, 1, 12, 0, 0, 0, time.UTC)}
	w.config = collector.Config{
		Machine:   api.Machine{ID: "machine_1", Name: "one", OS: "linux", Version: "test"},
		Database:  w.db.Path,
		StatePath: filepath.Join(t.TempDir(), "state", "readings.json"),
		Provider:  &provider.Client{HTTP: &http.Client{Transport: w.providers}},
		Log:       slog.New(slog.DiscardHandler),
		Now:       func() time.Time { return w.now },
	}
	return w
}

func (w *world) usage(percent string) {
	w.providers.Respond(goUsage, `{"usage":{"rolling":{"percent":`+percent+`,"resetsAt":"2030-01-01T15:00:00Z"}}}`)
}

func (w *world) key(id, label string, active bool, key string) {
	w.db.Add(id, "opencode-go", label, active, map[string]any{"type": "key", "key": key})
}

func (w *world) refresh(c *collector.Collector) api.State {
	w.t.Helper()
	w.now = w.now.Add(time.Minute)
	c.Refresh(w.t.Context())
	return c.Snapshot()
}

func TestOneSubscriptionPerAccount(t *testing.T) {
	w := newWorld(t)
	w.usage("50")
	w.key("c1", "Main", false, "same")
	w.key("c2", "Copy", true, "same")
	w.db.Add("c3", "anthropic", "API", true, map[string]any{"type": "key", "key": "sk"})
	state := w.refresh(collector.New(w.config))

	if len(state.Subscriptions) != 2 || len(state.Machines[0].Logins) != 3 {
		t.Fatalf("got %d subscriptions and %d logins, want 2 and 3", len(state.Subscriptions), len(state.Machines[0].Logins))
	}
	if n := w.providers.Count(goUsage); n != 1 {
		t.Errorf("one account was read %d times", n)
	}
	key, sub := state.Subscriptions[0], state.Subscriptions[1]
	if key.Kind != api.KindAPIKey || key.Usage != nil || key.Reading.Stale || key.Reading.Error != nil {
		t.Errorf("API key = %+v", key)
	}
	window := sub.Usage.Windows[0]
	if !sub.Identified || sub.Reading.Stale || *window.RemainingPercent != 50 {
		t.Errorf("subscription = %+v", sub)
	}
	// Half used 2h01m into five hours runs out at about 14:02, before the 15:00 reset.
	if window.RunsOutAt == nil || window.RunsOutAt.Format("15:04") != "14:02" {
		t.Errorf("runs out at %v", window.RunsOutAt)
	}
}

func TestUsedUpWindowHasNoRunOutTime(t *testing.T) {
	w := newWorld(t)
	w.usage("100")
	w.key("c1", "One", true, "k1")
	window := w.refresh(collector.New(w.config)).Subscriptions[0].Usage.Windows[0]
	if *window.RemainingPercent != 0 || window.RunsOutAt != nil {
		t.Errorf("window = %+v", window)
	}
}

func TestSwitchedLoginShowsWithoutAProviderRead(t *testing.T) {
	w := newWorld(t)
	w.usage("1")
	w.key("c1", "One", true, "k1")
	w.key("c2", "Two", false, "k2")
	c := collector.New(w.config)
	w.refresh(c)
	changes, stop := c.Watch()
	defer stop()

	w.db.Exec("UPDATE credential SET active = (id = 'c2')")
	c.Refresh(t.Context()) // inside the refresh floor, so only the database is read
	if n := w.providers.Count(goUsage); n != 2 {
		t.Errorf("providers were read %d times, want 2", n)
	}
	logins := c.Snapshot().Machines[0].Logins
	if logins[0].Active || !logins[1].Active {
		t.Errorf("logins = %+v", logins)
	}
	select {
	case <-changes:
	default:
		t.Error("watchers were not told about the switch")
	}
	c.Refresh(t.Context())
	select {
	case <-changes:
		t.Error("watchers were woken although nothing changed")
	default:
	}
}

func TestReadingsSurviveFailureAndRestart(t *testing.T) {
	w := newWorld(t)
	w.usage("10")
	w.key("c1", "One", true, "k1")
	c := collector.New(w.config)
	w.refresh(c)
	w.providers.Handle(goUsage, func(*http.Request) (int, string) { return 503, "" })
	w.refresh(c)
	reads := w.providers.Count(goUsage)

	restarted := collector.New(w.config)
	state := w.refresh(restarted)
	sub := state.Subscriptions[0]
	if sub.Usage == nil || *sub.Usage.Windows[0].UsedPercent != 10 || !sub.Reading.Stale || sub.Reading.Error == nil {
		t.Errorf("after failure and restart: %+v", sub)
	}
	if n := w.providers.Count(goUsage); n != reads {
		t.Error("a requested refresh ignored the cooldown after a failure")
	}
	w.now = w.now.Add(3 * time.Hour)
	if state := restarted.Snapshot(); !state.Subscriptions[0].Usage.Windows[0].ResetPassed {
		t.Error("a window past its reset still looks current")
	}
}

// step collects as Run does, some time after the last collection.
func (w *world) step(c *collector.Collector, after time.Duration) api.State {
	w.t.Helper()
	w.now = w.now.Add(after)
	ctx, stop := context.WithTimeout(w.t.Context(), 50*time.Millisecond)
	defer stop()
	c.Run(ctx) // collects once at the start
	return c.Snapshot()
}

func TestRejectedTokenWaitsForANewOne(t *testing.T) {
	w := newWorld(t)
	w.key("c1", "One", true, "old")
	w.providers.Handle(goUsage, func(r *http.Request) (int, string) {
		if strings.HasSuffix(r.Header.Get("Authorization"), "old") {
			return 401, ""
		}
		return 200, `{"usage":{"rolling":{"percent":1}}}`
	})
	c := collector.New(w.config)
	check := func(after time.Duration, sent int, signedOut bool) {
		t.Helper()
		state := w.step(c, after)
		if n := w.providers.Count(goUsage); n != sent {
			t.Errorf("a rejected key was sent %d times, want %d", n, sent)
		}
		if got := state.Machines[0].Logins[0].NeedsSignIn; got != signedOut {
			t.Errorf("needs sign-in = %t after %d refusals", got, sent)
		}
		if fault := state.Subscriptions[0].Reading.Error; signedOut != (fault != nil && fault.Code == "credentials_rejected" && strings.Contains(fault.Message, "API key")) {
			t.Errorf("error = %+v after %d refusals", fault, sent)
		}
	}
	// One refusal can be a fault of the provider's, so a second one decides.
	check(0, 1, false)
	check(59*time.Second, 1, false)
	check(time.Second, 2, true)
	check(14*time.Minute, 2, true)
	c = collector.New(w.config)
	check(0, 2, true)
	check(time.Minute, 3, true)

	w.db.Exec(`UPDATE credential SET value = '{"type":"key","key":"new"}'`)
	state := w.step(c, 5*time.Second)
	if state.Machines[0].Logins[0].NeedsSignIn {
		t.Error("still needs a sign-in with a new key")
	}
	if sub := w.refresh(c).Subscriptions[0]; sub.Reading.Error != nil || sub.Usage == nil {
		t.Errorf("after signing in again: %+v", sub)
	}
}

func TestOnlyALastingRefusalMeansSignedOut(t *testing.T) {
	w := newWorld(t)
	w.key("c1", "One", true, "k1")
	status := 200
	w.providers.Handle(goUsage, func(*http.Request) (int, string) { return status, `{"usage":{"rolling":{"percent":1}}}` })
	c := collector.New(w.config)
	for _, answer := range []int{200, 401, 200, 401, 503, 429, 500, 403, 503, 200} {
		status = answer
		if state := w.step(c, 20*time.Minute); state.Machines[0].Logins[0].NeedsSignIn {
			t.Errorf("signed out after an answer of %d", answer)
		}
	}
	// A model's answer proves that the token works, as a usage reading does.
	status = 401
	w.step(c, 20*time.Minute)
	c.Observe("c1", nil)
	if state := w.step(c, 20*time.Minute); state.Machines[0].Logins[0].NeedsSignIn {
		t.Error("signed out although a model answered between two refusals")
	}
}

func TestEachLoginIsJudgedByItsOwnRequests(t *testing.T) {
	w := newWorld(t)
	refused := map[string]bool{}
	w.providers.Respond("api.anthropic.com/api/oauth/profile", `{"account":{"uuid":"a"},"organization":{"uuid":"o"}}`)
	const usage = "api.anthropic.com/api/oauth/usage"
	w.providers.Handle(usage, func(r *http.Request) (int, string) {
		if refused[strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")] {
			return 401, ""
		}
		return 200, `{"five_hour":{"utilization":10,"resets_at":null}}`
	})
	oauth := func(id string, active bool) {
		w.db.Add(id, "anthropic", id, active, map[string]any{"type": "oauth", "access": id, "refresh": "r", "expires": 0})
	}
	oauth("c1", true)
	// Another machine reads the account the whole time, which says nothing about this login.
	w.config.PeerObserved = func(string) time.Time { return w.now }
	c := collector.New(w.config)
	w.step(c, 0)
	w.step(c, 9*time.Minute)
	if n := w.providers.Count(usage); n != 1 {
		t.Errorf("read %d times while another machine did, want 1", n)
	}
	refused["c1"] = true
	for range 5 {
		w.step(c, time.Minute)
	}
	if state := c.Snapshot(); !state.Machines[0].Logins[0].NeedsSignIn {
		t.Error("a dead login looks fine because another machine's works")
	}

	// A second login to the same account keeps the reading current.
	oauth("c2", false)
	for range 5 {
		w.step(c, time.Minute)
	}
	state := c.Snapshot()
	if logins := state.Machines[0].Logins; !logins[0].NeedsSignIn || logins[1].NeedsSignIn {
		t.Errorf("logins = %+v", logins)
	}
	if reading := state.Subscriptions[0].Reading; len(state.Subscriptions) != 1 || reading.Error != nil {
		t.Errorf("reading = %+v", reading)
	}
}

func TestARefusedRenewalMeansSignedOut(t *testing.T) {
	w := newWorld(t)
	w.providers.Respond("api.anthropic.com/api/oauth/usage", `{"five_hour":{"utilization":10,"resets_at":null}}`)
	value := func(token string, expires time.Duration) map[string]any {
		return map[string]any{"type": "oauth", "access": token, "refresh": "r", "expires": w.now.Add(expires).UnixMilli()}
	}
	w.db.Add("c1", "anthropic", "Work", true, value("t1", 8*time.Hour))
	c := collector.New(w.config)
	report := func(want bool) {
		t.Helper()
		if !c.RenewalRefused(t.Context(), "c1") {
			t.Error("the login is unknown")
		}
		if got := c.Snapshot().Machines[0].Logins[0].NeedsSignIn; got != want {
			t.Errorf("needs sign-in = %t, want %t", got, want)
		}
	}
	report(false) // about an older token, because this one is fresh
	// This machine's clock is slow, so the token runs out before it should.
	w.now = w.now.Add(8*time.Hour - 5*time.Minute)
	w.providers.Handle("api.anthropic.com/api/oauth/usage", func(*http.Request) (int, string) { return 401, "" })
	for range 4 {
		if w.step(c, time.Minute).Machines[0].Logins[0].NeedsSignIn {
			t.Fatal("a token that ran out counts as signed out")
		}
	}
	report(true)
	if c = collector.New(w.config); !w.step(c, time.Hour).Machines[0].Logins[0].NeedsSignIn {
		t.Error("a restart forgot that the login is signed out")
	}
	if c.Works(t.Context(), "c1") {
		t.Error("a signed-out login works")
	}

	w.db.Exec("DELETE FROM credential")
	w.db.Add("c1", "anthropic", "Work", true, value("t2", 8*time.Hour))
	if w.step(c, 5*time.Second).Machines[0].Logins[0].NeedsSignIn {
		t.Error("still signed out after a new sign-in")
	}
	if c.RenewalRefused(t.Context(), "gone") {
		t.Error("an unknown login was accepted")
	}
}

func TestExpiredTokenIsNotSent(t *testing.T) {
	w := newWorld(t)
	w.db.Add("c1", "anthropic", "Work", true, map[string]any{"type": "oauth", "methodID": "m", "access": "t", "refresh": "r", "expires": w.now.UnixMilli()})
	sub := w.refresh(collector.New(w.config)).Subscriptions[0]
	if sub.Identified || sub.Reading.Error == nil || sub.Reading.Error.Code != "credentials_expired" {
		t.Errorf("subscription = %+v", sub)
	}
	if n := w.providers.Count("api.anthropic.com/api/oauth/usage") + w.providers.Count("api.anthropic.com/api/oauth/profile"); n != 0 {
		t.Errorf("an expired token was sent %d times", n)
	}
}

func TestLoginsSurviveAnUnreadableDatabase(t *testing.T) {
	w := newWorld(t)
	w.usage("1")
	w.key("c1", "One", true, "k1")
	c := collector.New(w.config)
	w.refresh(c)
	w.db.Exec("ALTER TABLE credential RENAME TO moved")
	machine := w.refresh(c).Machines[0]
	if machine.OpenCode.Error == nil || len(machine.Logins) != 1 {
		t.Errorf("machine = %+v", machine)
	}
}

func TestReadyOnlyAfterProvidersAnswer(t *testing.T) {
	w := newWorld(t)
	w.key("c1", "One", true, "k1")
	c := collector.New(w.config)
	w.providers.Handle(goUsage, func(*http.Request) (int, string) {
		if c.Ready() {
			t.Error("ready while the first usage read is still running")
		}
		if n := len(c.Snapshot().Machines[0].Logins); n != 1 {
			t.Errorf("%d logins visible during the read, want 1", n)
		}
		return 200, `{"usage":{}}`
	})
	w.refresh(c)
	if !c.Ready() {
		t.Error("not ready after the first collection")
	}
}
