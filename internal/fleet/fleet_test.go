package fleet_test

import (
	"context"
	"encoding/json"
	"io"
	"log/slog"
	"net"
	"net/http"
	"net/http/httptest"
	"net/http/httputil"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"testing/fstest"
	"time"

	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"

	"github.com/MaxAnderson95/tally/api"
	"github.com/MaxAnderson95/tally/internal/access"
	"github.com/MaxAnderson95/tally/internal/fleet"
	"github.com/MaxAnderson95/tally/internal/httpapi"
	"github.com/MaxAnderson95/tally/internal/testkit"
)

const (
	usageRoute   = "api.anthropic.com/api/oauth/usage"
	profileRoute = "api.anthropic.com/api/oauth/profile"
	sendRoute    = "api.anthropic.com/v1/messages"
	creditsRoute = "chatgpt.com/backend-api/wham/rate-limit-reset-credits"
	operation    = "11111111-2222-3333-4444-555555555555"
)

// providers answers for Anthropic accounts named by their token, with a used
// percentage that a test can change.
type providers struct {
	*testkit.Providers
	mu     sync.Mutex
	sonnet int // used percentage of every account's one-model window
	used   map[string]string
	paid   map[string]bool // accounts that bill beyond their plan
	dead   map[string]bool // accounts whose tokens are refused
}

func newProviders() *providers {
	p := &providers{Providers: testkit.NewProviders(), used: map[string]string{}, paid: map[string]bool{}, dead: map[string]bool{}}
	account := func(r *http.Request) string { return strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ") }
	p.Handle(profileRoute, func(r *http.Request) (int, string) {
		return 200, `{"account":{"uuid":"` + account(r) + `"},"organization":{"uuid":"org"}}`
	})
	p.Handle(usageRoute, func(r *http.Request) (int, string) {
		p.mu.Lock()
		defer p.mu.Unlock()
		if p.dead[account(r)] {
			return 401, ""
		}
		return 200, `{"five_hour":{"utilization":` + p.used[account(r)] + `,"resets_at":null},"seven_day":{"utilization":10,"resets_at":null},"seven_day_sonnet":{"utilization":` + strconv.Itoa(p.sonnet) + `,"resets_at":null},"extra_usage":{"is_enabled":` + strconv.FormatBool(p.paid[account(r)]) + `}}`
	})
	p.Respond(creditsRoute, `{"credits":[{"id":"later","status":"available","expires_at":null},{"id":"first","status":"available","expires_at":"2099-01-01T00:00:00Z"}]}`)
	p.Respond("chatgpt.com/backend-api/wham/usage", `{"plan_type":"pro"}`)
	return p
}

func (p *providers) set(account, used string) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.used[account] = used
}

func (p *providers) refuse(account string, refused bool) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.dead[account] = refused
}

func (p *providers) bills(account string) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.paid[account] = true
}

type machine struct {
	*fleet.Fleet
	t      *testing.T
	id     string
	dir    string
	db     *testkit.Database
	access *access.Store
	url    string
	stop   func()
	ahead  atomic.Int64 // how far this machine's clock runs ahead
}

func newMachine(t *testing.T, name string, p *providers) *machine {
	m := &machine{t: t, id: "machine_" + name, dir: t.TempDir(), db: testkit.NewDatabase(t)}
	service := m.db.Service(filepath.Join(m.dir, "service.json"))
	t.Cleanup(service.Close)
	m.start(p)
	return m
}

func (m *machine) start(p *providers) {
	m.t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	clients, err := access.Open(filepath.Join(m.dir, "clients.json"), "owner-token-0123456789", time.Now)
	if err != nil {
		m.t.Fatal(err)
	}
	info := api.Machine{ID: m.id, Name: strings.TrimPrefix(m.id, "machine_"), OS: "linux", Version: "test"}
	f, err := fleet.New(ctx, fleet.Config{Machine: info, StateDir: m.dir, Database: m.db.Path, Service: filepath.Join(m.dir, "service.json"), T3: m.dir,
		HTTP: &http.Client{Transport: p}, Access: clients, Log: slog.New(slog.DiscardHandler),
		Now: func() time.Time { return time.Now().Add(time.Duration(m.ahead.Load())) }})
	if err != nil {
		m.t.Fatal(err)
	}
	server := httptest.NewUnstartedServer(httpapi.New(f, clients, info, fstest.MapFS{}))
	server.Config.BaseContext = func(net.Listener) context.Context { return ctx }
	server.Start()
	done := make(chan struct{})
	go func() {
		defer close(done)
		f.Run()
	}()
	m.Fleet, m.access, m.url = f, clients, server.URL
	m.stop = sync.OnceFunc(func() {
		cancel()
		<-done
		server.Close()
	})
	m.t.Cleanup(m.stop)
}

func (m *machine) oauth(id, account string, active bool) {
	m.db.Add(id, "anthropic", account, active, map[string]any{"type": "oauth", "methodID": "m", "access": account, "refresh": "r", "expires": 0})
}

func (m *machine) link(to *machine) {
	m.t.Helper()
	code, err := to.access.NewCode(api.AccessFull)
	if err != nil {
		m.t.Fatal(err)
	}
	if err := m.Link(m.t.Context(), api.LinkRequest{URL: to.url, Code: code.Code}); err != nil {
		m.t.Fatal(err)
	}
}

func (m *machine) call(method, path, token, body string) (int, string) {
	m.t.Helper()
	req, err := http.NewRequestWithContext(m.t.Context(), method, m.url+path, strings.NewReader(body))
	if err != nil {
		m.t.Fatal(err)
	}
	req.Header.Set("Authorization", "Bearer "+token)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		m.t.Fatal(err)
	}
	defer resp.Body.Close()
	answer, _ := io.ReadAll(resp.Body)
	return resp.StatusCode, string(answer)
}

