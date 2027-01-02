// Package collector keeps one machine's logins and usage readings current.
//
// Run reads OpenCode's database every few seconds, so a switched account shows
// quickly, and asks each provider for usage about every two minutes. Snapshot
// never waits for either.
package collector

import (
	"cmp"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"log/slog"
	"maps"
	"os"
	"reflect"
	"slices"
	"sync"
	"time"

	"github.com/MaxAnderson95/tally/api"
	"github.com/MaxAnderson95/tally/internal/opencode"
	"github.com/MaxAnderson95/tally/internal/provider"
	"github.com/MaxAnderson95/tally/internal/signal"
	"github.com/MaxAnderson95/tally/internal/store"
)

const (
	loginInterval    = 5 * time.Second
	usageInterval    = 2 * time.Minute
	identityInterval = time.Hour
	// refreshFloor limits how often a requested refresh reaches a provider.
	refreshFloor = 15 * time.Second
)

var backoff = []time.Duration{2 * time.Minute, 4 * time.Minute, 8 * time.Minute, 15 * time.Minute}

type Config struct {
	Machine  api.Machine
	Database string
	T3       string
	// StatePath is where readings survive a restart.
	StatePath string
	Provider  *provider.Client
	Log       *slog.Logger
	// PeerObserved returns when another machine last read a subscription's
	// usage, so machines sharing an account take turns. It may be nil.
	PeerObserved func(subscriptionID string) time.Time
	// Now defaults to time.Now.
	Now func() time.Time
}

type Collector struct {
	cfg Config

	collecting sync.Mutex // held for one whole collection
	lastT3Read time.Time  // guarded by collecting
	reading    sync.Mutex // held while reading OpenCode's database

	mu          sync.Mutex // guards everything below
	credentials []opencode.Credential
	antigravity []api.Subscription // Already cached by T3, independent of OpenCode logins.
	t3Failure   string
	openCode    api.OpenCode
	collected   bool
	saved       savedState
	published   api.State
	changes     signal.Signal
}

// savedState is what survives a restart. It holds no credentials.
type savedState struct {
	// Identities also keeps the ones of removed logins, so that Current can tell
	// which login replaced them.
	Identities map[string]identity `json:"identities"` // by OpenCode credential ID
	Logins     map[string]evidence `json:"logins"`     // by OpenCode credential ID
	Readings   map[string]reading  `json:"readings"`   // by subscription ID
}

type identity struct {
	provider.Identity
	NextAt   time.Time `json:"nextAt"`
	Failures int       `json:"failures"`
}

type reading struct {
	Usage      *api.Usage `json:"usage"`
	Plan       *string    `json:"plan"`
	ObservedAt *time.Time `json:"observedAt"`
	StartedAt  time.Time  `json:"startedAt"`
	NextAt     time.Time  `json:"nextAt"`
	CooldownAt time.Time  `json:"cooldownAt"`
	Failures   int        `json:"failures"`
	Error      *api.Fault `json:"error"`
}

func New(cfg Config) *Collector {
	if cfg.Now == nil {
		cfg.Now = time.Now
	}
	c := &Collector{cfg: cfg, saved: loadState(cfg.StatePath, cfg.Log)}
	c.published = c.build(cfg.Now())
	return c
}

// Run collects until ctx ends.
func (c *Collector) Run(ctx context.Context) {
	ticker := time.NewTicker(loginInterval)
	defer ticker.Stop()
	for {
		c.collect(ctx, false)
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
	}
}

// Refresh asks every provider for usage now and waits for the answers. A
// provider's own retry deadline still applies.
func (c *Collector) Refresh(ctx context.Context) { c.collect(ctx, true) }

// Snapshot returns the current state with time-dependent fields derived now.
func (c *Collector) Snapshot() api.State {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.build(c.cfg.Now())
}

// Ready reports whether the first collection has finished.
func (c *Collector) Ready() bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.collected
}

// Watch returns a channel that receives after each change.
func (c *Collector) Watch() (changes <-chan struct{}, stop func()) { return c.changes.Watch() }

