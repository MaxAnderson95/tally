package opencode

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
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

var unavailable = &api.Fault{Code: "opencode_not_running", Message: "OpenCode's service is not running on this machine. Start OpenCode, then try again."}

// send calls the API of OpenCode's local service. The caller closes the body.
type send func(method string, body any, path ...string) (*http.Response, error)

func connect(ctx context.Context, servicePath string) (send, error) {
	var service struct {
		URL      string `json:"url"`
		Password string `json:"password"`
	}
	data, err := os.ReadFile(servicePath)
	if err != nil || json.Unmarshal(data, &service) != nil {
		return nil, unavailable
	}
	base, err := url.Parse(service.URL)
	if err != nil || base.Scheme != "http" || !loopback(base.Hostname()) {
		return nil, &api.Fault{Code: "opencode_not_local", Message: "OpenCode's service is not a local address, so Tally will not send it a password."}
	}
	client := &http.Client{Timeout: 10 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	return func(method string, body any, path ...string) (*http.Response, error) {
		var content io.Reader
		if body != nil {
			data, err := json.Marshal(body)
			if err != nil {
				return nil, err
			}
			content = bytes.NewReader(data)
		}
		req, err := http.NewRequestWithContext(ctx, method, base.JoinPath(path...).String(), content)
		if err != nil {
			return nil, err
		}
		if body != nil {
			req.Header.Set("Content-Type", "application/json")
		}
		req.SetBasicAuth("opencode", service.Password)
		return client.Do(req)
	}, nil
}

// Activate makes a credential OpenCode's default for its integration, through
// the local service so that running sessions notice.
func Activate(ctx context.Context, servicePath, credentialID string) error {
	send, err := connect(ctx, servicePath)
	if err != nil {
		return err
	}
	resp, err := send(http.MethodGet, nil, "api", "credential")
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
	activated, err := send(http.MethodPost, nil, "api", "credential", credentialID, "activate")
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
