package httpapi_test

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"testing/fstest"
	"time"

	"github.com/getkin/kin-openapi/openapi3"
	"github.com/getkin/kin-openapi/openapi3filter"
	"github.com/getkin/kin-openapi/routers/gorillamux"

	"github.com/MaxAnderson95/tally/api"
	"github.com/MaxAnderson95/tally/internal/access"
	"github.com/MaxAnderson95/tally/internal/fleet"
	"github.com/MaxAnderson95/tally/internal/httpapi"
	"github.com/MaxAnderson95/tally/internal/testkit"
)

const token = "test-token-0123456789"

func serve(t *testing.T) (_ *httptest.Server, _ *testkit.Database, run func()) {
	var started atomic.Bool
	db, providers := testkit.NewDatabase(t), testkit.NewProviders()
	providers.Respond("opencode.ai/zen/go/v1/usage", `{"usage":{"rolling":{"percent":40,"resetsAt":"2099-01-01T00:00:00Z"},"monthly":{}}}`)
	db.Add("c1", "opencode-go", "Go", true, map[string]any{"type": "key", "key": "secret-value"})
	db.Add("c2", "anthropic", "API", true, map[string]any{"type": "key", "key": "secret-value-2"})
	db.Add("c3", "xai", "Signed out", true, map[string]any{"type": "oauth", "methodID": "device", "access": "", "refresh": "", "expires": 0})
	dir := t.TempDir()
	db.Thread("ses_1", "", "Thread", "")
	service := db.Service(filepath.Join(dir, "service.json"))
	t.Cleanup(service.Close)
	providers.Respond("models.dev/api.json", `{}`)
	clients, err := access.Open(filepath.Join(dir, "clients.json"), token, time.Now)
	if err != nil {
		t.Fatal(err)
	}
	machine := api.Machine{ID: "machine_1", Name: "one", OS: "linux", Version: "test"}
	ctx, cancel := context.WithCancel(context.Background())
	f, err := fleet.New(ctx, fleet.Config{Machine: machine, StateDir: dir, Database: db.Path, Service: filepath.Join(dir, "service.json"),
		HTTP: &http.Client{Transport: providers}, Access: clients, Log: slog.New(slog.DiscardHandler), Now: time.Now})
	if err != nil {
		t.Fatal(err)
	}
	site := fstest.MapFS{"index.html": {Data: []byte("app")}, "assets/a.js": {Data: []byte("js")}}
	server := httptest.NewServer(httpapi.New(f, clients, machine, site))
	done := make(chan struct{})
	t.Cleanup(func() {
		cancel()
		if started.Load() {
			<-done
		}
		server.CloseClientConnections()
		server.Close()
	})
	run = func() {
		started.Store(true)
		go func() {
			defer close(done)
			f.Run()
		}()
	}
	return server, db, run
}

