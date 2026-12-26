package provider

import (
	"cmp"
	"context"
	"encoding/json"
	"slices"
	"strings"
	"time"

	"github.com/MaxAnderson95/tally/api"
	"github.com/MaxAnderson95/tally/internal/opencode"
)

var anthropicHeaders = map[string]string{
	"anthropic-beta": "oauth-2025-04-20",
	"User-Agent":     "claude-code/2.1.69",
}

func (p *Client) anthropicProfile(ctx context.Context, c opencode.Credential) (Identity, error) {
	var profile struct {
		Account struct {
			UUID string `json:"uuid"`
		} `json:"account"`
		Organization struct {
			UUID string `json:"uuid"`
			Type string `json:"organization_type"`
			Seat string `json:"seat_tier"`
		} `json:"organization"`
	}
	if err := p.get(ctx, "Anthropic", "https://api.anthropic.com/api/oauth/profile", c, anthropicHeaders, &profile); err != nil {
		return Identity{}, err
	}
	// Two people can share an organization, and one person can belong to two.
	identity := Identity{Key: key(c, profile.Account.UUID, profile.Organization.UUID)}
	if identity.Key == "" {
		return Identity{}, invalid("Anthropic")
	}
	if kind := profile.Organization.Type; kind != "" {
		names := map[string]string{"claude_team": "Team", "claude_pro": "Pro", "claude_max": "Max", "claude_enterprise": "Enterprise"}
		seats := map[string]string{"team_standard": "Team Standard", "team_tier_1": "Team Premium"}
		plan := cmp.Or(names[kind], kind)
		if kind == "claude_team" {
			plan = cmp.Or(seats[profile.Organization.Seat], plan)
		}
		identity.Plan = &plan
	}
	return identity, nil
}