// eventually waits for a state that satisfies ok.
func (m *machine) eventually(what string, ok func(api.State) bool) api.State {
	m.t.Helper()
	deadline := time.Now().Add(10 * time.Second)
	for {
		state := m.Snapshot()
		if ok(state) {
			return state
		}
		if time.Now().After(deadline) {
			last, _ := json.Marshal(state)
			m.t.Fatalf("%s: never %s; last state %s", m.id, what, last)
		}
		time.Sleep(10 * time.Millisecond)
	}
}

func active(state api.State, machineID string) string {
	for _, m := range state.Machines {
		for _, l := range m.Logins {
			if m.ID == machineID && l.Active {
				return l.ID
			}
		}
	}
	return ""
}

func byName(state api.State, name string) (found api.Subscription) {
	for _, s := range state.Subscriptions {
		if s.Name == name {
			return s
		}
	}
	return found
}

// Use a local T3 installation so a test can only read its own fixture.
func (m *machine) t3Report(report string) {
	m.t.Helper()
	base := filepath.Join(m.dir, "serve")
	write := func(path, contents string) {
		if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
			m.t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte(contents), 0o700); err != nil {
			m.t.Fatal(err)
		}
	}
	write(filepath.Join(base, "limits.json"), report)
	write(filepath.Join(base, "runtime/versions/1.0.0/t3"), `#!/bin/sh
test "$#" = 4 && test "$1 $2 $3" = "usage limits --base-dir" || exit 1
cat "$4/limits.json"
`)
	write(filepath.Join(base, "userdata/server-runtime.json"), `{"serverVersion":"1.0.0"}`)
	m.ahead.Add(int64(time.Minute))
	m.Refresh(m.t.Context())
}

func TestAntigravityLimits(t *testing.T) {
	m := newMachine(t, "test", newProviders())
	m.t3Report(`{"cached":true,"readAt":"2031-01-01T01:00:00Z","accounts":[
		{"driver":"codex","id":"ignore","limits":{"windows":[]}},
		{"driver":"antigravity","id":"env:one","email":"one@example.test","displayName":"Personal","plan":"Pro",
		"limits":{"checkedAt":"2025-01-01T00:00:00Z","windows":[
			{"id":"gemini-5h","label":"Session","windowDurationMins":300,"usedPercent":100,"resetsAt":"2025-01-01T02:00:00Z"},
			{"id":"gemini-weekly","label":"Weekly","windowDurationMins":10080,"usedPercent":23.4,"remainingPercent":77},
			{"id":"3p-5h","windowDurationMins":300,"usedPercent":0,"resetsAt":"1970-01-01T00:00:00Z"},
			{"id":"3p-weekly","windowDurationMins":10080,"usedPercent":10},
			{"id":"other","label":"Other limit","usedPercent":90}
		]}},
		{"driver":"antigravity","id":"env:two","email":"two@example.test",
		"limits":{"checkedAt":"2025-01-02T00:00:00Z","windows":[{"id":"gemini-5h","usedPercent":30}]}}
	]}`)
	s := m.Snapshot()
	one, two := byName(s, "Personal"), byName(s, "two@example.test")
	if len(s.Subscriptions) != 2 || len(s.Machines[0].Logins) != 0 || len(s.Machines[0].Failover) != 0 ||
		!one.Identified || !two.Identified || one.ID == two.ID || one.Provider != "antigravity" || one.Plan == nil || *one.Plan != "Pro" {
		t.Fatalf("accounts: %+v", s)
	}
	if !one.Reading.Stale || one.Reading.Error != nil || one.Reading.ObservedAt.Year() != 2025 {
		t.Fatalf("import replaced the observation time: %+v", one.Reading)
	}
	for minutes, stale := range map[int]bool{6: false, 10: true} {
		sample := one
		sample.Derive(one.Reading.ObservedAt.Add(time.Duration(minutes) * time.Minute))
		if sample.Reading.Stale != stale {
			t.Errorf("at %d minutes stale = %v", minutes, sample.Reading.Stale)
		}
	}
	w := one.Usage.Windows
	if len(w) != 5 || *w[0].RemainingPercent != 0 || !w[0].ResetPassed || *w[1].RemainingPercent != 76.6 ||
		*w[2].RemainingPercent != 100 || w[2].ResetsAt != nil || *w[3].DurationSeconds != 604800 {
		t.Fatalf("limits: %+v", w)
	}
	for i, label := range []string{"Gemini 5-hour", "Gemini weekly", "Claude/GPT 5-hour", "Claude/GPT weekly", "Other limit"} {
		if w[i].Label != label || w[i].Scope != api.ScopeModel || !w[i].Overview {
			t.Errorf("window %d: %+v", i, w[i])
		}
	}
	if err := m.SetPins([]string{one.ID}); err != nil {
		t.Fatal(err)
	}
	if m.Switch(t.Context(), one.ID) == nil || m.PinThread(t.Context(), "thread", one.Provider, api.ThreadPinRequest{LoginID: one.ID}) == nil ||
		m.SetFailover(one.Provider, api.FailoverSettings{Enabled: true}) == nil ||
		m.SetWarmup(t.Context(), one.ID, api.WarmupSettings{Enabled: true, Model: "gemini"}) == nil {
		t.Fatal("a quota-only account accepted a login operation")
	}
	m.t3Report(`{"cached":false,"accounts":[]}`)
	if got := byName(m.Snapshot(), one.Name); got.Reading.Error == nil || got.Usage == nil || !got.Reading.ObservedAt.Equal(*one.Reading.ObservedAt) {
		t.Errorf("failed read lost the previous reading: %+v", got)
	}
	m.t3Report(`{"cached":true,"accounts":[]}`)
	if len(m.Snapshot().Subscriptions) != 0 {
		t.Error("retained accounts after T3 removed them")
	}
}

