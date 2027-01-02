// Package fleet answers for this machine and every machine linked to it, and
// carries out the commands that change them.
//
// Each machine owns its logins, failover rules, warm-ups and resets, and only
// that machine changes them. A command for another machine travels over the
// link and runs there. Colors, pins and "same account" marks are shared: every
// machine keeps a copy, and the newest value wins.
package fleet

import (
	"cmp"
	"context"
	"log/slog"
	"net/http"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/MaxAnderson95/tally/api"
	"github.com/MaxAnderson95/tally/internal/access"
	"github.com/MaxAnderson95/tally/internal/activity"
	"github.com/MaxAnderson95/tally/internal/collector"
	"github.com/MaxAnderson95/tally/internal/opencode"
	"github.com/MaxAnderson95/tally/internal/provider"
	"github.com/MaxAnderson95/tally/internal/signal"
	"github.com/MaxAnderson95/tally/internal/store"
)

// tick is how often schedules are checked when nothing else happens.
const tick = 10 * time.Second

type Config struct {
	Machine  api.Machine
	StateDir string
	Database string // OpenCode's credential database
	Service  string // OpenCode's service.json
	T3       string // T3 Code's directory for thread IDs and cached quotas
	HTTP     *http.Client
	Access   *access.Store
	Log      *slog.Logger
	Now      func() time.Time
}

type Fleet struct {
	cfg      Config
	provider *provider.Client
	logins   *collector.Collector
	activity *activity.Reader
	changes  signal.Signal
	dirty    chan struct{}
	ctx      context.Context
	work     work

	// Machine serves this machine's own /api/v2/machines routes. It is set
	// before Run.
	Machine http.Handler

	switching sync.Mutex // held while the active login changes
	pinning   sync.Mutex // held while a thread's pin changes

	// unmoved is when a session last could not be moved. Only step uses it.
	unmoved map[string]time.Time

	mu       sync.Mutex // guards everything below
	shared   shared
	profile  api.MachineProfile   // what a person chose; empty fields follow the machine
	failover map[string]*failover // by integration
	warmups  map[string]*warmup   // by subscription ID
	resets   []*reset             // oldest first
	links    []link               // machines this one connects to
	seen     map[string]*remote   // linked machines' last reports
	peers    map[string]*peer     // open connections, by machine ID
	dialing  map[string]context.CancelFunc
	told     api.State // what watchers last heard about
}

// work counts everything that may still write state, so Run can wait for it
// before the state directory's lock is released.
type work struct {
	mu      sync.Mutex
	running sync.WaitGroup
	ended   bool
}

// begin reports false once the fleet has stopped. Otherwise the caller must
// call running.Done.
func (w *work) begin() bool {
	w.mu.Lock()
	defer w.mu.Unlock()
	if !w.ended {
		w.running.Add(1)
	}
	return !w.ended
}

func (w *work) start(run func()) {
	if w.begin() {
		go func() {
			defer w.running.Done()
			run()
		}()
	}
}

// end lets nothing new begin and waits for the rest.
func (w *work) end() {
	w.mu.Lock()
	w.ended = true
	w.mu.Unlock()
	w.running.Wait()
}

// remote is the last thing a linked machine reported.
type remote struct {
	Machine       api.Machine        `json:"machine"`
	Subscriptions []api.Subscription `json:"subscriptions"`
	LastSeenAt    *time.Time         `json:"lastSeenAt"`
	Problem       *api.Fault         `json:"-"`
}

// New prepares a fleet that lives until ctx ends.
func New(ctx context.Context, cfg Config) (*Fleet, error) {
	f := &Fleet{
		ctx:      ctx,
		cfg:      cfg,
		provider: &provider.Client{HTTP: cfg.HTTP},
		activity: &activity.Reader{Database: cfg.Database, PricesPath: filepath.Join(cfg.StateDir, "prices.json"), HTTP: cfg.HTTP, Log: cfg.Log, Now: cfg.Now},
		dirty:    make(chan struct{}, 1),
		failover: map[string]*failover{},
		warmups:  map[string]*warmup{},
		seen:     map[string]*remote{},
		peers:    map[string]*peer{},
		dialing:  map[string]context.CancelFunc{},
		unmoved:  map[string]time.Time{},
	}
	for name, value := range map[string]any{"shared": &f.shared, "failover": &f.failover, "warmups": &f.warmups,
		"profile": &f.profile, "resets": &f.resets, "links": &f.links, "machines": &f.seen} {
		// A damaged file stops the server: guessing could spend a reset twice.
		if err := store.Read(f.file(name), value); err != nil {
			return nil, err
		}
	}
	f.shared.dropUnknownColors()
	f.recoverResets()
	f.logins = collector.New(collector.Config{
		Machine: cfg.Machine, Database: cfg.Database, T3: cfg.T3, StatePath: f.file("readings"),
		Provider: f.provider, Log: cfg.Log, Now: cfg.Now, PeerObserved: f.peerObserved,
	})
	return f, nil
}

