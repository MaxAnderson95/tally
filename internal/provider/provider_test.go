package provider_test

import (
	"encoding/base64"
	"errors"
	"net/http"
	"os"
	"testing"

	"github.com/MaxAnderson95/tally/api"
	"github.com/MaxAnderson95/tally/internal/opencode"
	"github.com/MaxAnderson95/tally/internal/provider"
	"github.com/MaxAnderson95/tally/internal/testkit"
)

const (
	anthropicUsage   = "api.anthropic.com/api/oauth/usage"
	anthropicProfile = "api.anthropic.com/api/oauth/profile"
	openAIUsage      = "chatgpt.com/backend-api/wham/usage"
	goUsage          = "opencode.ai/zen/go/v1/usage"
	grokBilling      = "cli-chat-proxy.grok.com/v1/billing"
	grokSettings     = "cli-chat-proxy.grok.com/v1/settings"
)

func setup(t *testing.T) (*provider.Client, *testkit.Providers) {
	providers := testkit.NewProviders()
	return &provider.Client{HTTP: &http.Client{Transport: providers}}, providers
}

func fixture(t *testing.T, name string) string {
	t.Helper()
	data, err := os.ReadFile("testdata/" + name + ".json")
	if err != nil {
		t.Fatal(err)
	}
	return string(data)
}

func subscription(integration, token string) opencode.Credential {
	return opencode.Credential{Integration: integration, Kind: api.KindSubscription, Secret: token}
}

func used(t *testing.T, usage api.Usage, id string) *float64 {
	t.Helper()
	for _, w := range usage.Windows {
		if w.ID == id {
			return w.UsedPercent
		}
	}
	t.Fatalf("no window %q in %+v", id, usage.Windows)
	return nil
}

func TestAnthropicUsage(t *testing.T) {
	client, providers := setup(t)
	providers.Respond(anthropicUsage, fixture(t, "anthropic-usage"))
	got, err := client.Read(t.Context(), subscription("anthropic", "t"))
	if err != nil {
		t.Fatal(err)
	}
	for id, want := range map[string]float64{"session": 20, "weekly_all": 25, "weekly_scoped:fable": 40, "weekly_scoped:sonnet": 7} {
		if u := used(t, got.Usage, id); u == nil || *u != want {
			t.Errorf("%s used = %v, want %v", id, u, want)
		}
	}
	if got.Usage.Windows[0].ID != "session" {
		t.Errorf("first window = %s, want the shortest", got.Usage.Windows[0].ID)
	}
	extra := got.Usage.ExtraUsage
	if extra.Used.Amount != "1.25" || extra.Limit.Amount != "10" || extra.Limit.Currency != "USD" {
		t.Errorf("extra usage = %+v of %+v", extra.Used, extra.Limit)
	}
}

func TestOpenAIUsage(t *testing.T) {
	client, providers := setup(t)
	providers.Handle(openAIUsage, func(r *http.Request) (int, string) {
		if r.Header.Get("ChatGPT-Account-Id") != "workspace" {
			t.Error("the request does not name the workspace")
		}
		return 200, fixture(t, "openai-usage")
	})
	cred := subscription("openai", "t")
	cred.Metadata = map[string]any{"accountID": "workspace"}
	got, err := client.Read(t.Context(), cred)
	if err != nil {
		t.Fatal(err)
	}
	if *got.Plan != "Business Premium" || *got.Usage.Credits.Balance != "12.5" || *got.Usage.ResetsAvailable != 3 {
		t.Errorf("plan %q, credits %q, resets %d", *got.Plan, *got.Usage.Credits.Balance, *got.Usage.ResetsAvailable)
	}
	for _, w := range got.Usage.Windows {
		if w.ID == "rate_limit:primary" && (w.Label != "Weekly" || !w.Overview) {
			t.Errorf("a week-long primary window is labelled %q", w.Label)
		}
		if w.ID == "additional:spark:Spark:primary" && (w.Label != "Spark 2-hour" || w.Overview || w.ResetsAt == nil) {
			t.Errorf("Spark window = %+v", w)
		}
	}
	if used(t, got.Usage, "additional:reserve:Reserve:secondary") != nil {
		t.Error("an unknown percentage must stay unknown")
	}
}