func TestLinkedAntigravityAccounts(t *testing.T) {
	p := newProviders()
	a, b := newMachine(t, "a", p), newMachine(t, "b", p)
	const report = `{"cached":true,"accounts":[
		{"driver":"antigravity","id":"env:one","email":"shared@example.test","limits":{"checkedAt":"2025-01-01T00:00:00Z","windows":[{"id":"gemini-weekly","usedPercent":40}]}},
		{"driver":"antigravity","id":"env:two","displayName":"Unknown","limits":{"checkedAt":"2025-01-01T00:00:00Z","windows":[{"id":"gemini-weekly","usedPercent":50}]}}
	]}`
	a.t3Report(report)
	b.t3Report(strings.NewReplacer("shared@", "SHARED@", "env:one", "env:other", "2025-", "2026-", ":40}", ":60}").Replace(report))
	a.link(b)
	a.eventually("the newest shared quota and two machine-local accounts", func(s api.State) bool {
		shared := byName(s, "shared@example.test")
		return len(s.Subscriptions) == 3 && shared.Identified && *shared.Usage.Windows[0].RemainingPercent == 40 &&
			!byName(s, "Unknown").Identified
	})
}

func pair(t *testing.T) (a, b *machine, p *providers) {
	p = newProviders()
	for _, name := range []string{"shared", "only-b"} {
		p.set(name, "10")
	}
	a, b = newMachine(t, "a", p), newMachine(t, "b", p)
	a.oauth("a-shared", "shared", true)
	b.oauth("b-shared", "shared", false)
	b.oauth("b-only", "only-b", true)
	a.Refresh(t.Context())
	b.Refresh(t.Context())
	a.link(b)
	for _, m := range []*machine{a, b} {
		m.eventually("merged", func(s api.State) bool {
			return len(s.Machines) == 2 && len(s.Subscriptions) == 2 && s.Machines[1].Connection == api.ConnectionOnline && len(s.Machines[1].Logins) > 0
		})
	}
	return a, b, p
}

func TestLinkedMachinesShareSubscriptionsAndCommands(t *testing.T) {
	a, b, _ := pair(t)

	// A switch asked of one server happens on the other machine only.
	status, body := a.call("POST", "/api/v2/machines/machine_b/active", "owner-token-0123456789", `{"loginId":"b-shared"}`)
	if status != 200 || !strings.Contains(body, `"loginId"`) && active(a.Snapshot(), "machine_b") != "b-shared" {
		t.Fatalf("switch answered %d: %s", status, body)
	}
	if got := active(b.Snapshot(), "machine_b"); got != "b-shared" {
		t.Errorf("active on b = %s", got)
	}
	if got := active(a.Snapshot(), "machine_a"); got != "a-shared" {
		t.Errorf("active on a = %s", got)
	}

	// Colors and pins chosen on one server reach the other.
	shared := byName(a.Snapshot(), "shared").ID
	color := 5
	if err := a.Update(shared, api.SubscriptionUpdate{Color: &color}); err != nil {
		t.Fatal(err)
	}
	if err := b.SetPins([]string{shared}); err != nil {
		t.Fatal(err)
	}
	for _, m := range []*machine{a, b} {
		m.eventually("the shared color and pin", func(s api.State) bool {
			return byName(s, "shared").Color == 5 && len(s.Pins) == 1 && s.Pins[0] == shared
		})
	}
}

func TestNameAndIconFollowTheMachineEverywhere(t *testing.T) {
	a, b, p := pair(t)
	looks := func(name, icon string) func(api.State) bool {
		return func(s api.State) bool {
			i := slices.IndexFunc(s.Machines, func(m api.Machine) bool { return m.ID == b.id })
			m := s.Machines[i]
			return m.Name == name && m.Icon == icon && m.DefaultName == "b"
		}
	}
	a.eventually("the defaults", looks("b", "server"))

	// Set for b on a, it shows on both and survives a restart of b.
	if status, body := a.call("PUT", "/api/v2/machines/machine_b/profile", "owner-token-0123456789", `{"name":" Büro ","icon":"cloud"}`); status != 200 {
		t.Fatalf("profile answered %d: %s", status, body)
	}
	a.eventually("the new looks", looks("Büro", "cloud"))
	b.stop()
	b.start(p)
	b.eventually("the saved looks", looks("Büro", "cloud"))
	if b.Name() != "Büro" {
		t.Errorf("b introduces itself as %s", b.Name())
	}

	if err := b.SetProfile(api.MachineProfile{Icon: "server"}); err != nil {
		t.Fatal(err)
	}
	b.eventually("the defaults again", looks("b", "server"))
	for _, bad := range []string{strings.Repeat("x", 65), "two\nlines"} {
		if b.SetProfile(api.MachineProfile{Name: bad, Icon: "server"}) == nil {
			t.Errorf("accepted the name %q", bad)
		}
	}
}

func TestPartialObservationWinsOverAnotherMachinesReading(t *testing.T) {
	a, b, _ := pair(t)
	if err := a.Observe(t.Context(), api.Observation{LoginID: "a-shared", Windows: []api.ObservedWindow{{ID: "session", UsedPercent: 98.5}}}); err != nil {
		t.Fatal(err)
	}
	for _, m := range []*machine{a, b} {
		m.eventually("the new session usage beside the old weekly one", func(s api.State) bool {
			w := byName(s, "shared").Usage.Windows
			return *w[0].UsedPercent == 98.5 && *w[1].UsedPercent == 10
		})
	}
}

func TestLinkingSeparatesClashingColors(t *testing.T) {
	p := newProviders()
	p.set("only-a", "10")
	p.set("only-b", "10")
	a, b := newMachine(t, "a", p), newMachine(t, "b", p)
	a.oauth("a-only", "only-a", true)
	b.oauth("b-only", "only-b", true)
	for _, m := range []*machine{a, b} {
		m.Refresh(t.Context())
		m.eventually("a first color", func(s api.State) bool { return len(s.Subscriptions) == 1 && s.Subscriptions[0].Identified })
	}
	a.link(b)
	for _, m := range []*machine{a, b} {
		m.eventually("two colors", func(s api.State) bool {
			return len(s.Subscriptions) == 2 && s.Subscriptions[0].Color != s.Subscriptions[1].Color &&
				byName(a.Snapshot(), "only-a").Color == byName(b.Snapshot(), "only-a").Color
		})
	}
}