func (f *Fleet) file(name string) string { return filepath.Join(f.cfg.StateDir, name+".json") }

func (f *Fleet) save(name string, value any) error {
	if err := store.Write(f.file(name), value); err != nil {
		f.cfg.Log.Error("cannot save", "file", name, "error", err)
		return &api.Fault{Code: "not_saved", Message: "Tally could not save this change to disk."}
	}
	return nil
}

// Run collects, keeps links open and acts on schedules until the fleet's
// context ends, then waits for work in progress.
func (f *Fleet) Run() {
	ctx := f.ctx
	defer f.work.end()
	f.mu.Lock()
	for _, l := range f.links {
		f.dial(l)
	}
	f.mu.Unlock()
	f.work.start(func() { f.logins.Run(ctx) })

	collected, stop := f.logins.Watch()
	defer stop()
	ticker := time.NewTicker(tick)
	defer ticker.Stop()
	for {
		f.step(ctx)
		select {
		case <-ctx.Done():
			return
		case <-collected:
		case <-f.dirty:
		case <-ticker.C:
		}
	}
}

// changed asks Run to act on, send and announce a change.
func (f *Fleet) changed() {
	select {
	case f.dirty <- struct{}{}:
	default:
	}
}

func (f *Fleet) step(ctx context.Context) {
	f.assignColors()
	f.runFailover(ctx)
	f.movePinnedThreads(ctx)
	f.runWarmups(ctx)
	f.broadcast()
	state := f.Snapshot()
	f.mu.Lock()
	quiet := reflect.DeepEqual(timeless(state), timeless(f.told))
	f.told = state
	f.mu.Unlock()
	if !quiet {
		f.changes.Notify()
	}
}

func (f *Fleet) Watch() (changes <-chan struct{}, stop func()) { return f.changes.Watch() }

func (f *Fleet) Ready() bool { return f.logins.Ready() }

// Refresh reads usage on every machine that can be reached.
func (f *Fleet) Refresh(ctx context.Context) {
	var wait sync.WaitGroup
	wait.Go(func() { f.logins.Refresh(ctx) })
	f.mu.Lock()
	for id := range f.peers {
		wait.Go(func() { _, _, _ = f.Forward(ctx, id, http.MethodPost, refreshPath, nil) })
	}
	f.mu.Unlock()
	wait.Wait()
}

