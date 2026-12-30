package fleet

import (
	"context"
	"slices"

	"github.com/MaxAnderson95/tally/api"
	"github.com/MaxAnderson95/tally/internal/opencode"
)

func (f *Fleet) ThreadPins(ctx context.Context) (api.ThreadPins, error) {
	pins, err := opencode.ReadThreadPins(ctx, f.cfg.Database, f.cfg.T3)
	return api.ThreadPins{Pins: pins}, err
}

// PinThread makes a thread on this machine use one login, whichever is active.
func (f *Fleet) PinThread(ctx context.Context, threadID, integration string, pin api.ThreadPinRequest) error {
	f.logins.Reload(ctx)
	state := f.Snapshot()
	logins := state.Machines[0].Logins
	active, _, _ := activeIn(state, logins, integration)
	backups := []string{}
	for _, id := range append([]string{pin.LoginID}, pin.BackupLoginIDs...) {
		i := slices.IndexFunc(logins, func(l api.Login) bool { return l.ID == id && l.Integration == integration })
		if i < 0 {
			return &api.Fault{Code: "not_found", Message: "This machine has no such login for " + integration + "."}
		}
		if !pinnable(state, logins[i], active) {
			return &api.Fault{Code: "invalid_request", Message: logins[i].Label + " signs in differently from the active account, " + active.Label + ", so a thread cannot be pinned to it."}
		}
		if id != pin.LoginID && !slices.Contains(backups, id) {
			backups = append(backups, id)
		}
	}
	return f.setThreadPin(ctx, threadID, api.ThreadPin{Integration: integration, LoginID: pin.LoginID, BackupLoginIDs: backups})
}

// UnpinThread returns a thread to the active login.
func (f *Fleet) UnpinThread(ctx context.Context, threadID, integration string) error {
	return f.setThreadPin(ctx, threadID, api.ThreadPin{Integration: integration})
}

func (f *Fleet) setThreadPin(ctx context.Context, threadID string, pin api.ThreadPin) (err error) {
	if pin.SessionID, err = opencode.FindThread(ctx, f.cfg.Database, f.cfg.T3, threadID); err != nil {
		return err
	}
	f.pinning.Lock()
	defer f.pinning.Unlock()
	return opencode.SetThreadPin(ctx, f.cfg.Service, pin, nil)
}

// pinnable reports whether a thread can use a login while OpenCode builds its
// requests for the active one. The plugin refuses the same ones, in canReplace.
func pinnable(state api.State, l, active api.Login) bool {
	if active.ID == "" || l.Integration == "anthropic" {
		return true
	}
	a, errA := find(state, l.SubscriptionID)
	b, errB := find(state, active.SubscriptionID)
	return errA == nil && errB == nil && a.Kind == b.Kind
}