func TestMarkedAccountsMergeAndSeparateEverywhere(t *testing.T) {
	a, b, _ := pair(t)
	state := a.Snapshot()
	shared, other := byName(state, "shared").ID, byName(state, "only-b").ID
	if err := a.Update(other, api.SubscriptionUpdate{SameAs: &shared}); err != nil {
		t.Fatal(err)
	}
	b.eventually("one subscription", func(s api.State) bool {
		return len(s.Subscriptions) == 1 && slices.Equal(s.Subscriptions[0].Merged, []api.Merged{{ID: other, Name: "only-b"}}) && s.Machines[0].Logins[1].SubscriptionID == shared
	})
	none := ""
	if err := b.Update(shared, api.SubscriptionUpdate{SameAs: &none}); err != nil {
		t.Fatal(err)
	}
	a.eventually("two subscriptions", func(s api.State) bool { return len(s.Subscriptions) == 2 })
}

func TestOfflineMachineKeepsItsLastReportAndReconnects(t *testing.T) {
	a, b, p := pair(t)
	a.stop()
	b.eventually("offline", func(s api.State) bool { return s.Machines[1].Connection == api.ConnectionOffline })
	if got := active(b.Snapshot(), "machine_a"); got != "a-shared" {
		t.Errorf("last known active login = %q", got)
	}
	if status, body := b.call("POST", "/api/v2/machines/machine_a/active", "owner-token-0123456789", `{"loginId":"a-shared"}`); status != 503 {
		t.Errorf("a command for an offline machine answered %d: %s", status, body)
	}
	a.start(p)
	b.eventually("online again", func(s api.State) bool { return s.Machines[1].Connection == api.ConnectionOnline })

	// Unlinking on one side removes the other side's access and entry.
	if err := a.Unlink(t.Context(), "machine_b"); err != nil {
		t.Fatal(err)
	}
	b.eventually("alone", func(s api.State) bool { return len(s.Machines) == 1 })
	if n := len(b.access.Clients()); n != 0 {
		t.Errorf("b still accepts %d clients", n)
	}
}

func TestFailoverSwitchesOnlyToListedAccountsWithAllowance(t *testing.T) {
	p := newProviders()
	p.set("main", "50")
	p.set("full", "99")
	p.set("spare", "20")
	m := newMachine(t, "a", p)
	m.oauth("main", "main", true)
	m.oauth("full", "full", false)
	m.oauth("spare", "spare", false)
	m.db.Add("key", "anthropic", "key", false, map[string]any{"type": "key", "key": "sk"})
	m.eventually("read", func(s api.State) bool {
		return byName(s, "main").Usage != nil && byName(s, "full").Usage != nil && byName(s, "spare").Usage != nil
	})
	observe := func(login string, used float64) {
		t.Helper()
		if err := m.Observe(t.Context(), api.Observation{LoginID: login, Windows: []api.ObservedWindow{{ID: "session", UsedPercent: used}}}); err != nil {
			t.Fatal(err)
		}
	}
	rule := api.FailoverSettings{Enabled: true, ThresholdPercent: 2, LoginIDs: []string{"full"}}
	if err := m.SetFailover("anthropic", rule); err != nil {
		t.Fatal(err)
	}
	observe("main", 98)
	state := m.eventually("explained", func(s api.State) bool { return s.Machines[0].Failover[0].Problem != nil })
	if got := active(state, m.id); got != "main" {
		t.Fatalf("switched to %s, which is used up or not listed", got)
	}
	rule.LoginIDs = []string{"full", "spare"}
	if err := m.SetFailover("anthropic", rule); err != nil {
		t.Fatal(err)
	}
	state = m.eventually("switched", func(s api.State) bool { return active(s, m.id) == "spare" && s.Machines[0].Failover[0].Last != nil })
	if last := state.Machines[0].Failover[0].Last; last.FromLoginID != "main" || last.ToLoginID != "spare" {
		t.Errorf("last switch = %+v", last)
	}
}

func TestManualSwitchSleepsUntilTwoHoursAfterTheLastChange(t *testing.T) {
	p := newProviders()
	m := newMachine(t, "a", p)
	p.set("main", "10")
	p.set("low", "99")
	m.oauth("main", "main", true)
	m.oauth("low", "low", false)
	m.Refresh(t.Context())
	rule := api.FailoverSettings{Enabled: true, ThresholdPercent: 2, LoginIDs: []string{"main"}}
	if err := m.SetFailover("anthropic", rule); err != nil {
		t.Fatal(err)
	}
	switchTo := func(id string) api.Failover {
		t.Helper()
		if err := m.Switch(t.Context(), id); err != nil {
			t.Fatal(err)
		}
		return m.Snapshot().Machines[0].Failover[0]
	}
	if switchTo("main").SleepingUntil != nil {
		t.Fatal("selecting the active account put failover to sleep")
	}
	if m.Switch(t.Context(), "missing") == nil || m.Snapshot().Machines[0].Failover[0].SleepingUntil != nil {
		t.Fatal("a failed switch put failover to sleep")
	}
	first := switchTo("low")
	if !first.Enabled || first.SleepingUntil == nil || first.NextLoginID != nil || first.Problem != nil {
		t.Fatalf("after manual switch: %+v", first)
	}
	m.pass(time.Hour)
	if again := switchTo("low"); again.SleepingUntil == nil || !again.SleepingUntil.Equal(*first.SleepingUntil) {
		t.Fatal("selecting the same account extended sleep")
	}
	switchTo("main")
	last := switchTo("low")
	if last.SleepingUntil == nil || last.SleepingUntil.Sub(*first.SleepingUntil) < time.Hour {
		t.Fatal("a new switch did not restart sleep")
	}
	m.stop()
	m.start(p)
	m.pass(119 * time.Minute)
	s := m.eventually("reloaded", func(s api.State) bool { return m.Ready() && len(s.Machines[0].Failover) > 0 })
	if got := s.Machines[0].Failover[0]; active(s, m.id) != "low" || got.SleepingUntil == nil || !got.SleepingUntil.Equal(*last.SleepingUntil) {
		t.Fatalf("after restart: %+v", got)
	}
	m.pass(time.Minute)
	s = m.eventually("automatic switch after sleep", func(s api.State) bool {
		return active(s, m.id) == "main" && s.Machines[0].Failover[0].Last != nil
	})
	if got := s.Machines[0].Failover[0]; got.SleepingUntil != nil || got.Last.FromLoginID != "low" {
		t.Fatalf("after automatic switch: %+v", got)
	}
}

