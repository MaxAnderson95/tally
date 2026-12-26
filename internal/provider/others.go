package provider

import (
	"cmp"
	"context"
	"encoding/json"
	"time"

	"github.com/MaxAnderson95/tally/api"
	"github.com/MaxAnderson95/tally/internal/opencode"
)

func (p *Client) openAIUsage(ctx context.Context, c opencode.Credential) (Result, error) {
	workspace := text(c.Metadata["accountID"])
	if workspace == "" {
		return Result{}, &Error{Fault: api.Fault{Code: "credentials_incomplete", Message: "OpenCode has not stored this account's ChatGPT workspace. Sign in again in OpenCode."}}
	}
	type meter struct {
		Used       *float64 `json:"used_percent"`
		Seconds    *float64 `json:"limit_window_seconds"`
		ResetAt    *float64 `json:"reset_at"`
		ResetAfter *float64 `json:"reset_after_seconds"`
	}
	type limit struct {
		Primary   *meter `json:"primary_window"`
		Secondary *meter `json:"secondary_window"`
	}
	var payload struct {
		Plan       string `json:"plan_type"`
		RateLimit  *limit `json:"rate_limit"`
		Additional []struct {
			Name      string `json:"limit_name"`
			Feature   string `json:"metered_feature"`
			Model     string `json:"normal_model_slug"`
			RateLimit *limit `json:"rate_limit"`
		} `json:"additional_rate_limits"`
		Credits *struct {
			Balance   *string `json:"balance"`
			Has       *bool   `json:"has_credits"`
			Unlimited bool    `json:"unlimited"`
		} `json:"credits"`
		Resets *struct {
			Available *int `json:"available_count"`
		} `json:"rate_limit_reset_credits"`
	}
	headers := map[string]string{"ChatGPT-Account-Id": workspace}
	if err := p.get(ctx, "OpenAI", "https://chatgpt.com/backend-api/wham/usage", c, headers, &payload); err != nil {
		return Result{}, err
	}
	if payload.Plan == "" && payload.RateLimit == nil && payload.Credits == nil {
		return Result{}, invalid("OpenAI")
	}

	now := time.Now()
	windows := map[string]api.Window{}
	add := func(l *limit, prefix, name string, scope api.Scope) {
		if l == nil {
			return
		}
		// "Primary" is not always the 5-hour window, so the reported length names it.
		for slot, m := range map[string]*meter{"primary": l.Primary, "secondary": l.Secondary} {
			if m == nil {
				continue
			}
			if m.Seconds != nil && *m.Seconds <= 0 {
				m.Seconds = nil
			}
			w := api.Window{ID: prefix + ":" + slot, Label: durationLabel(m.Seconds, "Limit"), Scope: scope,
				Overview: scope == api.ScopeAccount, DurationSeconds: m.Seconds, UsedPercent: m.Used}
			if name != "" {
				w.Label = name + " " + w.Label
			}
			if m.ResetAt != nil {
				w.ResetsAt = ptr(time.Unix(int64(*m.ResetAt), 0).UTC())
			} else if m.ResetAfter != nil {
				w.ResetsAt = ptr(now.Add(time.Duration(*m.ResetAfter) * time.Second).UTC())
			}
			windows[w.ID] = w
		}
	}
	add(payload.RateLimit, "rate_limit", "", api.ScopeAccount)
	for _, extra := range payload.Additional {
		scope := api.ScopeOther
		if extra.Model != "" {
			scope = api.ScopeModel
		}
		add(extra.RateLimit, "additional:"+extra.Feature+":"+extra.Name, cmp.Or(extra.Name, extra.Feature), scope)
	}

	result := Result{Usage: api.Usage{Windows: sorted(windows)}}
	if payload.Plan != "" {
		names := map[string]string{"plus": "Plus", "pro": "Pro 20x", "prolite": "Pro 5x", "self_serve_business_prolite": "Business Premium"}
		result.Plan = ptr(cmp.Or(names[payload.Plan], payload.Plan))
	}
	if credits := payload.Credits; credits != nil {
		result.Usage.Credits = &api.Credits{Balance: credits.Balance, Unlimited: credits.Unlimited}
		if credits.Balance == nil && credits.Has != nil && !*credits.Has && !credits.Unlimited {
			result.Usage.Credits.Balance = ptr("0")
		}
	}
	if payload.Resets != nil {
		result.Usage.ResetsAvailable = payload.Resets.Available
	}
	return result, nil
}