func (c *Collector) collect(ctx context.Context, requested bool) {
	c.collecting.Lock()
	defer c.collecting.Unlock()

	c.readLogins(ctx)
	c.publish(false) // a switched login should not wait for slow providers
	c.identify(ctx)
	attempted := c.readUsage(ctx, requested)
	if ctx.Err() != nil {
		return
	}
	c.publish(attempted)
	c.mu.Lock()
	defer c.mu.Unlock()
	if !c.collected {
		c.collected = true
		c.changes.Notify() // schedules wait for this, even when nothing else changed
	}
}

// Reload reads OpenCode's logins now, without asking any provider.
func (c *Collector) Reload(ctx context.Context) {
	c.readLogins(ctx)
	c.publish(false)
}

// Login is a stored credential with its subscription's ID on every machine.
type Login struct {
	opencode.Credential
	SubscriptionID string
	SignedOut      bool // the provider refuses its token
}

// Usable reports whether the provider should accept the login's token now.
func (l Login) Usable(now time.Time) bool { return !l.SignedOut && l.Credential.Usable(now) }

func (c *Collector) Logins() []Login {
	c.mu.Lock()
	defer c.mu.Unlock()
	logins := make([]Login, 0, len(c.credentials))
	for _, cred := range c.credentials {
		id, _ := c.subscription(cred)
		logins = append(logins, Login{cred, id, c.evidence(cred).signedOut()})
	}
	return logins
}

// Observe records usage that a login's provider reported outside a collection.
// It reports whether the login exists.
func (c *Collector) Observe(loginID string, windows []api.ObservedWindow) bool {
	c.mu.Lock()
	i := slices.IndexFunc(c.credentials, func(cred opencode.Credential) bool { return cred.ID == loginID })
	if i < 0 {
		c.mu.Unlock()
		return false
	}
	c.accepted(c.credentials[i])
	id, _ := c.subscription(c.credentials[i])
	r := c.saved.Readings[id]
	if r.Usage != nil {
		usage := *r.Usage
		usage.Windows = slices.Clone(usage.Windows)
		now, complete := c.cfg.Now(), true
		for i := range usage.Windows {
			w := &usage.Windows[i]
			j := slices.IndexFunc(windows, func(seen api.ObservedWindow) bool { return seen.ID == w.ID })
			if j < 0 {
				complete = complete && w.Scope != api.ScopeAccount
				continue
			}
			w.UsedPercent, w.ObservedAt = &windows[j].UsedPercent, &now
			if windows[j].ResetsAt != nil {
				w.ResetsAt = windows[j].ResetsAt
			}
		}
		r.Usage = &usage
		if complete {
			r.ObservedAt = &now
		}
		c.saved.Readings[id] = r
	}
	c.mu.Unlock()
	c.publish(false)
	return true
}

func (c *Collector) readLogins(ctx context.Context) {
	c.reading.Lock()
	defer c.reading.Unlock()
	credentials, err := opencode.ReadCredentials(ctx, c.cfg.Database)
	if ctx.Err() != nil {
		return
	}
	now := c.cfg.Now()
	c.mu.Lock()
	defer c.mu.Unlock()
	if err != nil {
		var fault *api.Fault
		if !errors.As(err, &fault) {
			fault = &api.Fault{Code: "opencode_unavailable", Message: "Cannot read OpenCode's database."}
		}
		c.openCode.Error = fault
		return
	}
	c.credentials = credentials
	c.openCode = api.OpenCode{ReadAt: &now}
	removed := func(id string) bool {
		return !slices.ContainsFunc(credentials, func(cred opencode.Credential) bool { return cred.ID == id })
	}
	maps.DeleteFunc(c.saved.Logins, func(id string, _ evidence) bool { return removed(id) })
	current := map[string]bool{}
	for _, cred := range credentials {
		if id, _ := c.subscription(cred); id != "" {
			current[id] = true
		}
	}
	for id := range c.saved.Readings {
		if !current[id] {
			delete(c.saved.Readings, id)
		}
	}
}

