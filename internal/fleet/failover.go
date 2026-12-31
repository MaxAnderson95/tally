package fleet

import (
	"context"
	"errors"
	"fmt"
	"slices"
	"strconv"
	"time"

	"github.com/MaxAnderson95/tally/api"
	"github.com/MaxAnderson95/tally/internal/collector"
)

const (
	defaultThreshold = 2
	// failoverPause keeps a failed or fresh switch from repeating at once.
	failoverPause = time.Minute
	// returnMargin is how far above the threshold an account must be before
	// Tally goes back to it. A reset passes it easily, while two readings of one
	// limit can differ by a fraction of a percent.
	returnMargin = 5
)

type failover struct {
	api.FailoverSettings
	Last *api.FailoverSwitch `json:"last"`
	// Chosen is the login Tally switched to, until another one is active. A
	// login a person chose is left only when it is used up or signed out.
	Chosen string `json:"chosen"`

	problem *api.Fault
	triedAt time.Time
}

// failoverState lists every integration this machine is signed in to. The
// caller holds f.mu.
func (f *Fleet) failoverState(logins []api.Login) []api.Failover {
	list := []api.Failover{}
	for _, l := range logins {
		if slices.ContainsFunc(list, func(o api.Failover) bool { return o.Integration == l.Integration }) {
			continue
		}
		state := api.Failover{Integration: l.Integration, FailoverSettings: api.FailoverSettings{ThresholdPercent: defaultThreshold}}
		if saved := f.failover[l.Integration]; saved != nil {
			state.FailoverSettings, state.Last, state.Problem = saved.FailoverSettings, saved.Last, saved.problem
		}
		// A login removed from OpenCode leaves the list by itself.
		ids := []string{}
		for _, id := range state.LoginIDs {
			if slices.ContainsFunc(logins, func(o api.Login) bool { return o.ID == id }) {
				ids = append(ids, id)
			}
		}
		state.LoginIDs = ids
		list = append(list, state)
	}
	return list
}

func (f *Fleet) SetFailover(integration string, settings api.FailoverSettings) error {
	if settings.ThresholdPercent < 0 || settings.ThresholdPercent > 50 {
		return &api.Fault{Code: "invalid_request", Message: "thresholdPercent must be 0 to 50."}
	}
	logins := f.logins.Logins()
	ids := []string{}
	for _, id := range settings.LoginIDs {
		known := false
		for _, l := range logins {
			known = known || l.ID == id && l.Integration == integration
		}
		if !known {
			return &api.Fault{Code: "invalid_request", Message: "Every account in the list must be a login of this integration on this machine."}
		}
		if !slices.Contains(ids, id) {
			ids = append(ids, id)
		}
	}
	settings.LoginIDs = ids
	f.mu.Lock()
	defer f.mu.Unlock()
	next := &failover{FailoverSettings: settings}
	old := f.failover[integration]
	if old != nil {
		next.Last, next.Chosen = old.Last, old.Chosen
	}
	f.failover[integration] = next
	if err := f.save("failover", f.failover); err != nil {
		f.failover[integration] = old
		if old == nil {
			delete(f.failover, integration)
		}
		return err
	}
	f.changed()
	return nil
}

// currentLogins replaces the IDs of logins that a new sign-in has replaced.
func (f *Fleet) currentLogins(ids []string) []string {
	var current []string
	for _, id := range ids {
		if id = f.logins.Current(id); !slices.Contains(current, id) {
			current = append(current, id)
		}
	}
	return current
}

// followLogins keeps accounts in the failover lists when they get a new login.
func (f *Fleet) followLogins() {
	f.mu.Lock()
	defer f.mu.Unlock()
	changed := false
	for _, rule := range f.failover {
		ids, chosen := f.currentLogins(rule.LoginIDs), f.logins.Current(rule.Chosen)
		if !slices.Equal(ids, rule.LoginIDs) || chosen != rule.Chosen {
			rule.LoginIDs, rule.Chosen, changed = ids, chosen, true
		}
	}
	if changed {
		_ = f.save("failover", f.failover)
	}
}