func TestManualSwitchWinsDuringFailoverCheck(t *testing.T) {
	p := newProviders()
	m := newMachine(t, "a", p)
	for _, name := range []string{"main", "low", "spare"} {
		p.set(name, "99")
		m.oauth(name, name, name == "main")
	}
	p.set("spare", "10")
	m.Refresh(t.Context())
	checking, release := make(chan struct{}), make(chan struct{})
	unblock := sync.OnceFunc(func() { close(release) })
	defer unblock()
	p.Handle(usageRoute, func(r *http.Request) (int, string) {
		close(checking)
		select {
		case <-release:
		case <-r.Context().Done():
		}
		return 200, `{"five_hour":{"utilization":10,"resets_at":null}}`
	})
	m.ahead.Add(int64(70 * time.Second))
	if err := m.SetFailover("anthropic", api.FailoverSettings{Enabled: true, ThresholdPercent: 2, LoginIDs: []string{"spare"}}); err != nil {
		t.Fatal(err)
	}
	select {
	case <-checking:
	case <-time.After(5 * time.Second):
		t.Fatal("failover did not check the spare account")
	}
	if err := m.Switch(t.Context(), "low"); err != nil {
		t.Fatal(err)
	}
	changes, stop := m.Watch()
	defer stop()
	unblock()
	select {
	case <-changes:
	case <-time.After(5 * time.Second):
		t.Fatal("failover did not finish")
	}
	s := m.Snapshot()
	if got := s.Machines[0].Failover[0]; active(s, m.id) != "low" || got.Last != nil || got.SleepingUntil == nil {
		t.Fatalf("stale failover overrode manual selection: %+v", got)
	}
}

func TestWakeFailoverOnLinkedMachineKeepsSettings(t *testing.T) {
	a, b, _ := pair(t)
	openAI(b)
	b.Refresh(t.Context())
	rule := api.FailoverSettings{Enabled: true, ThresholdPercent: 2, LoginIDs: []string{"b-only"}}
	if err := b.SetFailover("anthropic", rule); err != nil {
		t.Fatal(err)
	}
	if err := b.SetFailover("openai", api.FailoverSettings{Enabled: true, ThresholdPercent: 3}); err != nil {
		t.Fatal(err)
	}
	call := func(path, body string) api.Failover {
		t.Helper()
		status, answer := a.call("POST", "/api/v2/machines/machine_b/"+path, "owner-token-0123456789", body)
		var s api.State
		if status != 200 || json.Unmarshal([]byte(answer), &s) != nil {
			t.Fatalf("%s: %d %s", path, status, answer)
		}
		if s.Machines[0].Failover[0].SleepingUntil != nil || s.Machines[1].Failover[1].SleepingUntil != nil {
			t.Fatal("sleep affected another machine or provider")
		}
		return s.Machines[1].Failover[0]
	}
	before := call("active", `{"loginId":"b-shared"}`)
	if before.SleepingUntil == nil || before.NextLoginID != nil {
		t.Fatalf("linked switch: %+v", before)
	}
	rule.ThresholdPercent = 7
	if err := b.SetFailover("anthropic", rule); err != nil {
		t.Fatal(err)
	}
	if got := b.Snapshot().Machines[0].Failover[0]; got.SleepingUntil == nil || !got.SleepingUntil.Equal(*before.SleepingUntil) {
		t.Fatal("editing the threshold ended sleep")
	}
	for range 2 {
		got := call("failover/anthropic/wake", "")
		if !got.Enabled || got.SleepingUntil != nil || got.ThresholdPercent != 7 || got.NextLoginID == nil || *got.NextLoginID != "b-only" {
			t.Fatalf("after waking: %+v", got)
		}
	}
	call("active", `{"loginId":"b-only"}`)
	b.stop()
	a.eventually("offline during sleep", func(s api.State) bool {
		return s.Machines[1].Connection == api.ConnectionOffline && s.Machines[1].Failover[0].SleepingUntil != nil
	})
	a.ahead.Add(int64(2 * time.Hour))
	if got := a.Snapshot().Machines[1].Failover[0]; got.SleepingUntil != nil || !got.Enabled {
		t.Fatalf("offline after sleep: %+v", got)
	}
}

func TestOpenCodeSwitchSleepsUntilWoken(t *testing.T) {
	p := newProviders()
	m := newMachine(t, "a", p)
	p.set("main", "10")
	p.set("low", "99")
	m.oauth("main", "main", true)
	m.oauth("low", "low", false)
	m.Refresh(t.Context())
	rule := api.FailoverSettings{Enabled: true, ThresholdPercent: 2, LoginIDs: []string{"main"}}
	if err := m.SetFailover("anthropic", rule); err != nil {
		t.Fatal(err)
	}
	m.db.Exec("UPDATE credential SET active = (id = 'low')")
	m.Refresh(t.Context())
	m.eventually("sleeping", func(s api.State) bool {
		return active(s, m.id) == "low" && s.Machines[0].Failover[0].SleepingUntil != nil
	})
	if err := m.WakeFailover("anthropic"); err != nil {
		t.Fatal(err)
	}
	m.eventually("switched immediately", func(s api.State) bool { return active(s, m.id) == "main" })
	m.stop()
	m.db.Exec("UPDATE credential SET active = (id = 'low')")
	m.start(p)
	m.eventually("sleeping after an OpenCode switch while stopped", func(s api.State) bool {
		return m.Ready() && active(s, m.id) == "low" && s.Machines[0].Failover[0].SleepingUntil != nil
	})
	rule.Enabled = false
	if err := m.SetFailover("anthropic", rule); err != nil {
		t.Fatal(err)
	}
	if err := m.Switch(t.Context(), "main"); err != nil {
		t.Fatal(err)
	}
	if got := m.Snapshot().Machines[0].Failover[0]; got.Enabled || got.SleepingUntil != nil {
		t.Fatalf("disabled failover: %+v", got)
	}
}