// movePinnedThreads keeps every thread, idle ones included, on the first account
// in its pin's order that is signed in and has allowance. A thread leaves a
// used-up or signed-out account for a backup, and returns to a better one that
// works again. When none can take over, it stays on a used-up account, where the
// provider refuses it, but leaves one that is signed out or would bill beyond its
// plan to follow the active account until its pin works again. The plugin's guard
// is what stops a thread that has nowhere to go. An account that got a new login
// keeps its place in every pin.
func (f *Fleet) movePinnedThreads(ctx context.Context) {
	if !f.logins.Ready() {
		return
	}
	// The T3 Code threads that run the sessions do not matter here.
	pins, err := opencode.ReadThreadPins(ctx, f.cfg.Database, "")
	if err != nil {
		return // reading the logins reports the same problem
	}
	state := f.Snapshot()
	thresholds := map[string]float64{}
	for _, rule := range state.Machines[0].Failover {
		thresholds[rule.Integration] = rule.ThresholdPercent
	}
	for _, pin := range pins {
		if pin.Archived || f.cfg.Now().Sub(f.unmoved[pin.SessionID]) < failoverPause {
			continue
		}
		followed := pin
		followed.LoginID = f.logins.Current(pin.LoginID)
		isPinned := func(id string) bool { return id == followed.LoginID }
		followed.PreferredLoginIDs = slices.DeleteFunc(f.currentLogins(pin.PreferredLoginIDs), isPinned)
		followed.BackupLoginIDs = slices.DeleteFunc(f.currentLogins(pin.BackupLoginIDs), isPinned)
		next, from, to := nextPin(state, followed, thresholds[pin.Integration])
		isReplaced := followed.LoginID != pin.LoginID
		doubted := false
		for asked := ""; to != "" || isReplaced; {
			uses := next.LoginID
			if uses == "" {
				active, _, _ := activeIn(state, state.Machines[0].Logins, pin.Integration)
				uses = active.ID
			}
			if uses == asked {
				break
			}
			asked = uses
			works := f.logins.Works(ctx, uses)
			state = f.Snapshot()
			if doubted = !works && !needsSignIn(state, uses); doubted {
				break
			}
			next, from, to = nextPin(state, followed, thresholds[pin.Integration])
		}
		if doubted || to == "" && isReplaced && needsSignIn(state, followed.LoginID) {
			f.unmoved[pin.SessionID] = f.cfg.Now() // by the next try, the refusal is confirmed or gone
			continue
		}
		if to == "" {
			if !isReplaced && slices.Equal(followed.PreferredLoginIDs, pin.PreferredLoginIDs) && slices.Equal(followed.BackupLoginIDs, pin.BackupLoginIDs) {
				continue
			}
			from, to = "a login that a new sign-in replaced", "its new login"
		}
		f.pinning.Lock()
		err := opencode.SetThreadPin(ctx, f.cfg.Service, next, &pin)
		f.pinning.Unlock()
		if err != nil {
			f.unmoved[pin.SessionID] = f.cfg.Now()
			f.cfg.Log.Warn("cannot move a pinned thread", "session", pin.SessionID, "from", from, "error", err)
			continue
		}
		delete(f.unmoved, pin.SessionID)
		f.cfg.Log.Info("moved a pinned thread", "session", pin.SessionID, "integration", pin.Integration, "from", from, "to", to)
	}
}

const activeAccount = "the active account"

// nextPin returns the pin a thread should have now and the names of the
// accounts it moves between, or no names when it should stay.
func nextPin(state api.State, pin api.ThreadPin, threshold float64) (next api.ThreadPin, from, to string) {
	logins := state.Machines[0].Logins
	active, _, _ := activeIn(state, logins, pin.Integration)
	usable := slices.DeleteFunc(slices.Clone(logins), func(l api.Login) bool { return !pinnable(state, l, active) })
	// The zero login stands for a thread that follows the active account.
	current, s, order := api.Login{Label: activeAccount}, api.Subscription{}, pin.PreferredLoginIDs
	if pin.LoginID != "" {
		i := slices.IndexFunc(logins, func(l api.Login) bool { return l.ID == pin.LoginID })
		if i < 0 {
			return pin, "", ""
		}
		var err error
		if s, err = find(state, logins[i].SubscriptionID); err != nil {
			return pin, "", ""
		}
		current, order = logins[i], slices.Concat(pin.PreferredLoginIDs, []string{pin.LoginID}, pin.BackupLoginIDs)
	}
	better := pin.PreferredLoginIDs
	if len(better) > 0 && s.Kind == api.KindAPIKey {
		better = order // a key bills for every token, so any subscription is better
	}
	l, found := target(state, usable, current, better, threshold+returnMargin, api.KindSubscription)
	if !found && (current.NeedsSignIn || usedUp(s, threshold) != "") {
		l, found = target(state, usable, current, pin.BackupLoginIDs, threshold, api.KindSubscription)
		if !found {
			l, found = target(state, usable, current, order, threshold, api.KindAPIKey)
		}
		if !found && (current.NeedsSignIn || billsBeyondPlan(s)) {
			if _, ok := target(state, usable, current, []string{active.ID}, threshold, ""); ok {
				pin.LoginID, pin.PreferredLoginIDs, pin.BackupLoginIDs = "", order, nil
				return pin, current.Label, activeAccount
			}
		}
	}
	if !found {
		return pin, "", ""
	}
	at := slices.Index(order, l.ID)
	pin.PreferredLoginIDs, pin.LoginID, pin.BackupLoginIDs = order[:at], l.ID, order[at+1:]
	if s, err := find(state, l.SubscriptionID); at == 0 && err == nil && s.Kind == api.KindAPIKey {
		// First in the order, the key would look like a person's choice and never be left.
		pin.PreferredLoginIDs, pin.BackupLoginIDs = pin.BackupLoginIDs, nil
	}
	return pin, current.Label, l.Label
}