// identify finds the provider account behind each credential. Answers that need
// a provider request are repeated hourly, which also keeps the plan current.
func (c *Collector) identify(ctx context.Context) {
	now := c.cfg.Now()
	c.mu.Lock()
	credentials := slices.Clone(c.credentials)
	known := make(map[string]identity, len(c.saved.Identities))
	for id, value := range c.saved.Identities {
		known[id] = value
	}
	c.mu.Unlock()

	var wait sync.WaitGroup
	for _, cred := range credentials {
		previous := known[cred.ID]
		if provider.NeedsLookup(cred) && (now.Before(previous.NextAt) || !cred.Usable(now)) {
			continue
		}
		wait.Go(func() {
			found, err := c.cfg.Provider.Identify(ctx, cred)
			if ctx.Err() != nil {
				return
			}
			next := identity{Identity: found, NextAt: now.Add(identityInterval)}
			if err != nil {
				next = previous
				next.NextAt = now.Add(backoff[min(previous.Failures, len(backoff)-1)])
				next.Failures++
				c.cfg.Log.Warn("account lookup failed", "login", cred.Label, "integration", cred.Integration, "error", err)
			}
			c.mu.Lock()
			defer c.mu.Unlock()
			// A token without readable claims must not undo an earlier match.
			if next.Key == "" {
				next.Key = previous.Key
			}
			c.saved.Identities[cred.ID] = next
		})
	}
	wait.Wait()
}

func (c *Collector) readUsage(ctx context.Context, requested bool) (attempted bool) {
	now := c.cfg.Now()
	c.mu.Lock()
	groups := map[string][]opencode.Credential{}
	for _, cred := range c.credentials {
		if cred.Kind == api.KindSubscription {
			id, _ := c.subscription(cred)
			groups[id] = append(groups[id], cred)
		}
	}
	readings := make(map[string]reading, len(groups))
	for id := range groups {
		readings[id] = c.saved.Readings[id]
	}
	c.mu.Unlock()

	var wait sync.WaitGroup
	interval := usageInterval
	if requested {
		interval = refreshFloor
	}
	if c.cfg.T3 != "" && now.Sub(c.lastT3Read) >= interval {
		c.lastT3Read = now
		wait.Go(func() { c.readAntigravity(ctx) })
	}
	for id, credentials := range groups {
		r := readings[id]
		cred, fault := c.choose(credentials, requested, now)
		if cred == nil {
			// The provider's own rejection message is more specific than this one.
			if fault != nil && (r.Error == nil || r.Error.Code != fault.Code) {
				r.Error = fault
				c.store(id, r)
				attempted = true
			}
			continue
		}
		waitingForToken := r.Error != nil && (r.Error.Code == expired.Code || r.Error.Code == rejected.Code)
		switch {
		case now.Before(r.CooldownAt):
			continue
		case requested || waitingForToken:
			if now.Sub(r.StartedAt) < refreshFloor {
				continue
			}
		case now.Before(r.NextAt):
			continue
		}
		if !requested && r.Error == nil && c.cfg.PeerObserved != nil && !c.unverified(*cred, now) {
			// The extra seconds keep the other machine ahead, so its next reading
			// arrives before this one is due.
			if next := c.cfg.PeerObserved(id).Add(usageInterval + 15*time.Second); next.After(now) {
				r.NextAt = next
				c.store(id, r)
				continue
			}
		}
		attempted = true
		wait.Go(func() { c.read(ctx, id, r, *cred, credentials) })
	}
	wait.Wait()
	return attempted
}

