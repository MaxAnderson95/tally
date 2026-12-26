package provider

import (
	"bufio"
	"bytes"
	"context"
	"crypto/rand"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"slices"
	"strings"
	"time"

	"github.com/MaxAnderson95/tally/api"
	"github.com/MaxAnderson95/tally/internal/opencode"
)

var modelBases = map[string]string{
	"anthropic":   "https://api.anthropic.com/v1/",
	"openai":      "https://chatgpt.com/backend-api/codex/",
	"opencode-go": "https://opencode.ai/zen/go/v1/",
	"xai":         "https://api.x.ai/v1/",
}

// The request profile of a Claude subscription, from opencode-claude-auth.
const (
	claudeVersion = "2.1.257"
	claudeBetas   = "claude-code-20250219,oauth-2025-04-20,interleaved-thinking-2025-05-14,thinking-token-count-2026-05-13," +
		"context-management-2025-06-27,prompt-caching-scope-2026-01-05,mid-conversation-system-2026-04-07,advisor-tool-2026-03-01," +
		"fallback-credit-2026-06-01,extended-cache-ttl-2025-04-11"
)

func modelHeaders(c opencode.Credential) map[string]string {
	switch Of(c) {
	case "anthropic":
		return map[string]string{
			"anthropic-version":                         "2023-06-01",
			"anthropic-beta":                            "oauth-2025-04-20,claude-code-20250219",
			"anthropic-dangerous-direct-browser-access": "true",
			"x-app":      "cli",
			"User-Agent": "claude-cli/" + claudeVersion + " (external, sdk-cli)",
		}
	case "openai":
		return map[string]string{"ChatGPT-Account-Id": text(c.Metadata["accountID"]), "originator": "opencode"}
	}
	return nil
}

// Models lists the models a subscription can use.
func (p *Client) Models(ctx context.Context, c opencode.Credential) ([]api.Model, error) {
	path := map[string]string{"openai": "models?client_version=0.0.0", "xai": "language-models"}[Of(c)]
	if path == "" {
		path = "models"
	}
	type entry struct {
		ID         string `json:"id"`
		Slug       string `json:"slug"`
		Display    string `json:"display_name"`
		Name       string `json:"name"`
		Visibility string `json:"visibility"`
	}
	models := []api.Model{}
	for range 20 {
		var page struct {
			Data   []entry `json:"data"`
			Models []entry `json:"models"`
			More   bool    `json:"has_more"`
			Last   string  `json:"last_id"`
		}
		if err := p.get(ctx, names[Of(c)], modelBases[Of(c)]+path, c, modelHeaders(c), &page); err != nil {
			return nil, err
		}
		for _, m := range append(page.Data, page.Models...) {
			id := first(m.ID, m.Slug)
			if id != "" && (m.Visibility == "" || m.Visibility == "list") {
				models = append(models, api.Model{ID: id, Name: first(m.Display, m.Name, id)})
			}
		}
		if Of(c) != "anthropic" || !page.More || page.Last == "" {
			break
		}
		path = "models?after_id=" + url.QueryEscape(page.Last)
	}
	slices.SortFunc(models, func(a, b api.Model) int { return strings.Compare(strings.ToLower(a.Name), strings.ToLower(b.Name)) })
	return models, nil
}

var names = map[string]string{"anthropic": "Anthropic", "openai": "OpenAI", "opencode-go": "OpenCode Go", "opencode": "OpenCode", "xai": "xAI"}

func first(values ...string) string {
	for _, value := range values {
		if value != "" {
			return value
		}
	}
	return ""
}

