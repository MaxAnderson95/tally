// Command tally-demo serves two linked machines with made-up accounts, for
// working on clients. It contacts no provider and reads no real credentials.
package main

import (
	"context"
	"encoding/base64"
	"fmt"
	"io"
	"log/slog"
	"math/rand/v2"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/MaxAnderson95/tally/api"
	"github.com/MaxAnderson95/tally/internal/access"
	"github.com/MaxAnderson95/tally/internal/fleet"
	"github.com/MaxAnderson95/tally/internal/httpapi"
	"github.com/MaxAnderson95/tally/internal/testkit"
	"github.com/MaxAnderson95/tally/web"
)

const token = "tally-demo-token"

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	if err := run(ctx); err != nil {
		fmt.Fprintln(os.Stderr, "tally-demo:", err)
		os.Exit(1)
	}
}

func run(ctx context.Context) error {
	dir, err := os.MkdirTemp("", "tally-demo.*")
	if err != nil {
		return err
	}
	defer os.RemoveAll(dir)
	port := 7494
	if value := os.Getenv("TALLY_DEMO_PORT"); value != "" {
		if port, err = strconv.Atoi(value); err != nil {
			return fmt.Errorf("TALLY_DEMO_PORT must be a number, not %q", value)
		}
	}
	providers := fakeProviders()
	laptop, _, err := start(ctx, filepath.Join(dir, "laptop"), "Laptop", "darwin", port, providers)
	if err != nil {
		return err
	}
	_, devbox, err := start(ctx, filepath.Join(dir, "devbox"), "Devbox", "linux", port+1, providers)
	if err != nil {
		return err
	}
	code, err := devbox.NewCode(api.AccessFull)
	if err != nil {
		return err
	}
	if err := laptop.Link(ctx, api.LinkRequest{URL: fmt.Sprintf("http://127.0.0.1:%d", port+1), Code: code.Code}); err != nil {
		return err
	}
	fmt.Printf("Laptop: http://127.0.0.1:%d\nDevbox: http://127.0.0.1:%d\nToken for both: %s\n", port, port+1, token)
	fmt.Printf("Sign in to the web app: TALLY_URL=http://127.0.0.1:%d TALLY_TOKEN=%s go run ./cmd/tally pair\n", port, token)
	<-ctx.Done()
	return nil
}

func start(ctx context.Context, dir, name, system string, port int, providers http.RoundTripper) (*fleet.Fleet, *access.Store, error) {
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return nil, nil, err
	}
	db := testkit.OpenDatabase(filepath.Join(dir, "opencode.db"))
	fill(db, name == "Laptop")
	service := filepath.Join(dir, "service.json")
	db.Service(service)
	clients, err := access.Open(filepath.Join(dir, "clients.json"), token, time.Now)
	if err != nil {
		return nil, nil, err
	}
	machine := api.Machine{ID: "machine_" + strings.ToLower(name), Name: name, OS: system, Version: "demo"}
	f, err := fleet.New(ctx, fleet.Config{Machine: machine, StateDir: dir, Database: db.Path, Service: service,
		HTTP: &http.Client{Transport: providers}, Access: clients, Log: slog.New(slog.NewTextHandler(os.Stderr, nil)), Now: time.Now})
	if err != nil {
		return nil, nil, err
	}
	listener, err := net.Listen("tcp", fmt.Sprintf("127.0.0.1:%d", port))
	if err != nil {
		return nil, nil, err
	}
	server := &http.Server{Handler: httpapi.New(f, clients, machine, web.Files()), ReadHeaderTimeout: 10 * time.Second,
		BaseContext: func(net.Listener) context.Context { return ctx }}
	go f.Run()
	go func() { _ = server.Serve(listener) }()
	return f, clients, nil
}

