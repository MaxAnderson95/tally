package main

import (
	"bytes"
	"cmp"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"strings"
	"text/tabwriter"
	"time"

	"github.com/urfave/cli/v3"

	"github.com/MaxAnderson95/tally/api"
	"github.com/MaxAnderson95/tally/internal/config"
)

// request sends one API request and returns the body of a successful answer.
func request(ctx context.Context, method, path string, body any) ([]byte, error) {
	cfg, err := config.Load()
	if err != nil {
		return nil, err
	}
	token, err := cfg.Token(false)
	if err != nil {
		return nil, err
	}
	var payload io.Reader
	if body != nil {
		data, err := json.Marshal(body)
		if err != nil {
			return nil, err
		}
		payload = bytes.NewReader(data)
	}
	base := strings.TrimRight(cmp.Or(os.Getenv("TALLY_URL"), "http://"+cfg.Listen), "/")
	ctx, cancel := context.WithTimeout(ctx, 60*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, method, base+path, payload)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Authorization", "Bearer "+token)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return nil, fmt.Errorf("no Tally server answered at %s: start one with `tally serve`", base)
	}
	defer resp.Body.Close()
	answer, err := io.ReadAll(resp.Body)
	if err != nil {
		return nil, err
	}
	if resp.StatusCode >= 300 {
		var failure api.ErrorResponse
		if json.Unmarshal(answer, &failure) == nil && failure.Error.Message != "" {
			return nil, &failure.Error
		}
		return nil, fmt.Errorf("%s returned HTTP %d", base, resp.StatusCode)
	}
	return answer, nil
}

// show sends a request that answers with the State and prints it.
func show(ctx context.Context, cmd *cli.Command, method, path string, body any) error {
	answer, err := request(ctx, method, path, body)
	if err != nil {
		return err
	}
	if cmd.Bool("json") {
		_, err := cmd.Root().Writer.Write(answer)
		return err
	}
	var state api.State
	if err := json.Unmarshal(answer, &state); err != nil {
		return err
	}
	return render(cmd.Root().Writer, state)
}

func render(w io.Writer, state api.State) error {
	table := tabwriter.NewWriter(w, 0, 0, 2, ' ', 0)
	fmt.Fprintln(table, "PROVIDER\tACCOUNT\tPLAN\tLEFT\tACTIVE ON")
	var notes []string
	for _, s := range state.Subscriptions {
		var active []string
		for _, m := range state.Machines {
			for _, l := range m.Logins {
				if l.SubscriptionID == s.ID && l.Active {
					active = append(active, m.Name)
				}
			}
		}
		plan := "-"
		if s.Kind == api.KindAPIKey {
			plan = "API key"
		} else if s.Plan != nil {
			plan = *s.Plan
		}
		fmt.Fprintf(table, "%s\t%s\t%s\t%s\t%s\n", s.Provider, s.Name, plan, left(s, state.GeneratedAt), cmp.Or(strings.Join(active, ", "), "-"))
		if s.Reading.Error != nil && s.Reading.Error.Code != "credentials_rejected" { // the login's notice says more
			notes = append(notes, fmt.Sprintf("%s %s: %s", s.Provider, s.Name, s.Reading.Error.Message))
		}
	}
	if err := table.Flush(); err != nil {
		return err
	}
	for _, m := range state.Machines {
		if m.Connection == api.ConnectionOffline {
			notes = append(notes, m.Name+" is offline; this is what it last reported.")
		}
		if m.OpenCode.Error != nil {
			notes = append(notes, m.Name+": "+m.OpenCode.Error.Message)
		}
		for _, rule := range m.Failover {
			if rule.SleepingUntil != nil {
				notes = append(notes, fmt.Sprintf("%s, %s: Failover sleeping until %s.", m.Name, rule.Integration, rule.SleepingUntil.Local().Format("3:04 PM MST")))
			}
		}
		for _, l := range m.Logins {
			if l.Notice != nil {
				notes = append(notes, *l.Notice)
			}
		}
	}
	for _, note := range notes {
		if _, err := fmt.Fprintf(w, "\n! %s", note); err != nil {
			return err
		}
	}
	if len(notes) > 0 {
		_, err := fmt.Fprintln(w)
		return err
	}
	return nil
}

func left(s api.Subscription, now time.Time) string {
	if s.Kind == api.KindAPIKey {
		return "-"
	}
	if s.Usage == nil {
		return "not read yet"
	}
	var parts []string
	for _, window := range s.Usage.Windows {
		if !window.Overview {
			continue
		}
		part := window.Label + " ?"
		if window.RemainingPercent != nil {
			part = fmt.Sprintf("%s %.0f%%", window.Label, *window.RemainingPercent)
		}
		if window.ResetsAt != nil && window.ResetsAt.After(now) {
			part += " (" + until(window.ResetsAt.Sub(now)) + ")"
		}
		parts = append(parts, part)
	}
	text := cmp.Or(strings.Join(parts, ", "), "no limits reported")
	if s.Reading.Stale {
		text += " [old]"
	}
	return text
}

func until(d time.Duration) string {
	minutes := int(d.Minutes())
	switch {
	case minutes >= 1440:
		return fmt.Sprintf("%dd %dh", minutes/1440, minutes/60%24)
	case minutes >= 60:
		return fmt.Sprintf("%dh %dm", minutes/60, minutes%60)
	default:
		return fmt.Sprintf("%dm", minutes)
	}
}
