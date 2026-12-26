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
	return opencode.SetThreadPin(ctx, f.cfg.Service, pin, "")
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

// movePinnedThreads takes threads off a used-up account, idle ones included.
// They go to their first backup with allowance. Without one, a thread stays
// where the provider refuses it, but leaves an account that would bill beyond
// its plan for the active one. The plugin's guard is what stops a thread that
// has nowhere to go.
func (f *Fleet) movePinnedThreads(ctx context.Context) {
	if !f.logins.Ready() {
		return
	}
	state := f.Snapshot()
	logins := state.Machines[0].Logins
	thresholds := map[string]float64{}
	for _, rule := range state.Machines[0].Failover {
		thresholds[rule.Integration] = rule.ThresholdPercent
	}
	drained := map[string]api.Login{}
	for _, l := range logins {
		if s, err := find(state, l.SubscriptionID); err == nil && usedUp(s, thresholds[l.Integration]) != "" {
			drained[l.ID] = l
		}
	}
	if len(drained) == 0 {
		return // the usual case needs no look at the threads
	}
	pins, err := opencode.ReadThreadPins(ctx, f.cfg.Database, f.cfg.T3)
	if err != nil {
		return // reading the logins reports the same problem
	}
	for _, pin := range pins {
		from, ok := drained[pin.LoginID]
		if !ok || pin.Archived || f.cfg.Now().Sub(f.unmoved[pin.SessionID]) < failoverPause {
			continue
		}
		active, _, _ := activeIn(state, logins, from.Integration)
		fits := func(l api.Login) bool {
			_, ok := takesOver(state, l, from, thresholds[from.Integration])
			return ok && pinnable(state, l, active)
		}
		to, label := "", ""
		for _, id := range pin.BackupLoginIDs {
			if i := slices.IndexFunc(logins, func(l api.Login) bool { return l.ID == id }); i >= 0 && fits(logins[i]) {
				to, label = id, logins[i].Label
				break
			}
		}
		if to == "" {
			if s, err := find(state, from.SubscriptionID); err != nil || !billsBeyondPlan(s) || active.ID == "" || !fits(active) {
				continue
			}
			label = "the active account"
		}
		// The account it leaves becomes the last backup, so the thread can return
		// once that one has allowance again.
		pin.BackupLoginIDs = append(slices.DeleteFunc(pin.BackupLoginIDs, func(id string) bool { return id == to || id == from.ID }), from.ID)
		pin.LoginID = to
		f.pinning.Lock()
		err := opencode.SetThreadPin(ctx, f.cfg.Service, pin, from.ID)
		f.pinning.Unlock()
		if err != nil {
			f.unmoved[pin.SessionID] = f.cfg.Now()
			f.cfg.Log.Warn("cannot move a pinned thread", "session", pin.SessionID, "from", from.Label, "error", err)
			continue
		}
		delete(f.unmoved, pin.SessionID)
		f.cfg.Log.Info("moved a pinned thread", "session", pin.SessionID, "integration", pin.Integration, "from", from.Label, "to", label)
	}
}