// forgetChosen notices that a person has switched since Tally did.
func (f *Fleet) forgetChosen() {
	machine := f.logins.Snapshot().Machines[0]
	if machine.OpenCode.Error != nil {
		return // the logins may predate Tally's own switch
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	changed := false
	for _, l := range machine.Logins {
		if rule := f.failover[l.Integration]; rule != nil && l.Active && rule.Chosen != "" && rule.Chosen != l.ID {
			rule.Chosen, changed = "", true
		}
	}
	if changed {
		_ = f.save("failover", f.failover)
	}
}

func (f *Fleet) runFailover(ctx context.Context) {
	f.followLogins()
	f.forgetChosen()
	f.mu.Lock()
	enabled := map[string]failover{}
	for integration, rule := range f.failover {
		if rule.Enabled && f.cfg.Now().Sub(rule.triedAt) >= failoverPause {
			enabled[integration] = *rule
		}
	}
	f.mu.Unlock()
	if len(enabled) == 0 || !f.logins.Ready() {
		return
	}
	state := f.Snapshot()
	for integration, rule := range enabled {
		from, to, reason, problem := decide(state, integration, rule)
		doubted := false
		for asked := ""; to != "" && to != asked; {
			asked = to
			works := f.logins.Works(ctx, to)
			state = f.Snapshot()
			// Once a refusal is confirmed, the next account in the list takes over.
			if doubted = !works && !needsSignIn(state, to); doubted {
				to = ""
				break
			}
			// The answer can also show that the account is used up.
			from, to, reason, problem = decide(state, integration, rule)
		}
		if to != "" {
			err := f.Switch(ctx, to)
			// OpenCode can switch without its answer arriving.
			switched := slices.ContainsFunc(f.logins.Logins(), func(l collector.Login) bool { return l.ID == to && l.Active })
			if err != nil && !switched {
				var fault *api.Fault
				if !errors.As(err, &fault) {
					fault = &api.Fault{Code: "switch_failed", Message: "Tally could not switch accounts."}
				}
				problem, to = fault, ""
			}
		}
		f.mu.Lock()
		if current := f.failover[integration]; current != nil {
			current.problem = problem
			if to != "" {
				current.Chosen = to
				current.Last = &api.FailoverSwitch{At: f.cfg.Now().UTC(), FromLoginID: from, ToLoginID: to, Reason: reason}
				_ = f.save("failover", f.failover)
				f.cfg.Log.Info("switched account", "integration", integration, "from", from, "to", to, "reason", reason)
			}
			if to != "" || doubted || problem != nil && problem.Code != noTarget {
				current.triedAt = f.cfg.Now()
			}
		}
		f.mu.Unlock()
	}
}

const noTarget = "failover_no_target"

func needsSignIn(state api.State, loginID string) bool {
	return slices.ContainsFunc(state.Machines[0].Logins, func(l api.Login) bool { return l.ID == loginID && l.NeedsSignIn })
}

// decide returns the login to switch to, or none. A login that is used up or
// signed out is left for the first one listed that has allowance. A login that
// Tally chose itself is also left for a subscription listed ahead of it that has
// allowance again, or for any listed one when it is an API key, because a key
// bills for every token.
func decide(state api.State, integration string, rule failover) (from, to, reason string, problem *api.Fault) {
	logins := state.Machines[0].Logins
	active, current, ok := activeIn(state, logins, integration)
	if !ok {
		return "", "", "", nil
	}
	label, trouble := usedUp(current, rule.ThresholdPercent), " is nearly used up"
	if active.NeedsSignIn {
		trouble = " is signed out"
	}
	if active.NeedsSignIn || label != "" {
		to, ok := target(state, logins, active, rule.LoginIDs, rule.ThresholdPercent, "")
		switch {
		case !ok:
			return "", "", "", &api.Fault{Code: noTarget, Message: active.Label + trouble + ", and no account in the list has allowance left."}
		case active.NeedsSignIn:
			return active.ID, to.ID, active.Label + trouble + ".", nil
		}
		return active.ID, to.ID, fmt.Sprintf("%s limit of %s reached %g%% remaining or less.", label, active.Label, rule.ThresholdPercent), nil
	}
	if rule.Chosen != active.ID {
		return "", "", "", nil
	}
	preferred := rule.LoginIDs
	if i := slices.Index(preferred, active.ID); i >= 0 && current.Kind != api.KindAPIKey {
		preferred = preferred[:i]
	}
	if to, ok := target(state, logins, active, preferred, rule.ThresholdPercent+returnMargin, api.KindSubscription); ok {
		return active.ID, to.ID, to.Label + " has allowance again.", nil
	}
	return "", "", "", nil
}

// setNext fills in where each machine's failover would go now.
func setNext(state api.State) {
	for i, m := range state.Machines {
		rules := slices.Clone(m.Failover)
		for j := range rules {
			rule := &rules[j]
			rule.NextLoginID = nil
			active, current, ok := activeIn(state, m.Logins, rule.Integration)
			if !ok || !rule.Enabled || current.Kind == api.KindAPIKey {
				continue
			}
			if to, ok := target(state, m.Logins, active, rule.LoginIDs, rule.ThresholdPercent, ""); ok {
				rule.NextLoginID = &to.ID
			}
		}
		state.Machines[i].Failover = rules
	}
}

func activeIn(state api.State, logins []api.Login, integration string) (api.Login, api.Subscription, bool) {
	for _, l := range logins {
		if l.Integration == integration && l.Active {
			s, err := find(state, l.SubscriptionID)
			return l, s, err == nil
		}
	}
	return api.Login{}, api.Subscription{}, false
}

// target returns the first of the logins with these IDs that can replace the
// active one. With a kind, others are skipped.
func target(state api.State, logins []api.Login, active api.Login, ids []string, threshold float64, kind api.Kind) (api.Login, bool) {
	for _, id := range ids {
		i := slices.IndexFunc(logins, func(l api.Login) bool { return l.ID == id })
		if i < 0 {
			continue
		}
		if s, ok := takesOver(state, logins[i], active, threshold); ok && (kind == "" || s.Kind == kind) {
			return logins[i], true
		}
	}
	return api.Login{}, false
}

// takesOver reports whether a login has allowance to replace another one.
func takesOver(state api.State, l, current api.Login, threshold float64) (api.Subscription, bool) {
	// Another login to the same subscription helps only when this one is signed out.
	if l.ID == current.ID || l.NeedsSignIn || l.SubscriptionID == current.SubscriptionID && !current.NeedsSignIn {
		return api.Subscription{}, false
	}
	s, err := find(state, l.SubscriptionID)
	if err != nil || s.Kind == api.KindAPIKey {
		return s, err == nil
	}
	// An unused account's token expires, so an old reading is normal here. Its
	// windows only fill up, so one that was used up still is until its reset.
	// Any other error means the account may not work.
	failed := s.Reading.Error != nil && s.Reading.Error.Code != "credentials_expired"
	return s, s.Usage != nil && !failed && usedUp(s, threshold) == ""
}

// billsBeyondPlan reports whether the provider charges for requests past the
// plan's limits instead of refusing them.
func billsBeyondPlan(s api.Subscription) bool {
	if s.Kind != api.KindSubscription || s.Usage == nil {
		return false
	}
	if extra := s.Usage.ExtraUsage; extra != nil && extra.Enabled != nil && *extra.Enabled {
		return true
	}
	credits := s.Usage.Credits
	if credits == nil || credits.Balance == nil {
		return credits != nil && credits.Unlimited
	}
	balance, err := strconv.ParseFloat(*credits.Balance, 64)
	return credits.Unlimited || err == nil && balance > 0
}

// usedUp names a window at or below the threshold. A single model's window
// counts only where passing it costs money.
func usedUp(s api.Subscription, threshold float64) string {
	if s.Usage == nil {
		return ""
	}
	paid := billsBeyondPlan(s)
	for _, w := range s.Usage.Windows {
		if (paid || w.Scope == api.ScopeAccount) && !w.ResetPassed && w.RemainingPercent != nil && *w.RemainingPercent <= threshold {
			return w.Label
		}
	}
	return ""
}
