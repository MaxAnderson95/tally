// Package provider reads account identity and usage from the AI providers.
package provider

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math/big"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/MaxAnderson95/tally/api"
	"github.com/MaxAnderson95/tally/internal/opencode"
)

// Client reads providers that use OpenCode credentials.
type Client struct{ HTTP *http.Client }

// Identity names the provider account behind a credential. Key is the same on
// every machine signed in to that account.
type Identity struct {
	Key  string  `json:"key"`
	Plan *string `json:"plan"`
}

// Result is one successful usage read. Plan is nil when the provider reports it
// elsewhere or not at all.
type Result struct {
	Usage api.Usage
	Plan  *string
}

// Error is a failed provider request. RetryAt is the provider's own deadline.
type Error struct {
	Fault    api.Fault
	RetryAt  time.Time
	Rejected bool
}

func (e *Error) Error() string { return e.Fault.Message }

// Of returns the provider whose usage a credential reads. An OpenCode Console
// sign-in reads OpenCode Go usage; an OpenCode API key is billed per token.
func Of(c opencode.Credential) string {
	if c.Integration == "opencode" && c.Kind == api.KindSubscription {
		return "opencode-go"
	}
	return c.Integration
}

// NeedsLookup reports whether Identify must ask the provider.
func NeedsLookup(c opencode.Credential) bool {
	return c.Integration == "anthropic" && c.Kind == api.KindSubscription
}

// Identify determines which provider account a credential belongs to. It
// returns an empty Key when the credential carries no stable identifier.
func (p *Client) Identify(ctx context.Context, c opencode.Credential) (Identity, error) {
	if NeedsLookup(c) {
		return p.anthropicProfile(ctx, c)
	}
	if c.Kind == api.KindAPIKey || c.Integration == "opencode-go" {
		return Identity{Key: key(c, c.Secret)}, nil
	}
	switch c.Integration {
	case "openai":
		var claims struct {
			Auth struct {
				User string `json:"chatgpt_user_id"`
			} `json:"https://api.openai.com/auth"`
		}
		decodeClaims(c.Secret, &claims)
		return Identity{Key: key(c, text(c.Metadata["accountID"]), claims.Auth.User)}, nil
	case "xai":
		var claims struct {
			Subject string `json:"sub"`
			Team    string `json:"team_id"`
		}
		decodeClaims(c.Secret, &claims)
		if claims.Team == "" {
			claims.Team = "personal"
		}
		return Identity{Key: key(c, claims.Subject, claims.Team)}, nil
	case "opencode":
		return Identity{Key: key(c, text(c.Metadata["server"]), text(c.Metadata["accountID"]), text(c.Metadata["orgID"]))}, nil
	}
	return Identity{}, nil
}

// Read fetches current usage for a subscription credential.
func (p *Client) Read(ctx context.Context, c opencode.Credential) (Result, error) {
	switch Of(c) {
	case "anthropic":
		return p.anthropicUsage(ctx, c)
	case "openai":
		return p.openAIUsage(ctx, c)
	case "opencode-go":
		return p.goUsage(ctx, c)
	case "xai":
		return p.grokUsage(ctx, c)
	}
	return Result{}, &Error{Fault: api.Fault{Code: "provider_unsupported", Message: "Tally cannot read usage for " + c.Integration + "."}}
}

// key hashes the parts that identify an account. A missing part would make
// different accounts look the same, so it yields no key.
func key(c opencode.Credential, parts ...string) string {
	return accountKey(Of(c), c.Kind, parts...)
}

func accountKey(provider string, kind api.Kind, parts ...string) string {
	hash := sha256.New()
	for _, part := range append([]string{provider, string(kind)}, parts...) {
		if part == "" {
			return ""
		}
		fmt.Fprintf(hash, "%d:%s", len(part), part)
	}
	return hex.EncodeToString(hash.Sum(nil)[:12])
}

func text(value any) string {
	s, _ := value.(string)
	return s
}

// decodeClaims reads a token's own claims without verifying its signature,
// because they only group accounts and grant nothing.
func decodeClaims(token string, into any) {
	parts := strings.Split(token, ".")
	if len(parts) != 3 {
		return
	}
	if data, err := base64.RawURLEncoding.DecodeString(strings.TrimRight(parts[1], "=")); err == nil {
		_ = json.Unmarshal(data, into)
	}
}

func (p *Client) get(ctx context.Context, provider, url string, c opencode.Credential, headers map[string]string, into any) error {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+c.Secret)
	req.Header.Set("Accept", "application/json")
	for name, value := range headers {
		req.Header.Set(name, value)
	}
	resp, err := p.HTTP.Do(req)
	if err != nil {
		reason := "could not be reached."
		if errors.Is(err, context.DeadlineExceeded) || strings.Contains(err.Error(), "Client.Timeout") {
			reason = "did not answer in time."
		}
		return &Error{Fault: api.Fault{Code: "provider_unavailable", Message: provider + " " + reason}}
	}
	defer resp.Body.Close()
	if resp.StatusCode == http.StatusUnauthorized {
		message := provider + " rejected this account's token. Sign in again in OpenCode."
		if c.Integration == "opencode-go" {
			message = provider + " rejected this API key. It may have expired; replace it in OpenCode."
		}
		return &Error{Rejected: true, Fault: api.Fault{Code: "credentials_rejected", Message: message}}
	}
	if resp.StatusCode != http.StatusOK {
		return &Error{
			Fault:   api.Fault{Code: "provider_unavailable", Message: fmt.Sprintf("%s returned HTTP %d.", provider, resp.StatusCode)},
			RetryAt: retryAfter(resp.Header.Get("Retry-After")),
		}
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, 4<<20))
	if err != nil {
		return &Error{Fault: api.Fault{Code: "provider_unavailable", Message: provider + "'s answer was cut off."}}
	}
	decoder := json.NewDecoder(bytes.NewReader(body))
	if err := decoder.Decode(into); err != nil {
		return invalid(provider)
	}
	return nil
}

func invalid(provider string) error {
	return &Error{Fault: api.Fault{Code: "provider_response_invalid", Message: provider + " returned usage data Tally does not understand."}}
}

func retryAfter(header string) time.Time {
	if seconds, err := strconv.Atoi(header); err == nil && seconds >= 0 {
		return time.Now().Add(time.Duration(seconds) * time.Second)
	}
	at, _ := http.ParseTime(header)
	return at
}

const (
	fiveHours = 5 * 60 * 60.0
	week      = 7 * 24 * 60 * 60.0
)

func durationLabel(seconds *float64, fallback string) string {
	if seconds == nil {
		return fallback
	}
	switch s := *seconds; {
	case s == fiveHours:
		return "5-hour"
	case s == week:
		return "Weekly"
	case s >= 86400:
		return strconv.FormatFloat(s/86400, 'f', -1, 64) + "-day"
	default:
		return strconv.FormatFloat(s/3600, 'f', -1, 64) + "-hour"
	}
}

// decimal shifts an integer amount of minor units, avoiding binary rounding.
func decimal(amount json.Number, exponent int) (string, bool) {
	value, ok := new(big.Rat).SetString(amount.String())
	if !ok || exponent < 0 || exponent > 12 {
		return "", false
	}
	scale := new(big.Int).Exp(big.NewInt(10), big.NewInt(int64(exponent)), nil)
	s := value.Quo(value, new(big.Rat).SetInt(scale)).FloatString(12)
	return strings.TrimRight(strings.TrimRight(s, "0"), "."), true
}

func ptr[T any](value T) *T { return &value }