func TestGoAndGrokUsage(t *testing.T) {
	client, providers := setup(t)
	providers.Respond(goUsage, fixture(t, "go-valid"))
	providers.Respond(grokBilling, fixture(t, "grok-billing"))
	got, err := client.Read(t.Context(), subscription("opencode-go", "k"))
	if err != nil {
		t.Fatal(err)
	}
	if u := used(t, got.Usage, "rolling"); *u != 12.5 || len(got.Usage.Windows) != 3 {
		t.Errorf("Go usage = %+v", got.Usage)
	}
	// Settings is unanswered here; the plan stays unknown and usage survives.
	got, err = client.Read(t.Context(), subscription("xai", "t"))
	if err != nil {
		t.Fatal(err)
	}
	if u := used(t, got.Usage, "weekly"); *u != 0 || got.Plan != nil || got.Usage.ExtraUsage.Used.Amount != "125.5" {
		t.Errorf("Grok usage = %+v", got.Usage)
	}
	providers.Respond(grokSettings, `{"subscription_tier_display":"SuperGrok"}`)
	if got, _ = client.Read(t.Context(), subscription("xai", "t")); got.Plan == nil || *got.Plan != "SuperGrok" {
		t.Errorf("Grok plan = %v", got.Plan)
	}
}

func TestReadFailures(t *testing.T) {
	client, providers := setup(t)
	for _, test := range []struct {
		status   int
		body     string
		code     string
		rejected bool
	}{
		{401, "", "credentials_rejected", true},
		{503, "", "provider_unavailable", false},
		{200, fixture(t, "go-malformed"), "provider_response_invalid", false},
		{200, `{"error":"unrelated"}`, "provider_response_invalid", false},
	} {
		providers.Handle(goUsage, func(*http.Request) (int, string) { return test.status, test.body })
		_, err := client.Read(t.Context(), subscription("opencode-go", "k"))
		var failure *provider.Error
		if !errors.As(err, &failure) || failure.Fault.Code != test.code || failure.Rejected != test.rejected {
			t.Errorf("HTTP %d %q: got %+v, want %s", test.status, test.body, err, test.code)
		}
	}
}

func TestIdentify(t *testing.T) {
	client, providers := setup(t)
	identify := func(c opencode.Credential) string {
		t.Helper()
		got, err := client.Identify(t.Context(), c)
		if err != nil {
			t.Fatal(err)
		}
		return got.Key
	}
	providers.Handle(anthropicProfile, func(r *http.Request) (int, string) {
		people := map[string]string{"Bearer work": "ann", "Bearer work-other-machine": "ann", "Bearer colleague": "bob"}
		return 200, `{"account":{"uuid":"` + people[r.Header.Get("Authorization")] + `"},"organization":{"uuid":"org","organization_type":"claude_team","seat_tier":"team_tier_1"}}`
	})
	work := identify(subscription("anthropic", "work"))
	if work == "" || work != identify(subscription("anthropic", "work-other-machine")) {
		t.Error("one account on two machines has two identities")
	}
	if work == identify(subscription("anthropic", "colleague")) {
		t.Error("two people in one organization share an identity")
	}

	token := func(claims string) string {
		return "h." + base64.RawURLEncoding.EncodeToString([]byte(claims)) + ".s"
	}
	openAI := func(workspace, user string) opencode.Credential {
		c := subscription("openai", token(`{"https://api.openai.com/auth":{"chatgpt_user_id":"`+user+`"}}`))
		c.Metadata = map[string]any{"accountID": workspace}
		return c
	}
	if a := identify(openAI("w1", "u1")); a == "" || a == identify(openAI("w2", "u1")) || a == identify(openAI("w1", "u2")) {
		t.Error("OpenAI identity must depend on both workspace and user")
	}
	if identify(openAI("w1", "")) != "" {
		t.Error("an account without a user ID must stay unidentified")
	}

	apiKey := opencode.Credential{Integration: "opencode", Kind: api.KindAPIKey, Secret: "shared"}
	goKey := subscription("opencode-go", "shared")
	if identify(apiKey) == identify(goKey) {
		t.Error("a Zen key and a Go key are billed separately even when the key is the same")
	}
}
