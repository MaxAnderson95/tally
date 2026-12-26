package collector_test

import (
	"context"
	"log/slog"
	"net/http"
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
	sent := func(want int) {
		t.Helper()
		ctx, stop := context.WithTimeout(t.Context(), 50*time.Millisecond)
		defer stop()
		c.Run(ctx) // collects once at the start
		if n := w.providers.Count(goUsage); n != want {
			t.Errorf("a rejected key was sent %d times, want %d", n, want)
		}
	}
	state := w.refresh(c)
	w.now = w.now.Add(59 * time.Minute)
	sent(1)
	w.now = w.now.Add(time.Minute)
	sent(2)
	if fault := state.Subscriptions[0].Reading.Error; fault == nil || fault.Code != "credentials_rejected" || !strings.Contains(fault.Message, "API key") {
		t.Errorf("error = %+v", fault)
	}
	w.db.Exec(`UPDATE credential SET value = '{"type":"key","key":"new"}'`)
	if sub := w.refresh(c).Subscriptions[0]; sub.Reading.Error != nil || sub.Usage == nil {
		t.Errorf("after signing in again: %+v", sub)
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