func fill(db *testkit.Database, laptop bool) {
	suffix := "_devbox"
	if laptop {
		suffix = "_laptop"
	}
	oauth := func(token string) map[string]any {
		return map[string]any{"type": "oauth", "methodID": "device", "access": token, "refresh": "demo", "expires": time.Now().AddDate(1, 0, 0).UnixMilli()}
	}
	key := func(key string) map[string]any { return map[string]any{"type": "key", "key": key} }
	db.Add("cred_work"+suffix, "anthropic", "Work", !laptop, oauth("work"))
	personal := "personal"
	if !laptop {
		personal = "personal-ended"
	}
	db.Add("cred_personal"+suffix, "anthropic", "Personal", laptop, oauth(personal))
	db.Add("cred_api"+suffix, "anthropic", "Company API", false, key("sk-demo"))
	openai := oauth("h." + base64.RawURLEncoding.EncodeToString([]byte(`{"https://api.openai.com/auth":{"chatgpt_user_id":"demo"}}`)) + ".s")
	openai["metadata"] = map[string]any{"accountID": "demo-workspace"}
	db.Add("cred_openai"+suffix, "openai", "Personal", true, openai)
	if laptop {
		side := oauth("side")
		side["metadata"] = map[string]any{"refreshExpires": time.Now().AddDate(0, 0, 5).UnixMilli()}
		db.Add("cred_side"+suffix, "anthropic", "Side project", false, side)
		db.Add("cred_go"+suffix, "opencode-go", "Go", true, key("go-demo"))
		db.Thread("ses_pinned_1", "", "Release notes", `{"sessionAccount":{"anthropic":"cred_side_laptop"}}`)
		db.Thread("ses_pinned_2", "", "Fix the login page", `{"sessionAccount":{"anthropic":"cred_side_laptop"}}`)
		db.Message("ses_pinned_1", "msg_recent", time.Now().Add(-20*time.Minute), "anthropic", "claude-opus-demo", `{}`)
		db.Message("ses_pinned_2", "msg_idle", time.Now().Add(-24*time.Hour), "anthropic", "claude-opus-demo", `{}`)
	} else {
		db.Add("cred_go_old"+suffix, "opencode-go", "Old key", true, key("go-expired"))
		db.Add("cred_xai"+suffix, "xai", "Grok", true, oauth("h."+base64.RawURLEncoding.EncodeToString([]byte(`{"sub":"demo"}`))+".s"))
	}
	models := [][2]string{{"anthropic", "claude-opus-demo"}, {"anthropic", "claude-haiku-demo"}, {"openai", "gpt-demo"}, {"opencode-go", "unlisted-demo"}}
	for day := range 30 {
		for i := range rand.IntN(40) {
			model := models[rand.IntN(len(models))]
			at := time.Now().Add(-time.Duration(day)*24*time.Hour - rand.N(6*time.Hour))
			db.Message("ses_"+strconv.Itoa(day), fmt.Sprintf("msg_%d_%d", day, i), at, model[0], model[1],
				fmt.Sprintf(`{"input":%d,"output":%d,"reasoning":%d,"cache":{"read":%d,"write":%d}}`,
					rand.IntN(9000), rand.IntN(4000), rand.IntN(2000), rand.IntN(180000), rand.IntN(12000)))
		}
	}
}

