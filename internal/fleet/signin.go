package fleet

import (
	"fmt"
	"time"

	"github.com/MaxAnderson95/tally/api"
)

const (
	// Anthropic ends a Claude sign-in up to endSpread before the date it gives.
	// Claude Code shows the same range.
	endSpread = 3 * 24 * time.Hour
	// signInWarning is how long before the first possible end to warn.
	signInWarning = 3 * 24 * time.Hour
)

var providerNames = map[string]string{"anthropic": "Claude", "openai": "ChatGPT", "opencode": "OpenCode", "opencode-go": "OpenCode Go", "xai": "Grok"}

// signInNotice says what a person must do about a login's sign-in, and on which
// machine, or returns nil. Every client shows these words.
func signInNotice(l api.Login, endsAt time.Time, machine string, now time.Time) *string {
	account := fmt.Sprintf("%s account “%s”", providerNames[l.Integration], l.Label)
	first := endsAt.Add(-endSpread)
	var notice string
	switch {
	case l.NeedsSignIn && l.Integration == "anthropic":
		notice = fmt.Sprintf("%s is signed out on %s. Run /claude-login in OpenCode there.", account, machine)
	case l.NeedsSignIn && l.Integration == "opencode-go":
		notice = fmt.Sprintf("OpenCode Go refuses the API key “%s” on %s. Replace it in OpenCode there.", l.Label, machine)
	case l.NeedsSignIn:
		notice = fmt.Sprintf("%s is signed out on %s. Sign in to it again in OpenCode there.", account, machine)
	case endsAt.IsZero() || now.Before(first.Add(-signInWarning)):
		return nil
	default:
		day := func(t time.Time) string { return t.In(now.Location()).Format("Jan 2") }
		when := "any day now"
		if now.Before(first) {
			when = "between " + day(first) + " and " + day(endsAt)
		} else if now.Before(endsAt) {
			when = "by " + day(endsAt)
		}
		notice = fmt.Sprintf("%s will be signed out on %s %s. Run /claude-login in OpenCode there to renew it.", account, machine, when)
	}
	return &notice
}