func (p *Client) goUsage(ctx context.Context, c opencode.Credential) (Result, error) {
	var payload struct {
		Usage map[string]struct {
			Percent  *float64   `json:"percent"`
			ResetsAt *time.Time `json:"resetsAt"`
		} `json:"usage"`
	}
	if err := p.get(ctx, "OpenCode Go", "https://opencode.ai/zen/go/v1/usage", c, nil, &payload); err != nil {
		return Result{}, err
	}
	if payload.Usage == nil {
		return Result{}, invalid("OpenCode Go")
	}
	windows := []api.Window{}
	for _, w := range []api.Window{
		{ID: "rolling", Label: "5-hour", DurationSeconds: ptr(fiveHours)},
		{ID: "weekly", Label: "Weekly", DurationSeconds: ptr(week)},
		{ID: "monthly", Label: "Monthly"},
	} {
		if m, ok := payload.Usage[w.ID]; ok {
			w.Scope, w.Overview, w.UsedPercent, w.ResetsAt = api.ScopeAccount, true, m.Percent, m.ResetsAt
			windows = append(windows, w)
		}
	}
	return Result{Usage: api.Usage{Windows: windows}, Plan: ptr("Go")}, nil
}

func (p *Client) grokUsage(ctx context.Context, c opencode.Credential) (Result, error) {
	headers := map[string]string{"X-XAI-Token-Auth": "xai-grok-cli"}
	type amount struct {
		Value json.Number `json:"val"`
	}
	var payload struct {
		Config *struct {
			Period struct {
				Type  string    `json:"type"`
				Start time.Time `json:"start"`
				End   time.Time `json:"end"`
			} `json:"currentPeriod"`
			Used    *float64 `json:"creditUsagePercent"`
			Cap     *amount  `json:"onDemandCap"`
			OnUsage *amount  `json:"onDemandUsed"`
		} `json:"config"`
	}
	if err := p.get(ctx, "xAI", "https://cli-chat-proxy.grok.com/v1/billing?format=credits", c, headers, &payload); err != nil {
		return Result{}, err
	}
	if payload.Config == nil || !payload.Config.Period.End.After(payload.Config.Period.Start) {
		return Result{}, invalid("xAI")
	}
	config := payload.Config
	result := Result{Usage: api.Usage{Windows: []api.Window{}}}
	if config.Period.Type == "USAGE_PERIOD_TYPE_WEEKLY" {
		// The response omits the percentage when it is zero.
		used := 0.0
		if config.Used != nil {
			used = *config.Used
		}
		result.Usage.Windows = append(result.Usage.Windows, api.Window{ID: "weekly", Label: "Weekly", Scope: api.ScopeAccount, Overview: true,
			DurationSeconds: ptr(config.Period.End.Sub(config.Period.Start).Seconds()), UsedPercent: &used, ResetsAt: &config.Period.End})
	}
	credits := func(a *amount) *api.Money {
		if a == nil || a.Value == "" {
			return nil
		}
		value, ok := decimal(a.Value, 0)
		if !ok {
			return nil
		}
		return &api.Money{Amount: value, Currency: "credits"}
	}
	if limit := credits(config.Cap); limit != nil {
		result.Usage.ExtraUsage = &api.ExtraUsage{Enabled: ptr(limit.Amount != "0"), Used: credits(config.OnUsage), Limit: limit}
	}

	var settings struct {
		Plan string `json:"subscription_tier_display"`
	}
	// The plan name is optional, so its failure must not discard the usage.
	if p.get(ctx, "xAI", "https://cli-chat-proxy.grok.com/v1/settings", c, headers, &settings) == nil && settings.Plan != "" {
		result.Plan = &settings.Plan
	}
	return result, nil
}