func (p *Client) anthropicUsage(ctx context.Context, c opencode.Credential) (Result, error) {
	type meter struct {
		Utilization *float64   `json:"utilization"`
		ResetsAt    *time.Time `json:"resets_at"`
	}
	type amount struct {
		Minor    json.Number `json:"amount_minor"`
		Currency string      `json:"currency"`
		Exponent int         `json:"exponent"`
	}
	var payload struct {
		FiveHour *meter `json:"five_hour"`
		SevenDay *meter `json:"seven_day"`
		Opus     *meter `json:"seven_day_opus"`
		Sonnet   *meter `json:"seven_day_sonnet"`
		Limits   []struct {
			Kind     string     `json:"kind"`
			Group    string     `json:"group"`
			Percent  *float64   `json:"percent"`
			ResetsAt *time.Time `json:"resets_at"`
			Scope    *struct {
				Model *struct {
					ID   string `json:"id"`
					Name string `json:"display_name"`
				} `json:"model"`
				Surface string `json:"surface"`
			} `json:"scope"`
		} `json:"limits"`
		Spend *struct {
			Enabled *bool   `json:"enabled"`
			Used    *amount `json:"used"`
			Limit   *amount `json:"limit"`
		} `json:"spend"`
		Extra *struct {
			Enabled  *bool        `json:"is_enabled"`
			Used     *json.Number `json:"used_credits"`
			Limit    *json.Number `json:"monthly_limit"`
			Currency string       `json:"currency"`
			Places   *int         `json:"decimal_places"`
		} `json:"extra_usage"`
	}
	if err := p.get(ctx, "Anthropic", "https://api.anthropic.com/api/oauth/usage", c, anthropicHeaders, &payload); err != nil {
		return Result{}, err
	}
	if payload.FiveHour == nil && payload.SevenDay == nil && payload.Limits == nil && payload.Spend == nil && payload.Extra == nil {
		return Result{}, invalid("Anthropic")
	}

	windows := map[string]api.Window{}
	for _, m := range []struct {
		id, label string
		meter     *meter
		scope     api.Scope
		duration  float64
	}{
		{"session", "5-hour", payload.FiveHour, api.ScopeAccount, fiveHours},
		{"weekly_all", "Weekly", payload.SevenDay, api.ScopeAccount, week},
		{"weekly_scoped:opus", "Opus weekly", payload.Opus, api.ScopeModel, week},
		{"weekly_scoped:sonnet", "Sonnet weekly", payload.Sonnet, api.ScopeModel, week},
	} {
		if m.meter != nil {
			windows[m.id] = api.Window{ID: m.id, Label: m.label, Scope: m.scope, Overview: m.scope == api.ScopeAccount,
				DurationSeconds: ptr(m.duration), UsedPercent: m.meter.Utilization, ResetsAt: m.meter.ResetsAt}
		}
	}
	// limits is the newer shape and wins over the named meters.
	for _, limit := range payload.Limits {
		w := api.Window{ID: limit.Kind, Label: limit.Kind, Scope: api.ScopeAccount, UsedPercent: limit.Percent, ResetsAt: limit.ResetsAt}
		switch {
		case limit.Kind == "session":
			w.Label, w.DurationSeconds = "5-hour", ptr(fiveHours)
		case limit.Group == "weekly":
			w.Label, w.DurationSeconds = "Weekly", ptr(week)
		}
		if limit.Scope != nil || limit.Kind == "weekly_scoped" {
			switch {
			case limit.Scope != nil && limit.Scope.Model != nil && cmp.Or(limit.Scope.Model.ID, limit.Scope.Model.Name) != "":
				model := limit.Scope.Model
				name := cmp.Or(model.Name, model.ID)
				w.Scope, w.Label, w.Overview = api.ScopeModel, name, strings.EqualFold(name, "fable")
				if limit.Group == "weekly" {
					w.Label += " weekly"
				}
				w.ID += ":" + cmp.Or(model.ID, strings.ToLower(model.Name))
			case limit.Scope != nil && limit.Scope.Surface != "":
				w.Scope, w.Label = api.ScopeOther, limit.Scope.Surface
				w.ID += ":surface:" + limit.Scope.Surface
			default:
				// Without a named scope this would read as an account-wide limit.
				continue
			}
		}
		w.Overview = w.Overview || w.Scope == api.ScopeAccount
		windows[w.ID] = w
	}

	usage := api.Usage{Windows: sorted(windows)}
	valid := true
	money := func(minor json.Number, exponent int, currency string) *api.Money {
		value, ok := decimal(minor, exponent)
		valid = valid && ok && currency != ""
		return &api.Money{Amount: value, Currency: currency}
	}
	if spend := payload.Spend; spend != nil {
		usage.ExtraUsage = &api.ExtraUsage{Enabled: spend.Enabled}
		if spend.Used != nil {
			usage.ExtraUsage.Used = money(spend.Used.Minor, spend.Used.Exponent, spend.Used.Currency)
		}
		if spend.Limit != nil {
			usage.ExtraUsage.Limit = money(spend.Limit.Minor, spend.Limit.Exponent, spend.Limit.Currency)
		}
	} else if extra := payload.Extra; extra != nil {
		usage.ExtraUsage = &api.ExtraUsage{Enabled: extra.Enabled}
		places, currency := 2, cmp.Or(extra.Currency, "USD")
		if extra.Places != nil {
			places = *extra.Places
		}
		if extra.Used != nil {
			usage.ExtraUsage.Used = money(*extra.Used, places, currency)
		}
		if extra.Limit != nil {
			usage.ExtraUsage.Limit = money(*extra.Limit, places, currency)
		}
	}
	if !valid {
		return Result{}, invalid("Anthropic")
	}
	return Result{Usage: usage}, nil
}

// sorted orders windows shortest first, with unknown durations last.
func sorted(windows map[string]api.Window) []api.Window {
	list := make([]api.Window, 0, len(windows))
	for _, w := range windows {
		list = append(list, w)
	}
	slices.SortFunc(list, func(a, b api.Window) int {
		length := func(w api.Window) float64 {
			if w.DurationSeconds == nil {
				return 1e18
			}
			return *w.DurationSeconds
		}
		return cmp.Or(cmp.Compare(length(a), length(b)), cmp.Compare(a.ID, b.ID))
	})
	return list
}