// local is this machine as it reports itself, with its own subscription IDs.
func (f *Fleet) local() api.State {
	state := f.logins.Snapshot()
	ends := map[string]time.Time{}
	for _, l := range f.logins.Logins() {
		ends[l.ID] = l.SignInEndsAt
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	m := &state.Machines[0]
	now := f.cfg.Now()
	m.Connection, m.LastSeenAt = api.ConnectionLocal, &now
	m.Failover = f.failoverState(m.Logins)
	complete(m)
	f.dress(m)
	for i, l := range m.Logins {
		m.Logins[i].Notice = signInNotice(l, ends[l.ID], m.Name, now)
	}
	for i := range state.Subscriptions {
		s := &state.Subscriptions[i]
		if w := f.warmups[s.ID]; w != nil {
			s.Warmup = w.state(m.ID)
		}
		for _, r := range f.resets {
			if r.SubscriptionID == s.ID && !s.LastReset.Blocking() {
				operation := r.ResetOperation
				s.LastReset = &operation
			}
		}
	}
	return state
}

// Snapshot is this machine and every linked one, each subscription once.
func (f *Fleet) Snapshot() api.State {
	state := f.local()
	f.mu.Lock()
	defer f.mu.Unlock()
	now := f.cfg.Now()
	reports := make([]*remote, 0, len(f.seen))
	for _, r := range f.seen {
		reports = append(reports, r)
	}
	slices.SortFunc(reports, func(a, b *remote) int {
		return cmp.Or(strings.Compare(a.Machine.Name, b.Machine.Name), strings.Compare(a.Machine.ID, b.Machine.ID))
	})
	all := state.Subscriptions
	for _, r := range reports {
		m := r.Machine
		complete(&m)
		m.Connection, m.LastSeenAt, m.Problem = api.ConnectionOffline, r.LastSeenAt, r.Problem
		if f.peers[m.ID] != nil {
			m.Connection, m.LastSeenAt, m.Problem = api.ConnectionOnline, &now, nil
		}
		state.Machines = append(state.Machines, m)
		all = append(all, r.Subscriptions...)
	}
	state.Subscriptions = f.shared.merge(all, now)
	for i := range state.Machines {
		logins := slices.Clone(state.Machines[i].Logins)
		for j := range logins {
			logins[j].SubscriptionID = f.shared.canonical(logins[j].SubscriptionID)
		}
		state.Machines[i].Logins = logins
	}
	state.Pins = f.shared.pins(state)
	setNext(state)
	return state
}

func (f *Fleet) peerObserved(subscriptionID string) (latest time.Time) {
	f.mu.Lock()
	defer f.mu.Unlock()
	want := f.shared.canonical(subscriptionID)
	for id := range f.peers {
		if f.seen[id] == nil {
			continue
		}
		for _, s := range f.seen[id].Subscriptions {
			at := s.Reading.ObservedAt
			if f.shared.canonical(s.ID) == want && s.Reading.Error == nil && at != nil && at.After(latest) {
				latest = *at
			}
		}
	}
	return latest
}

// find returns the merged subscription with this ID or marked as it.
func find(state api.State, id string) (api.Subscription, error) {
	for _, s := range state.Subscriptions {
		if s.ID == id || slices.ContainsFunc(s.Merged, func(m api.Merged) bool { return m.ID == id }) {
			return s, nil
		}
	}
	return api.Subscription{}, &api.Fault{Code: "not_found", Message: "There is no such subscription."}
}

// login picks this machine's stored credential for a subscription, one with a
// working token first.
func (f *Fleet) login(subscriptionID string) (collector.Login, error) {
	f.mu.Lock()
	want := f.shared.canonical(subscriptionID)
	same := func(l collector.Login) bool { return f.shared.canonical(l.SubscriptionID) == want }
	f.mu.Unlock()
	logins := f.logins.Logins()
	f.mu.Lock()
	defer f.mu.Unlock()
	now := f.cfg.Now()
	var best *collector.Login
	for i, l := range logins {
		if same(l) && (best == nil || !best.Usable(now) || l.Active && l.Usable(now)) {
			best = &logins[i]
		}
	}
	switch {
	case best == nil:
		return collector.Login{}, &api.Fault{Code: "not_found", Message: "This machine is not signed in to that subscription."}
	case best.SignedOut:
		return *best, &api.Fault{Code: "credentials_rejected", Message: "This account is signed out on this machine. Sign in to it again in OpenCode."}
	case !best.Usable(now):
		return *best, &api.Fault{Code: "credentials_expired", Message: "This account's token has expired on this machine. OpenCode refreshes it when the account is next used."}
	}
	return *best, nil
}

// Switch makes a login this machine's default account.
func (f *Fleet) Switch(ctx context.Context, loginID string) error {
	f.switching.Lock()
	defer f.switching.Unlock()
	f.logins.Reload(ctx)
	logins := f.logins.Logins()
	i := slices.IndexFunc(logins, func(l collector.Login) bool { return l.ID == loginID })
	if i < 0 {
		return &api.Fault{Code: "not_found", Message: "This machine has no such login."}
	}
	if logins[i].Active {
		return nil
	}
	if err := f.activate(ctx, loginID); err != nil {
		return err
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	if rule := f.failover[logins[i].Integration]; rule != nil {
		rule.manualSwitch(loginID, f.cfg.Now())
		// The account already changed. Keep it protected even if the save fails.
		return f.save("failover", f.failover)
	}
	return nil
}

// activate runs under switching. OpenCode can switch without its answer arriving.
func (f *Fleet) activate(ctx context.Context, loginID string) error {
	err := opencode.Activate(ctx, f.cfg.Service, loginID)
	f.logins.Reload(ctx)
	f.changed()
	if err != nil && slices.ContainsFunc(f.logins.Logins(), func(l collector.Login) bool { return l.ID == loginID && l.Active }) {
		return nil
	}
	return err
}

func (f *Fleet) Observe(ctx context.Context, o api.Observation) error {
	known := false
	if o.RenewalRefused {
		known = f.logins.RenewalRefused(ctx, o.LoginID)
	} else {
		known = f.logins.Observe(o.LoginID, o.Windows)
	}
	if !known {
		return &api.Fault{Code: "not_found", Message: "This machine has no such login."}
	}
	return nil
}

func (f *Fleet) Activity(ctx context.Context) (api.Activity, error) {
	result, err := f.activity.Read(ctx)
	result.MachineID = f.cfg.Machine.ID
	return result, err
}

func (f *Fleet) Models(ctx context.Context, subscriptionID string) (api.Models, error) {
	login, err := f.login(subscriptionID)
	if err != nil {
		return api.Models{}, err
	}
	models, err := f.provider.Models(ctx, login.Credential)
	return api.Models{Models: models}, providerFault(err)
}

// providerFault keeps a provider's error readable for clients.
func providerFault(err error) error {
	if failure, ok := err.(*provider.Error); ok { //nolint:errorlint // provider returns it unwrapped
		return &failure.Fault
	}
	return err
}

func unchanged(a, b update) bool {
	a.State, b.State = timeless(a.State), timeless(b.State)
	return reflect.DeepEqual(a, b)
}

// timeless is a state without the times that pass by themselves.
func timeless(s api.State) api.State {
	s.GeneratedAt = time.Time{}
	s.Machines = slices.Clone(s.Machines)
	for i := range s.Machines {
		s.Machines[i].LastSeenAt = nil
		s.Machines[i].OpenCode.ReadAt = nil
	}
	return s
}