// WarmUp sends one short message, which starts the subscription's 5-hour
// window. It never sends twice, and returns nil only when the provider
// confirmed a complete answer.
func (p *Client) WarmUp(ctx context.Context, c opencode.Credential, model, prompt string) error {
	provider := Of(c)
	session := strings.ToLower(rand.Text())
	headers := map[string]string{"Content-Type": "application/json"}
	for name, value := range modelHeaders(c) {
		headers[name] = value
	}
	type object = map[string]any
	var path string
	var body object
	// Go serves its OpenAI and xAI models through the Responses API.
	responses := provider == "openai" || provider == "opencode-go" && (strings.HasPrefix(model, "gpt-") || strings.HasPrefix(model, "grok-"))
	switch {
	case provider == "anthropic":
		path = "messages?beta=true"
		body = object{"model": model, "max_tokens": 64, "stream": true,
			"messages": []object{{"role": "user", "content": []object{{"type": "text", "text": prompt}}}},
			"system": []object{
				{"type": "text", "text": "x-anthropic-billing-header: cc_version=" + claudeVersion + ".1a0; cc_entrypoint=sdk-cli;"},
				{"type": "text", "text": "You are a Claude agent, built on Anthropic's Claude Agent SDK."},
			}}
		headers["X-Claude-Code-Session-Id"] = session
		headers["anthropic-beta"] = claudeBetas
	case responses:
		path = "responses"
		body = object{"model": model, "store": false, "stream": true, "instructions": "Answer in one short sentence. Do not use tools.",
			"tool_choice": "auto", "parallel_tool_calls": false, "include": []string{"reasoning.encrypted_content"}, "prompt_cache_key": session,
			"input": []object{{"role": "user", "content": []object{{"type": "input_text", "text": prompt}}}}}
		headers["Accept"] = "text/event-stream"
	default:
		path = "chat/completions"
		body = object{"model": model, "max_tokens": 64, "stream": false, "messages": []object{{"role": "user", "content": prompt}}}
	}
	if provider == "openai" {
		headers["session-id"], headers["x-codex-beta-features"] = session, "remote_compaction_v2"
	}
	if provider == "opencode-go" {
		headers["x-opencode-session"], headers["x-opencode-client"] = session, "tally"
	}

	status, answer, err := p.postOnce(ctx, modelBases[provider]+path, c, headers, body, time.Minute)
	if err != nil {
		return &api.Fault{Code: "warmup_unconfirmed", Message: names[provider] + " did not confirm the warm-up. It will not be sent again until you save it."}
	}
	if status != http.StatusOK {
		return &api.Fault{Code: "warmup_refused", Message: fmt.Sprintf("%s refused the warm-up (HTTP %d). Check the model, then save it again.", names[provider], status)}
	}
	if !answered(answer, provider == "anthropic", responses) {
		return &api.Fault{Code: "warmup_unconfirmed", Message: names[provider] + " did not confirm the warm-up. It will not be sent again until you save it."}
	}
	return nil
}

// answered reports whether a model response ended normally.
func answered(body []byte, messages, responses bool) bool {
	type event struct {
		Type     string `json:"type"`
		Response *struct {
			Status string `json:"status"`
		} `json:"response"`
		Delta struct {
			Stop string `json:"stop_reason"`
		} `json:"delta"`
		Choices []struct {
			Finish string `json:"finish_reason"`
		} `json:"choices"`
	}
	if !messages && !responses {
		var e event
		return json.Unmarshal(body, &e) == nil && len(e.Choices) > 0 && slices.Contains([]string{"stop", "length"}, e.Choices[0].Finish)
	}
	var stopped, ended bool
	lines := bufio.NewScanner(bytes.NewReader(body))
	lines.Buffer(nil, len(body)+1)
	for lines.Scan() {
		data, ok := bytes.CutPrefix(lines.Bytes(), []byte("data:"))
		var e event
		if !ok || json.Unmarshal(data, &e) != nil {
			continue
		}
		switch e.Type {
		case "error", "response.failed", "response.incomplete":
			return false
		case "message_delta":
			stopped = stopped || e.Delta.Stop == "end_turn" || e.Delta.Stop == "max_tokens"
		case "message_stop":
			ended = true
		case "response.completed":
			// Go's converter leaves the status out.
			stopped, ended = true, e.Response != nil && (e.Response.Status == "completed" || e.Response.Status == "")
		}
	}
	return stopped && ended
}

// postOnce sends a request that must not be repeated: a new connection, no
// redirects, and none of the transport's own retries.
func (p *Client) postOnce(ctx context.Context, url string, c opencode.Credential, headers map[string]string, body any, timeout time.Duration) (int, []byte, error) {
	data, err := json.Marshal(body)
	if err != nil {
		return 0, nil, err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, url, bytes.NewReader(data))
	if err != nil {
		return 0, nil, err
	}
	req.GetBody = nil // without it the transport cannot replay the body
	req.Header.Set("Accept", "application/json")
	for name, value := range headers {
		req.Header.Set(name, value)
	}
	req.Header.Set("Authorization", "Bearer "+c.Secret)
	transport := p.HTTP.Transport
	if transport == nil {
		protocols := new(http.Protocols)
		protocols.SetHTTP1(true)
		transport = &http.Transport{Proxy: http.ProxyFromEnvironment, DisableKeepAlives: true, Protocols: protocols}
	}
	client := &http.Client{Transport: transport, Timeout: timeout, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	resp, err := client.Do(req)
	if err != nil {
		return 0, nil, err
	}
	defer resp.Body.Close()
	answer, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	return resp.StatusCode, answer, err
}