func (c *Collector) readAntigravity(ctx context.Context) {
	subs, err := provider.Antigravity(ctx, c.cfg.T3, c.cfg.Machine.ID)
	if ctx.Err() != nil {
		return
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	if err == nil {
		// A successful empty report also covers revoked usage access.
		c.t3Failure = ""
		c.antigravity = subs
	} else {
		if err.Error() != c.t3Failure && !errors.Is(err, os.ErrNotExist) {
			c.cfg.Log.Warn("cannot read cached T3 Code limits", "error", err)
		}
		c.t3Failure = err.Error()
		for i := range c.antigravity {
			c.antigravity[i].Reading.Error = &api.Fault{Code: "t3_unavailable", Message: "Could not read cached limits from T3 Code. Check that it is running."}
		}
	}
}

// read asks for a subscription's usage with one of its logins on this machine,
// and with the next one when the provider refuses that. It reports whether the
// provider refused the last one it asked with.
func (c *Collector) read(ctx context.Context, id string, r reading, cred opencode.Credential, credentials []opencode.Credential) (refused bool) {
	r.StartedAt = c.cfg.Now()
	for {
		result, err := c.cfg.Provider.Read(ctx, cred)
		if ctx.Err() != nil {
			return false
		}
		now := c.cfg.Now()
		if err != nil {
			c.cfg.Log.Warn("usage read failed", "login", cred.Label, "integration", cred.Integration, "error", err)
		}
		var failure *provider.Error
		if refused = errors.As(err, &failure) && failure.Rejected; !refused {
			if err == nil {
				c.mu.Lock()
				c.accepted(cred)
				c.mu.Unlock()
			}
			r.finish(result, err, now)
			break
		}
		if renewalDue(cred, now) {
			// It has run out by the provider's clock, which says nothing about the login.
			r.Error, r.CooldownAt = expired, now.Add(confirmInterval)
			break
		}
		c.mu.Lock()
		c.refused(cred)
		signedOut := c.evidence(cred).signedOut()
		c.mu.Unlock()
		next, _ := c.choose(credentials, false, now)
		if next == nil {
			// One refusal is not shown yet: the next request decides.
			r.NextAt = now.Add(confirmInterval)
			if signedOut {
				r.Error = &failure.Fault
			}
			break
		}
		cred = *next
	}
	c.store(id, r)
	return refused
}

var (
	expired  = &api.Fault{Code: "credentials_expired", Message: "This account's token has expired. OpenCode refreshes it when the account is next used."}
	rejected = &api.Fault{Code: "credentials_rejected", Message: "The provider rejected this account's token. Sign in again in OpenCode."}
)

// choose picks the login to read a subscription with: one this machine has not
// verified for a while, then the active one. Without one it may ask with now,
// it returns why, or nil when a refusal still has to be confirmed.
func (c *Collector) choose(credentials []opencode.Credential, requested bool, now time.Time) (best *opencode.Credential, fault *api.Fault) {
	c.mu.Lock()
	defer c.mu.Unlock()
	rank := func(cred opencode.Credential) int {
		switch {
		case c.evidence(cred).unverified(now):
			return 2
		case cred.Active:
			return 1
		}
		return 0
	}
	for i, cred := range credentials {
		known := c.evidence(cred)
		switch {
		case known.signedOut():
			fault = rejected
		case !cred.Usable(now) && fault == nil:
			fault = expired
		}
		if cred.Usable(now) && (requested || known.mayAsk(now)) && (best == nil || rank(cred) > rank(*best)) {
			best = &credentials[i]
		}
	}
	return best, fault
}

func (c *Collector) unverified(cred opencode.Credential, now time.Time) bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.evidence(cred).unverified(now)
}

func (r *reading) finish(result provider.Result, err error, now time.Time) {
	if err == nil {
		for i := range result.Usage.Windows {
			result.Usage.Windows[i].ObservedAt = &now
		}
		r.Usage, r.ObservedAt, r.Error = &result.Usage, &now, nil
		if result.Plan != nil {
			r.Plan = result.Plan
		}
		r.Failures, r.CooldownAt = 0, time.Time{}
		r.NextAt = now.Add(usageInterval)
		// Read again as soon as a window resets instead of up to two minutes later.
		for _, w := range result.Usage.Windows {
			if w.ResetsAt != nil && w.ResetsAt.After(now) && w.ResetsAt.Before(r.NextAt) {
				r.NextAt = *w.ResetsAt
			}
		}
		return
	}
	r.Error = &api.Fault{Code: "provider_unavailable", Message: "The usage request failed."}
	var failure *provider.Error
	if errors.As(err, &failure) {
		r.Error = &failure.Fault
	}
	r.NextAt = now.Add(backoff[min(r.Failures, len(backoff)-1)])
	r.Failures++
	if failure != nil && failure.RetryAt.After(r.NextAt) {
		r.NextAt = failure.RetryAt
	}
	r.CooldownAt = r.NextAt
}