func fakeProviders() *testkit.Providers {
	p := testkit.NewProviders()
	in := func(d time.Duration) string { return time.Now().Add(d).UTC().Format(time.RFC3339) }
	bearer := func(r *http.Request) string { return strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ") }
	short, long := in(2*time.Hour+10*time.Minute), in(70*time.Hour)

	p.Handle("api.anthropic.com/api/oauth/profile", func(r *http.Request) (int, string) {
		plan := map[string]string{"work": `"organization_type":"claude_team","seat_tier":"team_tier_1"`}[bearer(r)]
		if plan == "" {
			plan = `"organization_type":"claude_max"`
		}
		return 200, fmt.Sprintf(`{"account":{"uuid":%q},"organization":{"uuid":"org",%s}}`, strings.TrimSuffix(bearer(r), "-ended"), plan)
	})
	p.Handle("api.anthropic.com/api/oauth/usage", func(r *http.Request) (int, string) {
		if bearer(r) == "personal-ended" {
			return 401, ""
		}
		used := map[string][3]int{"work": {97, 64, 20}, "personal": {38, 71, 5}, "side": {0, 3, 0}}[bearer(r)]
		return 200, fmt.Sprintf(`{"five_hour":{"utilization":%d,"resets_at":%q},"seven_day":{"utilization":%d,"resets_at":%q},
			"limits":[{"kind":"weekly_scoped","group":"weekly","percent":%d,"resets_at":%q,"scope":{"model":{"display_name":"Fable"}}}],
			"spend":{"enabled":%t,"used":{"amount_minor":1250,"currency":"USD","exponent":2},"limit":{"amount_minor":5000,"currency":"USD","exponent":2}}}`,
			used[0], short, used[1], long, used[2], long, bearer(r) == "work")
	})
	p.Handle("chatgpt.com/backend-api/wham/usage", func(*http.Request) (int, string) {
		return 200, `{"plan_type":"pro","rate_limit":{"primary_window":{"used_percent":12,"limit_window_seconds":18000,"reset_after_seconds":9000},
			"secondary_window":{"used_percent":88,"limit_window_seconds":604800,"reset_after_seconds":260000}},"credits":{"balance":"25"},"rate_limit_reset_credits":{"available_count":2}}`
	})
	p.Respond("chatgpt.com/backend-api/wham/rate-limit-reset-credits", fmt.Sprintf(
		`{"credits":[{"id":"credit_1","status":"available","title":"Usage reset","expires_at":%q},{"id":"credit_2","status":"available","title":"Usage reset","expires_at":null}]}`, in(400*time.Hour)))
	p.Handle("chatgpt.com/backend-api/wham/rate-limit-reset-credits/consume", func(r *http.Request) (int, string) {
		// The second credit shows what an unclear outcome looks like.
		if body, _ := io.ReadAll(r.Body); strings.Contains(string(body), "credit_2") {
			return 502, ""
		}
		return 200, `{"code":"reset","windows_reset":2}`
	})
	p.Handle("opencode.ai/zen/go/v1/usage", func(r *http.Request) (int, string) {
		if bearer(r) == "go-expired" {
			return 401, ""
		}
		return 200, fmt.Sprintf(`{"usage":{"rolling":{"percent":100,"resetsAt":%q},"weekly":{"percent":45,"resetsAt":%q},"monthly":{"percent":30,"resetsAt":%q}}}`, short, long, in(300*time.Hour))
	})
	p.Respond("cli-chat-proxy.grok.com/v1/billing", fmt.Sprintf(
		`{"config":{"currentPeriod":{"type":"USAGE_PERIOD_TYPE_WEEKLY","start":%q,"end":%q},"creditUsagePercent":22}}`, in(-98*time.Hour), long))
	p.Respond("cli-chat-proxy.grok.com/v1/settings", `{"subscription_tier_display":"SuperGrok"}`)
	p.Respond("api.anthropic.com/v1/models", `{"data":[{"id":"claude-haiku-demo","display_name":"Haiku (demo)"},{"id":"claude-opus-demo","display_name":"Opus (demo)"}]}`)
	p.Respond("chatgpt.com/backend-api/codex/models", `{"models":[{"slug":"gpt-demo","display_name":"GPT (demo)","visibility":"list"}]}`)
	p.Respond("api.anthropic.com/v1/messages", "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}\ndata: {\"type\":\"message_stop\"}\n")
	p.Respond("models.dev/api.json", `{"anthropic":{"models":{"claude-opus-demo":{"cost":{"input":5,"output":25,"cache_read":0.5,"cache_write":6.25}},
		"claude-haiku-demo":{"cost":{"input":1,"output":5,"cache_read":0.1,"cache_write":1.25}}}},"openai":{"models":{"gpt-demo":{"cost":{"input":2,"output":10,"cache_read":0.2,"cache_write":2}}}}}`)
	return p
}