func request(t *testing.T, method, url, bearer, body string) (*http.Request, *http.Response, []byte) {
	t.Helper()
	req, err := http.NewRequestWithContext(t.Context(), method, url, strings.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	if bearer != "" {
		req.Header.Set("Authorization", "Bearer "+bearer)
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	answer, err := io.ReadAll(resp.Body)
	if err != nil {
		t.Fatal(err)
	}
	return req, resp, answer
}

func TestResponsesMatchTheOpenAPIDocument(t *testing.T) {
	server, _, _ := serve(t)
	doc, err := openapi3.NewLoader().LoadFromData(api.OpenAPI)
	if err != nil {
		t.Fatal(err)
	}
	if err := doc.Validate(t.Context()); err != nil {
		t.Fatal(err)
	}
	doc.Servers = openapi3.Servers{{URL: server.URL}}
	router, err := gorillamux.NewRouter(doc)
	if err != nil {
		t.Fatal(err)
	}
	const machine = "/api/v2/machines/machine_1"
	for _, call := range []struct {
		method, path, bearer, body string
		status                     int
	}{
		{"GET", "/healthz", "", "", 204},
		{"GET", "/readyz", "", "", 503},
		{"GET", "/api/v2/state", "", "", 401},
		{"GET", "/api/v2/state", "wrong", "", 401},
		{"POST", "/api/v2/refresh", "", "", 401},
		{"GET", "/api/v2/events", "", "", 401},
		{"POST", "/api/v2/refresh", token, "", 200},
		{"GET", "/api/v2/state", token, "", 200},
		{"GET", "/readyz", "", "", 204},
		{"GET", machine + "/activity", token, "", 200},
		{"POST", machine + "/active", token, `{"loginId":"c2"}`, 200},
		{"POST", machine + "/active", token, `{"loginId":"nope"}`, 404},
		{"POST", machine + "/active", token, `{"wrong":1}`, 400},
		{"PUT", machine + "/profile", token, `{"name":"Desk","icon":"mini"}`, 200},
		{"PUT", machine + "/profile", token, `{"name":"Desk","icon":"toaster"}`, 400},
		{"PUT", machine + "/profile", token, `{"icon":"mini"}`, 400},
		{"PUT", machine + "/failover/opencode-go", token, `{"enabled":true,"thresholdPercent":2,"loginIds":["c1"]}`, 200},
		{"PUT", machine + "/failover/opencode-go", token, `{"enabled":true,"thresholdPercent":2,"loginIds":["c2"]}`, 400},
		{"POST", machine + "/failover/opencode-go/wake", token, "", 200},
		{"POST", machine + "/observations", token, `{"loginId":"c1","windows":[{"id":"rolling","usedPercent":41,"resetsAt":null}]}`, 204},
		{"PUT", machine + "/threads/ses_1/pins/opencode-go", token, `{"loginId":"c1","backupLoginIds":[]}`, 200},
		{"PUT", machine + "/threads/ses_2/pins/opencode-go", token, `{"loginId":"c1","backupLoginIds":[]}`, 404},
		{"PUT", machine + "/threads/ses_1/pins/opencode-go", token, `{"loginId":"c1"}`, 400},
		{"GET", machine + "/thread-pins", token, "", 200},
		{"DELETE", machine + "/threads/ses_1/pins/opencode-go", token, "", 200},
		{"POST", "/api/v2/machines/other/active", token, `{"loginId":"c2"}`, 404},
		{"PUT", "/api/v2/pins", token, `{"subscriptionIds":[]}`, 200},
		{"PUT", "/api/v2/pins", token, `{}`, 400},
		{"PUT", "/api/v2/pins", token, `{"subscriptionIds":null}`, 400},
		{"PUT", machine + "/failover/opencode-go", token, `{"enabled":false}`, 400},
		{"POST", machine + "/observations", token, `{"loginId":"c1","windows":[{"id":"rolling","resetsAt":null}]}`, 400},
		{"POST", "/api/v2/pairing-codes", token, `{"access":"read"}`, 200},
		{"GET", "/api/v2/clients", token, "", 200},
		{"GET", "/api/v2/session", token, "", 200},
		{"POST", "/api/v2/pair", "", `{"code":"AAAA-AAAA","name":"x"}`, 403},
	} {
		req, resp, body := request(t, call.method, server.URL+call.path, call.bearer, call.body)
		if resp.StatusCode != call.status {
			t.Errorf("%s %s = %d, want %d", call.method, call.path, resp.StatusCode, call.status)
		}
		route, params, err := router.FindRoute(req)
		if err != nil {
			t.Fatal(err)
		}
		input := &openapi3filter.ResponseValidationInput{
			RequestValidationInput: &openapi3filter.RequestValidationInput{Request: req, Route: route, PathParams: params},
			Status:                 resp.StatusCode, Header: resp.Header, Body: io.NopCloser(bytes.NewReader(body)),
		}
		if err := openapi3filter.ValidateResponse(context.Background(), input); err != nil {
			t.Errorf("%s %s does not match openapi.yaml: %v", call.method, call.path, err)
		}
		if bytes.Contains(body, []byte("secret-value")) {
			t.Errorf("%s %s returned a credential", call.method, call.path)
		}
	}
}

func TestEventsSendStateAtOnceAndAfterChanges(t *testing.T) {
	server, db, run := serve(t)
	run()
	request(t, "POST", server.URL+"/api/v2/refresh", token, "")
	req, _ := http.NewRequestWithContext(t.Context(), "GET", server.URL+"/api/v2/events", nil)
	req.Header.Set("Authorization", "Bearer "+token)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	lines := bufio.NewScanner(resp.Body)
	lines.Buffer(nil, 1<<20)
	next := func() (state api.State) {
		for lines.Scan() {
			if data, ok := strings.CutPrefix(lines.Text(), "data: "); ok {
				if err := json.Unmarshal([]byte(data), &state); err != nil {
					t.Fatal(err)
				}
				return state
			}
		}
		t.Fatal("the stream ended")
		return state
	}
	if n := len(next().Machines[0].Logins); n != 3 {
		t.Fatalf("first event has %d logins, want 3", n)
	}
	db.Exec("DELETE FROM credential WHERE id = 'c2'")
	request(t, "POST", server.URL+"/api/v2/refresh", token, "")
	for len(next().Machines[0].Logins) != 2 { // other changes can come first
	}
}

func TestBrowserSession(t *testing.T) {
	server, _, _ := serve(t)
	_, _, answer := request(t, "POST", server.URL+"/api/v2/pairing-codes", token, `{"access":"read"}`)
	var code api.PairingCode
	if err := json.Unmarshal(answer, &code); err != nil {
		t.Fatal(err)
	}
	_, resp, body := request(t, "POST", server.URL+"/api/v2/pair", "", `{"code":"`+code.Code+`","name":"Browser","cookie":true}`)
	if len(resp.Cookies()) != 1 || !resp.Cookies()[0].HttpOnly || !bytes.Contains(body, []byte(`"token":null`)) {
		t.Fatalf("pairing answered %s with cookies %v", body, resp.Cookies())
	}
	with := func(method, path, site string) int {
		req, _ := http.NewRequestWithContext(t.Context(), method, server.URL+path, strings.NewReader(`{}`))
		req.AddCookie(resp.Cookies()[0])
		req.Header.Set("Sec-Fetch-Site", site)
		answer, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer answer.Body.Close()
		return answer.StatusCode
	}
	for _, test := range []struct {
		method, path, site string
		status             int
	}{
		{"GET", "/api/v2/state", "same-origin", 200},
		{"GET", "/api/v2/session", "same-origin", 200},
		{"PUT", "/api/v2/pins", "same-origin", 403},       // read-only
		{"GET", "/api/v2/clients", "same-origin", 403},    // read-only
		{"DELETE", "/api/v2/session", "cross-site", 403},  // another site
		{"DELETE", "/api/v2/session", "same-origin", 204}, // signs out
		{"GET", "/api/v2/state", "same-origin", 401},
	} {
		if got := with(test.method, test.path, test.site); got != test.status {
			t.Errorf("%s %s from %s = %d, want %d", test.method, test.path, test.site, got, test.status)
		}
	}
}

func TestLinkedServerCanOnlyUseItsLink(t *testing.T) {
	server, _, _ := serve(t)
	pair := func(fields string) api.PairResponse {
		_, _, answer := request(t, "POST", server.URL+"/api/v2/pairing-codes", token, `{"access":"full"}`)
		var code api.PairingCode
		if err := json.Unmarshal(answer, &code); err != nil {
			t.Fatal(err)
		}
		var paired api.PairResponse
		_, _, answer = request(t, "POST", server.URL+"/api/v2/pair", "", `{"code":"`+code.Code+`","name":"x"`+fields+`}`)
		if err := json.Unmarshal(answer, &paired); err != nil || paired.Token == nil {
			t.Fatalf("pairing answered %s", answer)
		}
		return paired
	}
	phone, linked := pair(""), pair(`,"machineId":"machine_2"`)
	for _, test := range []struct {
		method, path string
		status       int
	}{
		{"GET", "/api/v2/state", 403},
		{"POST", "/api/v2/pairing-codes", 403},
		{"DELETE", "/api/v2/clients/" + phone.ClientID, 403},
		{"GET", "/api/v2/link", 426}, // allowed, but this is no WebSocket
		{"DELETE", "/api/v2/clients/" + linked.ClientID, 204},
	} {
		if _, resp, _ := request(t, test.method, server.URL+test.path, *linked.Token, `{"access":"full"}`); resp.StatusCode != test.status {
			t.Errorf("%s %s = %d, want %d", test.method, test.path, resp.StatusCode, test.status)
		}
	}
}

func TestSite(t *testing.T) {
	server, _, _ := serve(t)
	for path, want := range map[string]string{"/": "200 app", "/settings": "200 app", "/assets/a.js": "200 js", "/assets/old.js": "404 404 page not found\n"} {
		_, resp, body := request(t, "GET", server.URL+path, "", "")
		if got := fmt.Sprintf("%d %s", resp.StatusCode, body); got != want {
			t.Errorf("%s = %q, want %q", path, got, want)
		}
	}
}