func (c *Collector) store(id string, r reading) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.saved.Readings[id] = r
}

func (c *Collector) publish(save bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	state := c.build(c.cfg.Now())
	previous := c.published
	c.published = state
	// Neither timestamp is a change worth waking every client for.
	state.GeneratedAt, previous.GeneratedAt = time.Time{}, time.Time{}
	changed := !reflect.DeepEqual(withoutReadAt(state), withoutReadAt(previous))
	if changed {
		c.changes.Notify()
	}
	if save || changed {
		if err := store.Write(c.cfg.StatePath, c.saved); err != nil {
			c.cfg.Log.Error("cannot save readings", "error", err)
		}
	}
}

func withoutReadAt(s api.State) api.State {
	s.Machines = slices.Clone(s.Machines)
	for i := range s.Machines {
		s.Machines[i].OpenCode.ReadAt = nil
	}
	return s
}

// subscription returns the ID a credential's subscription has on every machine.
// Until the account is known, the ID is private to this machine's credential.
func (c *Collector) subscription(cred opencode.Credential) (id string, identified bool) {
	if key := c.saved.Identities[cred.ID].Key; key != "" {
		return "sub_" + key, true
	}
	return "sub_local_" + digest(c.cfg.Machine.ID + cred.ID)[:24], false
}

// Current returns the login that a login ID stands for now. A new sign-in can
// give an account a new ID and remove the old one, so an ID that OpenCode no
// longer holds stands for the newest login to the same account. Without one, the
// ID stays as it is.
func (c *Collector) Current(loginID string) string {
	c.mu.Lock()
	defer c.mu.Unlock()
	key, current := c.saved.Identities[loginID].Key, loginID
	for _, cred := range c.credentials {
		switch {
		case cred.ID == loginID:
			return loginID
		case key != "" && c.saved.Identities[cred.ID].Key == key:
			current = cred.ID
		}
	}
	return current
}

func (c *Collector) build(now time.Time) api.State {
	machine := c.cfg.Machine
	machine.OpenCode = c.openCode
	machine.Logins = []api.Login{}
	subscriptions := []api.Subscription{}
	index := map[string]int{}
	for _, cred := range c.credentials {
		id, identified := c.subscription(cred)
		machine.Logins = append(machine.Logins, api.Login{ID: cred.ID, SubscriptionID: id, Integration: cred.Integration,
			Label: cred.Label, Active: cred.Active, NeedsSignIn: cred.Secret == "" || c.evidence(cred).signedOut()})
		if _, seen := index[id]; seen {
			continue
		}
		index[id] = len(subscriptions)
		s := api.Subscription{ID: id, Provider: provider.Of(cred), Kind: cred.Kind, Name: cred.Label, Identified: identified}
		if cred.Kind == api.KindSubscription {
			r := c.saved.Readings[id]
			s.Plan = r.Plan
			if plan := c.saved.Identities[cred.ID].Plan; plan != nil {
				s.Plan = plan
			}
			s.Reading = api.Reading{ObservedAt: r.ObservedAt, Error: r.Error}
			if !r.NextAt.IsZero() && (r.Error == nil || r.Error.Code != rejected.Code) {
				s.Reading.NextAttemptAt = &r.NextAt
			}
			s.Usage = r.Usage
			s.Derive(now)
		}
		subscriptions = append(subscriptions, s)
	}
	for _, s := range c.antigravity {
		s.Derive(now)
		subscriptions = append(subscriptions, s)
	}
	slices.SortStableFunc(subscriptions, func(a, b api.Subscription) int { return cmp.Compare(a.Provider, b.Provider) })
	return api.State{SchemaVersion: api.SchemaVersion, GeneratedAt: now, MachineID: machine.ID,
		Machines: []api.Machine{machine}, Subscriptions: subscriptions}
}

func digest(value string) string {
	sum := sha256.Sum256([]byte(value))
	return hex.EncodeToString(sum[:])
}