func openAI(m *machine) {
	m.db.Add("chatgpt", "openai", "chatgpt", true, map[string]any{"type": "oauth", "methodID": "m", "refresh": "r", "expires": 0,
		"access": "h.eyJodHRwczovL2FwaS5vcGVuYWkuY29tL2F1dGgiOnsiY2hhdGdwdF91c2VyX2lkIjoidSJ9fQ.s", "metadata": map[string]any{"accountID": "workspace"}})
}

func TestResetIsSentOnceAndUnknownOutcomeBlocks(t *testing.T) {
	p := newProviders()
	m := newMachine(t, "a", p)
	openAI(m)
	id := m.eventually("identified", func(s api.State) bool { return byName(s, "chatgpt").Identified }).Subscriptions[0].ID
	consume := creditsRoute + "/consume"
	var sent string
	p.Handle(consume, func(r *http.Request) (int, string) {
		body, _ := io.ReadAll(r.Body)
		sent = string(body)
		return 502, ""
	})
	req := api.ResetRequest{OperationID: operation, SubscriptionID: id}
	for range 2 {
		got, err := m.UseReset(t.Context(), req)
		if err != nil || got.State != api.ResetUnknown {
			t.Fatalf("reset = %+v, %v", got, err)
		}
	}
	if n := p.Count(consume); n != 1 || !strings.Contains(sent, `"first"`) {
		t.Errorf("sent %d requests, the last %s; want one, for the credit that expires first", n, sent)
	}
	next := req
	next.OperationID = strings.Replace(operation, "1", "9", 1)
	if _, err := m.UseReset(t.Context(), next); err == nil {
		t.Error("an unknown outcome did not block the next reset")
	}
	if _, err := m.AcknowledgeReset(operation); err != nil {
		t.Fatal(err)
	}
	p.Respond(consume, `{"code":"reset"}`)
	if got, err := m.UseReset(t.Context(), next); err != nil || got.State != api.ResetConfirmed {
		t.Errorf("after acknowledging: %+v, %v", got, err)
	}
}

func TestInterruptedResetIsNeverSentAgain(t *testing.T) {
	p := newProviders()
	m := newMachine(t, "a", p)
	openAI(m)
	id := m.eventually("identified", func(s api.State) bool { return byName(s, "chatgpt").Identified }).Subscriptions[0].ID
	m.stop()
	journal := `[{"id":"` + operation + `","machineId":"machine_a","subscriptionId":"` + id + `","creditId":"first","state":"pending","maySend":true,
		"createdAt":"2026-01-01T00:00:00Z","updatedAt":"2026-01-01T00:00:00Z"}]`
	if err := os.WriteFile(filepath.Join(m.dir, "resets.json"), []byte(journal), 0o600); err != nil {
		t.Fatal(err)
	}
	m.start(p)
	got, err := m.UseReset(t.Context(), api.ResetRequest{OperationID: operation, SubscriptionID: id})
	if err != nil || got.State != api.ResetUnknown || p.Count(creditsRoute+"/consume") != 0 {
		t.Errorf("after a crash: %+v, %v, %d sent", got, err, p.Count(creditsRoute+"/consume"))
	}
}

func TestOnlyOneMachineWarmsUpASubscription(t *testing.T) {
	a, b, _ := pair(t)
	id := byName(a.Snapshot(), "shared").ID
	on := api.WarmupSettings{Enabled: true, Model: "m"}
	if err := b.SetWarmup(t.Context(), id, on); err != nil {
		t.Fatal(err)
	}
	a.eventually("warm-ups on b", func(s api.State) bool { w := byName(s, "shared").Warmup; return w != nil && w.MachineID == "machine_b" })
	if err := a.SetWarmup(t.Context(), id, on); err != nil {
		t.Fatal(err)
	}
	for _, m := range []*machine{a, b} {
		m.eventually("warm-ups on a", func(s api.State) bool {
			w := byName(s, "shared").Warmup
			return w != nil && w.Enabled && w.MachineID == "machine_a"
		})
	}
}

func TestDroppedLinkDoesNotInterruptAReset(t *testing.T) {
	a, b, p := pair(t)
	openAI(b)
	b.Refresh(t.Context())
	id := byName(a.eventually("identified", func(s api.State) bool { return byName(s, "chatgpt").Identified }), "chatgpt").ID
	asked, cancelled := make(chan struct{}), make(chan bool, 1)
	p.Handle(creditsRoute+"/consume", func(r *http.Request) (int, string) {
		close(asked)
		select {
		case <-r.Context().Done():
			cancelled <- true
		case <-time.After(time.Second):
			cancelled <- false
		}
		return 200, `{"code":"reset"}`
	})
	body := `{"operationId":"` + operation + `","subscriptionId":"` + id + `","creditId":null}`
	go func() {
		_, _, _ = a.Do(context.Background(), "machine_b", "POST", "/api/v2/machines/machine_b/resets", []byte(body))
	}()
	<-asked
	a.stop()
	if <-cancelled {
		t.Error("the request that spends the credit was cancelled")
	}
	b.eventually("confirmed", func(s api.State) bool {
		r := byName(s, "chatgpt").LastReset
		return r != nil && r.State == api.ResetConfirmed
	})
}

