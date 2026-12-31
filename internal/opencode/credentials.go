// Package opencode reads the accounts stored in OpenCode's credential database.
// It opens the database read-only; OpenCode owns sign-in, refresh and writes.
package opencode

import (
	"context"
	"database/sql"
	"encoding/json"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"time"

	_ "modernc.org/sqlite"

	"github.com/MaxAnderson95/tally/api"
)

// Credential is one stored sign-in or API key. Secret must never be logged or
// returned to a client.
type Credential struct {
	ID          string
	Integration string
	Label       string
	Active      bool
	Kind        api.Kind
	Secret      string
	Metadata    map[string]any
	// ExpiresAt is zero for API keys and for tokens issued without a lifetime.
	ExpiresAt time.Time
	// SignInEndsAt is when the provider stops renewing the token, however often
	// it is renewed. It is zero when the login does not say.
	SignInEndsAt time.Time
}

// Usable reports whether the stored token can authenticate a request now.
func (c Credential) Usable(now time.Time) bool {
	return c.Secret != "" && (c.ExpiresAt.IsZero() || c.ExpiresAt.After(now))
}

// DefaultPath is the database OpenCode uses in this environment.
func DefaultPath(home string) string {
	file := os.Getenv("OPENCODE_DB")
	if file == "" {
		file = "opencode.db"
	}
	if filepath.IsAbs(file) {
		return file
	}
	root := os.Getenv("XDG_DATA_HOME")
	if root == "" {
		root = filepath.Join(home, ".local", "share")
	}
	return filepath.Join(root, "opencode", file)
}

// OpenCode treats the newest credential as active when no row is marked.
const query = `
SELECT id, integration_id, label, value,
       id = (SELECT c.id FROM credential c WHERE c.integration_id = credential.integration_id
             ORDER BY c.active DESC, c.time_created DESC, c.id DESC LIMIT 1)
FROM credential
WHERE integration_id IN ('anthropic', 'openai', 'opencode', 'opencode-go', 'xai')
ORDER BY time_created, id`

// ReadCredentials returns the supported credentials, oldest first.
func ReadCredentials(ctx context.Context, path string) ([]Credential, error) {
	db, err := open(path)
	if err != nil {
		return nil, err
	}
	defer db.Close()

	rows, err := db.QueryContext(ctx, query)
	if err != nil {
		return nil, readFault(err, "This OpenCode version stores accounts in a way Tally does not understand.")
	}
	defer rows.Close()

	credentials := []Credential{}
	for rows.Next() {
		var c Credential
		var value []byte
		if err := rows.Scan(&c.ID, &c.Integration, &c.Label, &value, &c.Active); err != nil {
			return nil, readFault(err, "")
		}
		supported, err := c.decode(value)
		if err != nil {
			return nil, &api.Fault{Code: "opencode_incompatible", Message: "Tally cannot read the OpenCode account " + c.Label + "."}
		}
		if supported {
			credentials = append(credentials, c)
		}
	}
	if err := rows.Err(); err != nil {
		return nil, readFault(err, "")
	}
	return credentials, nil
}

func open(path string) (*sql.DB, error) {
	if _, err := os.Stat(path); err != nil {
		return nil, &api.Fault{Code: "opencode_unavailable", Message: "There is no OpenCode database at " + path + "."}
	}
	dsn := url.URL{Scheme: "file", Opaque: (&url.URL{Path: path}).EscapedPath(), RawQuery: "mode=ro&_pragma=busy_timeout(1000)"}
	return sql.Open("sqlite", dsn.String())
}

// readFault tells a changed schema, described by incompatible, from a database
// that is busy or unreadable.
func readFault(err error, incompatible string) error {
	if incompatible != "" && strings.Contains(err.Error(), "no such") {
		return &api.Fault{Code: "opencode_incompatible", Message: incompatible}
	}
	return &api.Fault{Code: "opencode_unavailable", Message: "OpenCode's database cannot be read right now."}
}

func (c *Credential) decode(data []byte) (supported bool, err error) {
	var value struct {
		Type     string         `json:"type"`
		Key      string         `json:"key"`
		Access   string         `json:"access"`
		Expires  int64          `json:"expires"`
		Metadata map[string]any `json:"metadata"`
	}
	if err := json.Unmarshal(data, &value); err != nil {
		return false, err
	}
	c.Metadata = value.Metadata
	switch value.Type {
	case "key":
		c.Kind, c.Secret = api.KindAPIKey, value.Key
		if c.Integration == "opencode-go" {
			c.Kind = api.KindSubscription
		}
		return value.Key != "", nil
	case "oauth":
		c.Kind, c.Secret = api.KindSubscription, value.Access
		if value.Expires > 0 {
			c.ExpiresAt = time.UnixMilli(value.Expires)
		}
		// The opencode-claude-auth plugin saves this from Anthropic's answer.
		if ends, ok := value.Metadata["refreshExpires"].(float64); ok && ends > 0 {
			c.SignInEndsAt = time.UnixMilli(int64(ends))
		}
		return true, nil
	}
	return false, nil
}
