package provider

import (
	"cmp"
	"context"
	"encoding/json"
	"net/http"
	"slices"
	"time"

	"github.com/MaxAnderson95/tally/api"
	"github.com/MaxAnderson95/tally/internal/opencode"
)

const resetCreditsURL = "https://chatgpt.com/backend-api/wham/rate-limit-reset-credits"

// ResetCredits lists a subscription's banked resets, the one to use first
// leading: soonest expiry, then those that never expire.
func (p *Client) ResetCredits(ctx context.Context, c opencode.Credential) ([]api.ResetCredit, error) {
	if Of(c) != "openai" {
		return []api.ResetCredit{}, nil
	}
	var payload struct {
		Credits []struct {
			ID      string     `json:"id"`
			Status  string     `json:"status"`
			Title   string     `json:"title"`
			Expires *time.Time `json:"expires_at"`
		} `json:"credits"`
	}
	headers := map[string]string{"ChatGPT-Account-Id": text(c.Metadata["accountID"])}
	if err := p.get(ctx, "OpenAI", resetCreditsURL, c, headers, &payload); err != nil {
		return nil, err
	}
	if payload.Credits == nil {
		return nil, invalid("OpenAI")
	}
	credits := make([]api.ResetCredit, 0, len(payload.Credits))
	for _, credit := range payload.Credits {
		if credit.ID == "" {
			return nil, invalid("OpenAI")
		}
		available := credit.Status == "available" && (credit.Expires == nil || credit.Expires.After(time.Now()))
		credits = append(credits, api.ResetCredit{ID: credit.ID, Title: first(credit.Title, "Usage reset"), Available: available, ExpiresAt: credit.Expires})
	}
	slices.SortFunc(credits, func(a, b api.ResetCredit) int {
		switch {
		case (a.ExpiresAt == nil) != (b.ExpiresAt == nil):
			if a.ExpiresAt == nil {
				return 1
			}
			return -1
		case a.ExpiresAt != nil && !a.ExpiresAt.Equal(*b.ExpiresAt):
			return a.ExpiresAt.Compare(*b.ExpiresAt)
		}
		return cmp.Compare(a.ID, b.ID)
	})
	return credits, nil
}

// UseReset spends one banked reset. It sends one request and never repeats it.
// Any answer that does not prove the outcome is ResetUnknown.
func (p *Client) UseReset(ctx context.Context, c opencode.Credential, creditID, operationID string) api.ResetState {
	headers := map[string]string{"ChatGPT-Account-Id": text(c.Metadata["accountID"]), "Content-Type": "application/json"}
	body := map[string]string{"credit_id": creditID, "redeem_request_id": operationID}
	status, answer, err := p.postOnce(ctx, resetCreditsURL+"/consume", c, headers, body, 15*time.Second)
	var payload struct {
		Code string `json:"code"`
	}
	if err != nil || status != http.StatusOK || json.Unmarshal(answer, &payload) != nil {
		return api.ResetUnknown
	}
	switch payload.Code {
	case "reset", "already_redeemed":
		return api.ResetConfirmed
	case "nothing_to_reset":
		return api.ResetNothingToReset
	case "no_credit":
		return api.ResetNoCredit
	}
	return api.ResetUnknown
}
