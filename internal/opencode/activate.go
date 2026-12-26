package opencode

import (
	"context"
	"encoding/json"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"time"

	"github.com/MaxAnderson95/tally/api"
)

// DefaultServicePath is where OpenCode's background service writes its address.
func DefaultServicePath(stateHome string) string {
	return filepath.Join(stateHome, "opencode", "service.json")
}

// Activate makes a credential OpenCode's default for its integration, through
// the local service so that running sessions notice.
func Activate(ctx context.Context, servicePath, credentialID string) error {
	unavailable := &api.Fault{Code: "opencode_not_running", Message: "OpenCode's service is not running on this machine. Start OpenCode, then switch again."}
	var service struct {
		URL      string `json:"url"`
		Password string `json:"password"`
	}
	data, err := os.ReadFile(servicePath)
	if err != nil || json.Unmarshal(data, &service) != nil {
		return unavailable
	}
	base, err := url.Parse(service.URL)
	if err != nil || base.Scheme != "http" || !loopback(base.Hostname()) {
		return &api.Fault{Code: "opencode_not_local", Message: "OpenCode's service is not a local address, so Tally will not send it a password."}
	}
	client := &http.Client{Timeout: 10 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	send := func(method string, path ...string) (*http.Response, error) {
		req, err := http.NewRequestWithContext(ctx, method, base.JoinPath(path...).String(), nil)
		if err != nil {
			return nil, err
		}
		req.SetBasicAuth("opencode", service.Password)
		return client.Do(req)
	}

	resp, err := send(http.MethodGet, "api", "credential")
	if err != nil {
		return unavailable
	}
	defer resp.Body.Close()
	var list struct {
		Data []struct {
			ID string `json:"id"`
		} `json:"data"`
	}
	if resp.StatusCode != http.StatusOK || json.NewDecoder(resp.Body).Decode(&list) != nil {
		return &api.Fault{Code: "opencode_incompatible", Message: "OpenCode's service did not list its accounts, so nothing was switched."}
	}
	known := false
	for _, entry := range list.Data {
		known = known || entry.ID == credentialID
	}
	if !known {
		return &api.Fault{Code: "opencode_other_database", Message: "OpenCode's running service does not have this account. It may be using another database."}
	}
	activated, err := send(http.MethodPost, "api", "credential", credentialID, "activate")
	if err == nil {
		defer activated.Body.Close()
	}
	if err != nil || activated.StatusCode != http.StatusNoContent {
		return &api.Fault{Code: "switch_unconfirmed", Message: "OpenCode did not confirm the switch. Check which account is active before trying again."}
	}
	return nil
}

func loopback(host string) bool {
	ip := net.ParseIP(host)
	return host == "localhost" || ip != nil && ip.IsLoopback()
}
