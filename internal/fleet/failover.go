package fleet

import (
	"context"
	"errors"
	"fmt"
	"slices"
	"time"

	"github.com/MaxAnderson95/tally/api"
	"github.com/MaxAnderson95/tally/internal/collector"
)

const (
	defaultThreshold = 2
	// failoverPause keeps a failed or fresh switch from repeating at once.
	failoverPause = time.Minute
)

type failover struct {
	api.FailoverSettings
	Last *api.FailoverSwitch `json:"last"`
	// Chosen is the login Tally switched to, until another one is active. A
	// login a person chose is never left for a subscription.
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
			if to != "" || problem != nil && problem.Code != noTarget {
				current.triedAt = f.cfg.Now()
			}
		}
		f.mu.Unlock()
	}
}

const noTarget = "failover_no_target"

// decide returns the login to switch to, or none. It leaves an API key that it
// chose itself as soon as a subscription has allowance again, because a key
// bills for every token.
func decide(state api.State, integration string, rule failover) (from, to, reason string, problem *api.Fault) {
	logins := state.Machines[0].Logins
	active, current, ok := activeIn(state, logins, integration)
	if !ok {
		return "", "", "", nil
	}
	onKey := current.Kind == api.KindAPIKey
	if onKey {
		if rule.Chosen != active.ID {
			return "", "", "", nil
		}
		reason = "A subscription has allowance again."
	} else if label := usedUp(current, rule.ThresholdPercent); label != "" {
		reason = fmt.Sprintf("%s limit of %s reached %g%% remaining or less.", label, active.Label, rule.ThresholdPercent)
	} else {
		return "", "", "", nil
	}
	if to := target(state, logins, active, onKey, rule.FailoverSettings); to != "" {
		return active.ID, to, reason, nil
	}
	if onKey {
		return "", "", "", nil
	}
	return "", "", "", &api.Fault{Code: noTarget, Message: active.Label + " is nearly used up, and no account in the list has allowance left."}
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
			if to := target(state, m.Logins, active, false, rule.FailoverSettings); to != "" {
				rule.NextLoginID = &to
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

// target returns the first listed login that failover may use, or none. From
// an API key it goes only to a subscription.
func target(state api.State, logins []api.Login, active api.Login, onKey bool, rule api.FailoverSettings) string {
	for _, id := range rule.LoginIDs {
		i := slices.IndexFunc(logins, func(l api.Login) bool { return l.ID == id })
		if i < 0 {
			continue
		}
		l := logins[i]
		if l.ID == active.ID || l.NeedsSignIn || l.SubscriptionID == active.SubscriptionID {
			continue
		}
		s, err := find(state, l.SubscriptionID)
		if err != nil || onKey && s.Kind == api.KindAPIKey {
			continue
		}
		if s.Kind == api.KindSubscription {
			// An unused account's token expires, so an old reading is normal here.
			// Its windows only fill up, so one that was used up still is until its
			// reset. Any other error means the account may not work.
			failed := s.Reading.Error != nil && s.Reading.Error.Code != "credentials_expired"
			if s.Usage == nil || failed || usedUp(s, rule.ThresholdPercent) != "" {
				continue
			}
		}
		return l.ID
	}
	return ""
}

// usedUp names an account-wide window at or below the threshold.
func usedUp(s api.Subscription, threshold float64) string {
	if s.Usage == nil {
		return ""
	}
	for _, w := range s.Usage.Windows {
		if w.Scope == api.ScopeAccount && !w.ResetPassed && w.RemainingPercent != nil && *w.RemainingPercent <= threshold {
			return w.Label
		}
	}
	return ""
}
