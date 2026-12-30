package collector

import (
	"context"
	"slices"
	"time"

	"github.com/MaxAnderson95/tally/api"
	"github.com/MaxAnderson95/tally/internal/opencode"
)

const (
	// verifyInterval is how long a login goes without its own request while
	// another machine reads the same subscription.
	verifyInterval = 10 * time.Minute
	// confirmInterval is how long a provider must keep refusing a token before
	// the login counts as signed out, so that one odd answer does not.
	confirmInterval = time.Minute
	// refusedInterval is how often a signed-out login's token is tried again.
	refusedInterval = 15 * time.Minute
	// renewalMargin is how long before a token's expiry OpenCode renews it.
	renewalMargin = 5 * time.Minute
)

func renewalDue(cred opencode.Credential, now time.Time) bool {
	return !cred.ExpiresAt.IsZero() && cred.ExpiresAt.Sub(now) <= renewalMargin
}

// evidence is what this machine has seen of one login's stored token. Another
// machine's login to the same subscription says nothing about it.
type evidence struct {
	Token string `json:"token"` // digest of the token; any other token starts over
	// AcceptedAt is when a provider last answered a request with the token.
	AcceptedAt time.Time `json:"acceptedAt"`
	// FirstRefusedAt and LastRefusedAt span the refusals since then.
	FirstRefusedAt time.Time `json:"firstRefusedAt"`
	LastRefusedAt  time.Time `json:"lastRefusedAt"`
	// RenewalRefused means the provider refused to give OpenCode a new token.
	RenewalRefused bool `json:"renewalRefused"`
}

func (e evidence) refused() bool { return !e.LastRefusedAt.IsZero() }

func (e evidence) signedOut() bool {
	return e.RenewalRefused || e.LastRefusedAt.Sub(e.FirstRefusedAt) >= confirmInterval
}

func (e evidence) mayAsk(now time.Time) bool {
	wait := confirmInterval
	if e.signedOut() {
		wait = refusedInterval
	}
	return !e.refused() || now.Sub(e.LastRefusedAt) >= wait
}

func (e evidence) unverified(now time.Time) bool { return now.Sub(e.AcceptedAt) >= verifyInterval }

// evidence returns what is known about a login's current token. The caller
// holds c.mu.
func (c *Collector) evidence(cred opencode.Credential) evidence {
	if e := c.saved.Logins[cred.ID]; e.Token == digest(cred.Secret) {
		return e
	}
	return evidence{Token: digest(cred.Secret)}
}

func (c *Collector) accepted(cred opencode.Credential) {
	e := c.evidence(cred)
	e.AcceptedAt, e.FirstRefusedAt, e.LastRefusedAt = c.cfg.Now(), time.Time{}, time.Time{}
	c.saved.Logins[cred.ID] = e
}

func (c *Collector) refused(cred opencode.Credential) {
	e := c.evidence(cred)
	e.LastRefusedAt = c.cfg.Now()
	if e.FirstRefusedAt.IsZero() {
		e.FirstRefusedAt = e.LastRefusedAt
	}
	c.saved.Logins[cred.ID] = e
}

// RenewalRefused records that a provider refused to renew a login's token. It
// reports whether the login exists. A token that is not due for renewal has
// been replaced since, so the refusal was about an older one.
func (c *Collector) RenewalRefused(ctx context.Context, loginID string) bool {
	c.readLogins(ctx)
	c.mu.Lock()
	i := slices.IndexFunc(c.credentials, func(cred opencode.Credential) bool { return cred.ID == loginID })
	if i >= 0 {
		cred := c.credentials[i]
		if renewalDue(cred, c.cfg.Now()) {
			e := c.evidence(cred)
			e.RenewalRefused = true
			c.saved.Logins[loginID] = e
		}
	}
	c.mu.Unlock()
	c.publish(false)
	return i >= 0
}

// Works asks the provider whether it still accepts a login's token, unless it
// answered within the last minute. Anything short of a refusal counts as
// working: a login that cannot be asked now is judged by what is known.
func (c *Collector) Works(ctx context.Context, loginID string) bool {
	c.collecting.Lock()
	defer c.collecting.Unlock()
	now := c.cfg.Now()
	c.mu.Lock()
	i := slices.IndexFunc(c.credentials, func(cred opencode.Credential) bool { return cred.ID == loginID })
	if i < 0 {
		c.mu.Unlock()
		return false
	}
	cred := c.credentials[i]
	id, _ := c.subscription(cred)
	r, known := c.saved.Readings[id], c.evidence(cred)
	c.mu.Unlock()
	// A token refused just before its expiry says nothing about the login, but it can't take over either.
	refused := cred.Secret == "" || now.Before(r.CooldownAt) && r.Error != nil && r.Error.Code == expired.Code
	if cred.Kind == api.KindSubscription && cred.Usable(now) && !now.Before(r.CooldownAt) &&
		now.Sub(known.AcceptedAt) >= confirmInterval && known.mayAsk(now) {
		refused = c.read(ctx, id, r, cred, []opencode.Credential{cred})
		c.publish(true)
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	known = c.evidence(cred)
	return !refused && !known.refused() && !known.signedOut()
}