func TestRepeatedResetOnAnotherMachineIsNotSent(t *testing.T) {
	a, b, p := pair(t)
	for _, m := range []*machine{a, b} {
		openAI(m)
		m.Refresh(t.Context())
	}
	p.Respond(creditsRoute+"/consume", `{"code":"reset"}`)
	id := byName(a.Snapshot(), "chatgpt").ID
	req := api.ResetRequest{OperationID: operation, SubscriptionID: id}
	if _, err := a.UseReset(t.Context(), req); err != nil {
		t.Fatal(err)
	}
	b.eventually("the reset on a", func(s api.State) bool {
		r := byName(s, "chatgpt").LastReset
		return r != nil && r.State == api.ResetConfirmed
	})
	if got, err := b.UseReset(t.Context(), req); err != nil || got.MachineID != "machine_a" || p.Count(creditsRoute+"/consume") != 1 {
		t.Errorf("repeated on b: %+v, %v, %d sent", got, err, p.Count(creditsRoute+"/consume"))
	}
}

// write replaces a state file. The machine must be stopped.
func (m *machine) write(file, content string) {
	m.t.Helper()
	if err := os.WriteFile(filepath.Join(m.dir, file), []byte(content), 0o600); err != nil {
		m.t.Fatal(err)
	}
}

func TestAccountsMarkedAsTheSameSendOneWarmup(t *testing.T) {
	p := newProviders()
	p.set("one", "0")
	p.set("two", "0")
	p.Respond(sendRoute, "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}\ndata: {\"type\":\"message_stop\"}\n")
	m := newMachine(t, "a", p)
	m.oauth("one", "one", true)
	m.oauth("two", "two", false)
	state := m.eventually("identified", func(s api.State) bool { return byName(s, "one").Usage != nil && byName(s, "two").Usage != nil })
	one, two := byName(state, "one").ID, byName(state, "two").ID
	if err := m.Update(two, api.SubscriptionUpdate{SameAs: &one}); err != nil {
		t.Fatal(err)
	}
	m.stop()
	due := `{"enabled":true,"model":"m","startTime":null,"nextAt":"` + time.Now().Add(-time.Minute).UTC().Format(time.RFC3339) + `"}`
	m.write("warmups.json", `{"`+one+`":`+due+`,"`+two+`":`+due+`}`)
	m.start(p)
	m.eventually("sent", func(s api.State) bool {
		return len(s.Subscriptions) == 1 && s.Subscriptions[0].Warmup.Message == "Scheduled after the current window"
	})
	if n := p.Count(sendRoute); n != 1 {
		t.Errorf("sent %d warm-ups", n)
	}
	// One save replaces both schedules, whichever login is active.
	if err := m.SetWarmup(t.Context(), one, api.WarmupSettings{}); err != nil {
		t.Fatal(err)
	}
	if w := m.Snapshot().Subscriptions[0].Warmup; w.Enabled || w.LastAttemptAt == nil {
		t.Errorf("after turning warm-ups off: %+v", w)
	}
}

func TestWarmupsMoveWithTheirLastAttemptAndStopFromAnywhere(t *testing.T) {
	a, b, p := pair(t)
	p.set("shared", "0")
	id := byName(a.Snapshot(), "shared").ID
	sent := time.Now().Add(-time.Minute).UTC().Truncate(time.Second)
	b.stop()
	b.write("warmups.json", `{"`+id+`":{"enabled":true,"model":"m","startTime":null,"lastAttemptAt":"`+sent.Format(time.RFC3339)+`"}}`)
	b.start(p)
	// The new server has a new address, so the machines link again.
	a.link(b)
	on := func(machineID string) func(api.State) bool {
		return func(s api.State) bool {
			w := byName(s, "shared").Warmup
			return s.Machines[1].Connection == api.ConnectionOnline && w != nil && w.Enabled && w.MachineID == machineID
		}
	}
	a.eventually("warm-ups on b", on("machine_b"))
	if err := a.SetWarmup(t.Context(), id, api.WarmupSettings{Enabled: true, Model: "m"}); err != nil {
		t.Fatal(err)
	}
	a.ahead.Store(int64(30 * time.Second)) // or the usage was read too recently to read again
	a.Refresh(t.Context())
	w := byName(a.eventually("scheduled on a", func(s api.State) bool { return on("machine_a")(s) && byName(s, "shared").Warmup.NextAt != nil }), "shared").Warmup
	if w.NextAt.Before(sent.Add(5 * time.Hour)) {
		t.Errorf("the next warm-up is at %s, within five hours of the last at %s", w.NextAt, sent)
	}
	b.eventually("warm-ups on a", on("machine_a"))
	if err := b.SetWarmup(t.Context(), id, api.WarmupSettings{Model: "m"}); err != nil {
		t.Fatal(err)
	}
	a.eventually("off", func(s api.State) bool { return !byName(s, "shared").Warmup.Enabled })
}

func TestUnlinkedMachineCannotUseAnOpenConnection(t *testing.T) {
	_, b, _ := pair(t)
	code, err := b.access.NewCode(api.AccessFull)
	if err != nil {
		t.Fatal(err)
	}
	_, token, err := b.access.Pair(api.PairRequest{Code: code.Code, Name: "c", MachineID: "machine_c"})
	if err != nil {
		t.Fatal(err)
	}
	if err := b.Accept("machine_c", "c"); err != nil {
		t.Fatal(err)
	}
	open := func() *websocket.Conn {
		conn, _, err := websocket.Dial(t.Context(), b.url+"/api/v2/link", &websocket.DialOptions{HTTPHeader: http.Header{"Authorization": {"Bearer " + token}}})
		if err != nil {
			t.Fatal(err)
		}
		conn.SetReadLimit(1 << 20)
		return conn
	}
	// closed waits until the server ends the connection.
	closed := func(conn *websocket.Conn) {
		t.Helper()
		ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
		defer cancel()
		for {
			var message any
			if wsjson.Read(ctx, conn, &message) != nil {
				break
			}
		}
		if ctx.Err() != nil {
			t.Error("the connection stayed open")
		}
	}
	early, late := open(), open()
	request := map[string]any{"request": map[string]any{"id": 1, "method": "POST", "path": "/api/v2/machines/machine_b/active", "body": map[string]any{"loginId": "b-shared"}}}
	if err := wsjson.Write(t.Context(), early, request); err != nil {
		t.Fatal(err)
	}
	closed(early)
	if got := active(b.Snapshot(), "machine_b"); got != "b-only" {
		t.Errorf("a connection that never reported switched to %s", got)
	}
	if err := b.Unlink(t.Context(), "machine_c"); err != nil {
		t.Fatal(err)
	}
	report := map[string]any{"update": map[string]any{"state": api.State{SchemaVersion: api.SchemaVersion, Machines: []api.Machine{{ID: "machine_c", Name: "c"}}}}}
	if err := wsjson.Write(t.Context(), late, report); err != nil {
		t.Fatal(err)
	}
	closed(late)
	if n := len(b.Snapshot().Machines); n != 2 {
		t.Errorf("an unlinked machine added itself back: %d machines", n)
	}
}

