package fleet

import (
	"context"
	"errors"
	"regexp"
	"slices"

	"github.com/MaxAnderson95/tally/api"
	"github.com/MaxAnderson95/tally/internal/provider"
)

// reset is one operation in the journal, which keeps every operation so that a
// repeated request can never spend a second credit.
type reset struct {
	api.ResetOperation
	RequestedCredit *string `json:"requestedCredit"`
	// MaySend is saved before the request that spends the credit.
	MaySend bool `json:"maySend"`
}

var uuid = regexp.MustCompile(`^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$`)

var (
	errUnknownOutcome = &api.Fault{Code: "reset_unknown", Message: "OpenAI may have used the credit, but did not confirm it. Check the limits, then acknowledge this before using another reset."}
	errResetConflict  = &api.Fault{Code: "reset_conflict", Message: "This operationId was used for a different reset."}
	errInterrupted    = &api.Fault{Code: "reset_interrupted", Message: "Tally stopped before it asked for the reset. No credit was used."}
)

// recoverResets settles operations that a restart interrupted. It never sends.
func (f *Fleet) recoverResets() {
	for _, r := range f.resets {
		if r.State != api.ResetPending {
			continue
		}
		r.State, r.Error = api.ResetFailed, errInterrupted
		if r.MaySend {
			r.State, r.Error = api.ResetUnknown, errUnknownOutcome
		}
	}
}

func (f *Fleet) ResetCredits(ctx context.Context, subscriptionID string) (api.ResetCredits, error) {
	login, err := f.login(subscriptionID)
	if err != nil {
		return api.ResetCredits{}, err
	}
	credits, err := f.provider.ResetCredits(ctx, login.Credential)
	return api.ResetCredits{Credits: credits}, providerFault(err)
}

func (f *Fleet) UseReset(ctx context.Context, req api.ResetRequest) (api.ResetOperation, error) {
	if !uuid.MatchString(req.OperationID) {
		return api.ResetOperation{}, &api.Fault{Code: "invalid_request", Message: "operationId must be a UUID."}
	}
	// The journal answers first, because after a restart the subscription is
	// unknown until the first reading.
	f.mu.Lock()
	for _, r := range f.resets {
		if r.ID != req.OperationID {
			continue
		}
		defer f.mu.Unlock()
		sameCredit := r.RequestedCredit == nil && req.CreditID == nil ||
			r.RequestedCredit != nil && req.CreditID != nil && *r.RequestedCredit == *req.CreditID
		if !sameCredit || f.shared.canonical(r.SubscriptionID) != f.shared.canonical(req.SubscriptionID) {
			return api.ResetOperation{}, errResetConflict
		}
		return r.ResetOperation, nil
	}
	// A linked machine's journal is not here, but its latest reset is.
	for _, other := range f.seen {
		for _, s := range other.Subscriptions {
			if s.LastReset == nil || s.LastReset.ID != req.OperationID {
				continue
			}
			defer f.mu.Unlock()
			if f.shared.canonical(s.ID) != f.shared.canonical(req.SubscriptionID) {
				return api.ResetOperation{}, errResetConflict
			}
			return *s.LastReset, nil
		}
	}
	f.mu.Unlock()
	merged, err := find(f.Snapshot(), req.SubscriptionID)
	if err != nil {
		return api.ResetOperation{}, err
	}
	login, err := f.login(req.SubscriptionID)
	if err != nil {
		return api.ResetOperation{}, err
	}

	f.mu.Lock()
	blocked := merged.LastReset.Blocking()
	for _, r := range f.resets {
		// A repeat that arrived at the same moment has passed the check above.
		blocked = blocked || r.ID == req.OperationID || f.shared.canonical(r.SubscriptionID) == merged.ID && r.Blocking()
	}
	if blocked {
		f.mu.Unlock()
		return api.ResetOperation{}, &api.Fault{Code: "reset_blocked", Message: "An earlier reset of this subscription is still open. Wait for it, or acknowledge its unknown outcome."}
	}
	now := f.cfg.Now().UTC()
	r := &reset{RequestedCredit: req.CreditID, ResetOperation: api.ResetOperation{ID: req.OperationID, MachineID: f.cfg.Machine.ID,
		SubscriptionID: login.SubscriptionID, State: api.ResetPending, CreatedAt: now, UpdatedAt: now}}
	f.resets = append(f.resets, r)
	err = f.save("resets", f.resets)
	if err != nil {
		f.resets = f.resets[:len(f.resets)-1]
	}
	f.mu.Unlock()
	if err != nil {
		return api.ResetOperation{}, err
	}
	f.changed()

	// Another machine may have spent a credit since, so the list is read again.
	credits, err := f.provider.ResetCredits(ctx, login.Credential)
	if err != nil {
		fault := &api.Fault{Code: "provider_unavailable", Message: "OpenAI did not list the banked resets. No credit was used."}
		var failure *provider.Error
		if errors.As(err, &failure) {
			fault = &failure.Fault
		}
		return f.finishReset(r, api.ResetFailed, fault), nil
	}
	i := slices.IndexFunc(credits, func(c api.ResetCredit) bool { return c.Available && (req.CreditID == nil || c.ID == *req.CreditID) })
	if i < 0 {
		return f.finishReset(r, api.ResetNoCredit, nil), nil
	}
	f.mu.Lock()
	r.CreditID, r.MaySend = &credits[i].ID, true
	err = f.save("resets", f.resets)
	if err != nil {
		r.MaySend = false
	}
	f.mu.Unlock()
	if err != nil {
		return f.finishReset(r, api.ResetFailed, errInterrupted), nil
	}
	state := f.provider.UseReset(ctx, login.Credential, credits[i].ID, r.ID)
	var fault *api.Fault
	if state == api.ResetUnknown {
		fault = errUnknownOutcome
	}
	result := f.finishReset(r, state, fault)
	f.work.start(func() { f.logins.Refresh(f.ctx) })
	return result, nil
}

// finishReset records an outcome. When it cannot be saved, a restart still
// finds MaySend and reports the outcome as unknown.
func (f *Fleet) finishReset(r *reset, state api.ResetState, fault *api.Fault) api.ResetOperation {
	f.mu.Lock()
	defer f.mu.Unlock()
	r.State, r.Error, r.UpdatedAt = state, fault, f.cfg.Now().UTC()
	_ = f.save("resets", f.resets)
	f.changed()
	return r.ResetOperation
}

func (f *Fleet) AcknowledgeReset(operationID string) (api.ResetOperation, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	for _, r := range f.resets {
		if r.ID != operationID {
			continue
		}
		if r.State != api.ResetUnknown {
			return api.ResetOperation{}, &api.Fault{Code: "reset_conflict", Message: "Only a reset with an unknown outcome can be acknowledged."}
		}
		if r.Acknowledged {
			return r.ResetOperation, nil
		}
		updated := r.UpdatedAt
		r.Acknowledged, r.UpdatedAt = true, f.cfg.Now().UTC()
		if err := f.save("resets", f.resets); err != nil {
			r.Acknowledged, r.UpdatedAt = false, updated
			return api.ResetOperation{}, err
		}
		f.changed()
		return r.ResetOperation, nil
	}
	return api.ResetOperation{}, &api.Fault{Code: "not_found", Message: "There is no such reset."}
}
