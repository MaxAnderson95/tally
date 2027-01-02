package provider

import (
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"

	"github.com/MaxAnderson95/tally/api"
)

// The service installs its own runtime under the server base directory. The
// npm launcher keeps it under the T3 home instead, outside the "serve" folder.
func t3Command(root string) (binary, base string, err error) {
	var runtime struct{ ServerVersion string }
	base = filepath.Join(root, "serve")
	data, err := os.ReadFile(filepath.Join(base, "userdata", "server-runtime.json"))
	if errors.Is(err, os.ErrNotExist) {
		base = root
		data, err = os.ReadFile(filepath.Join(base, "userdata", "server-runtime.json"))
	}
	if err != nil {
		return "", "", err
	}
	if json.Unmarshal(data, &runtime) != nil {
		return "", "", errors.New("invalid T3 Code runtime")
	}
	if v := runtime.ServerVersion; filepath.IsLocal(v) && filepath.Base(v) == v && v != "." {
		for _, home := range []string{base, root} {
			path := filepath.Join(home, "runtime", "versions", v, "t3")
			if _, err := os.Stat(path); err == nil {
				return path, base, nil
			}
		}
	}
	return "t3", base, nil
}

type t3Window struct {
	ID, Label          string
	UsedPercent        *float64
	WindowDurationMins int
	ResetsAt           *time.Time
}

var antigravityLabels = map[string]string{
	"gemini-5h": "Gemini 5-hour", "gemini-weekly": "Gemini weekly",
	"3p-5h": "Claude/GPT 5-hour", "3p-weekly": "Claude/GPT weekly",
}

// Antigravity reads one local T3 Code snapshot for all accounts. T3 owns
// sign-in, usage permission and provider refreshes, including on manual refresh.
func Antigravity(ctx context.Context, root, machineID string) ([]api.Subscription, error) {
	binary, base, err := t3Command(root)
	if err != nil {
		return nil, err
	}
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, binary, "usage", "limits", "--base-dir", base)
	cmd.WaitDelay = time.Second
	cmd.Env = []string{"HOME=" + os.Getenv("HOME"), "PATH=" + os.Getenv("PATH")}
	output, err := cmd.Output()
	if err != nil {
		// Return only the process error, never its output.
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		return nil, err
	}
	var report struct {
		Cached   bool
		Accounts []struct {
			ID, Driver, DisplayName, Email, SourceLabel string
			Plan                                        *string
			Limits                                      struct {
				CheckedAt time.Time
				Windows   []t3Window
			}
		}
	}
	if json.Unmarshal(output, &report) != nil || !report.Cached || report.Accounts == nil {
		return nil, errors.New("invalid T3 Code limits")
	}
	var subscriptions []api.Subscription
	for _, a := range report.Accounts {
		if a.Driver != "antigravity" || a.SourceLabel != "" || a.ID == "" || a.Limits.CheckedAt.IsZero() {
			continue
		}
		email := strings.ToLower(strings.TrimSpace(a.Email))
		id := "sub_" + accountKey(a.Driver, api.KindSubscription, email)
		if email == "" {
			// T3's account ID names an instance, which may be reused on another machine.
			id = "sub_local_" + accountKey(a.Driver, api.KindSubscription, machineID, a.ID)
		}
		name := strings.TrimSpace(a.DisplayName)
		if strings.EqualFold(name, "Antigravity") {
			name = ""
		}
		sub := api.Subscription{
			ID: id, Provider: a.Driver, Kind: api.KindSubscription, Identified: email != "",
			Name: cmp.Or(name, email, a.ID), Plan: a.Plan, Usage: &api.Usage{},
			Reading: api.Reading{ObservedAt: &a.Limits.CheckedAt},
		}
		for _, b := range a.Limits.Windows {
			if b.ID == "" || b.UsedPercent == nil || *b.UsedPercent < 0 || *b.UsedPercent > 100 {
				continue
			}
			w := api.Window{ID: b.ID, Scope: api.ScopeModel, Overview: true, UsedPercent: b.UsedPercent,
				Label: cmp.Or(antigravityLabels[b.ID], b.Label, b.ID), ResetsAt: b.ResetsAt, ObservedAt: sub.Reading.ObservedAt}
			if b.WindowDurationMins > 0 {
				w.DurationSeconds = ptr(float64(b.WindowDurationMins) * 60)
			}
			if w.ResetsAt != nil && w.ResetsAt.Unix() <= 0 {
				w.ResetsAt = nil
			}
			sub.Usage.Windows = append(sub.Usage.Windows, w)
		}
		if len(sub.Usage.Windows) > 0 {
			subscriptions = append(subscriptions, sub)
		}
	}
	return subscriptions, nil
}