func TestUnknownColorsAreIgnored(t *testing.T) {
	p := newProviders()
	p.set("one", "10")
	m := newMachine(t, "a", p)
	m.oauth("one", "one", true)
	id := m.eventually("identified", func(s api.State) bool { return byName(s, "one").Identified }).Subscriptions[0].ID
	m.stop()
	m.write("shared.json", `{"colors":{"`+id+`":{"value":7,"at":"2026-01-01T00:00:00Z"}}}`)
	m.start(p)
	m.eventually("a known color", func(s api.State) bool { return byName(s, "one").ID == id && byName(s, "one").Color < 6 })
}

func TestLinkedMachineEndsWithTheLatestChange(t *testing.T) {
	a, b, _ := pair(t)
	for range 20 {
		var wait sync.WaitGroup
		for threshold := range 12 {
			wait.Go(func() {
				_ = a.SetFailover("anthropic", api.FailoverSettings{ThresholdPercent: float64(threshold)})
			})
		}
		wait.Wait()
		want := a.Snapshot().Machines[0].Failover[0].ThresholdPercent
		b.eventually("the last threshold", func(s api.State) bool { return s.Machines[1].Failover[0].ThresholdPercent == want })
		time.Sleep(20 * time.Millisecond) // an older report would arrive by now
		if got := b.Snapshot().Machines[1].Failover[0].ThresholdPercent; got != want {
			t.Fatalf("b has %g, a has %g", got, want)
		}
	}
}

func TestWatchersHearOnlyAboutChanges(t *testing.T) {
	a, _, _ := pair(t)
	id := byName(a.Snapshot(), "shared").ID
	if err := a.SetPins([]string{id}); err != nil {
		t.Fatal(err)
	}
	changes, stop := a.Watch()
	defer stop()
	for quiet := false; !quiet; {
		select {
		case <-changes:
		case <-time.After(300 * time.Millisecond):
			quiet = true
		}
	}
	if err := a.SetPins([]string{id}); err != nil {
		t.Fatal(err)
	}
	select {
	case <-changes:
		t.Error("the same pins were announced again")
	case <-time.After(300 * time.Millisecond):
	}
}

func TestFailoverLeavesOnlyAKeyItChose(t *testing.T) {
	p := newProviders()
	p.set("main", "99")
	p.set("spare", "99")
	m := newMachine(t, "a", p)
	m.oauth("main", "main", true)
	m.oauth("spare", "spare", false)
	m.db.Add("key", "anthropic", "key", false, map[string]any{"type": "key", "key": "sk"})
	m.eventually("read", func(s api.State) bool {
		return len(s.Machines[0].Logins) == 3 && byName(s, "main").Usage != nil && byName(s, "spare").Usage != nil
	})

	// OpenCode switches, but its answers are lost from here on.
	service := filepath.Join(m.dir, "service.json")
	info, err := os.ReadFile(service)
	if err != nil {
		t.Fatal(err)
	}
	var opencode struct{ URL, Password string }
	if err := json.Unmarshal(info, &opencode); err != nil {
		t.Fatal(err)
	}
	target, _ := url.Parse(opencode.URL)
	forward := httputil.NewSingleHostReverseProxy(target)
	lossy := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodPost {
			forward.ServeHTTP(httptest.NewRecorder(), r)
			w.WriteHeader(http.StatusBadGateway)
			return
		}
		forward.ServeHTTP(w, r)
	}))
	defer lossy.Close()
	m.write("service.json", strings.Replace(string(info), opencode.URL, lossy.URL, 1))

	if err := m.SetFailover("anthropic", api.FailoverSettings{Enabled: true, ThresholdPercent: 2, LoginIDs: []string{"spare", "key"}}); err != nil {
		t.Fatal(err)
	}
	m.eventually("on the key", func(s api.State) bool { return active(s, m.id) == "key" && s.Machines[0].Failover[0].Last != nil })
	later := func() {
		m.ahead.Add(int64(3 * time.Minute))
		m.Refresh(t.Context())
	}
	p.set("spare", "10")
	later()
	m.eventually("back on a subscription", func(s api.State) bool { return active(s, m.id) == "spare" })

	// Tally chose the key once more, but then a person left it and came back.
	p.set("spare", "99")
	later()
	m.eventually("on the key again", func(s api.State) bool {
		return active(s, m.id) == "key" && s.Machines[0].Failover[0].Last.ToLoginID == "key"
	})
	changes, stop := m.Watch()
	defer stop()
	_ = m.Switch(t.Context(), "main")
	for active(m.Snapshot(), m.id) != "main" || len(changes) == 0 {
		time.Sleep(time.Millisecond)
	}
	time.Sleep(50 * time.Millisecond)
	_ = m.Switch(t.Context(), "key")
	p.set("spare", "10")
	m.ahead.Add(int64(2 * time.Hour)) // the manual choice must still hold once failover wakes
	later()
	time.Sleep(200 * time.Millisecond)
	if got := active(m.Snapshot(), m.id); got != "key" {
		t.Errorf("left the key a person chose for %s", got)
	}
}
