// Package testkit provides the two outside systems Tally's tests replace: an
// OpenCode database and the providers' HTTP endpoints.
package testkit

import (
	"database/sql"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	_ "modernc.org/sqlite"
)

// Database is an OpenCode database that a test or the demo can edit. Its
// methods panic on errors, which only a broken caller can cause.
type Database struct {
	Path string
	db   *sql.DB
	rows int
}

func NewDatabase(t *testing.T) *Database {
	t.Helper()
	d := OpenDatabase(filepath.Join(t.TempDir(), "open code?.db"))
	t.Cleanup(func() { _ = d.db.Close() })
	return d
}

func OpenDatabase(path string) *Database {
	db, err := sql.Open("sqlite", "file:"+strings.NewReplacer(" ", "%20", "?", "%3f").Replace(path)+"?_pragma=busy_timeout(5000)")
	if err != nil {
		panic(err)
	}
	d := &Database{Path: path, db: db}
	// The columns Tally reads, as OpenCode 2.6.7 creates them.
	d.Exec("CREATE TABLE credential (id text PRIMARY KEY, integration_id text, label text NOT NULL, value text NOT NULL, connector_id text, method_id text, active integer, time_created integer NOT NULL, time_updated integer NOT NULL)")
	d.Exec("CREATE TABLE session_v2 (id text PRIMARY KEY, parent_id text, fork_session_id text, fork_boundary text, title text, metadata text, time_created integer NOT NULL, time_updated integer NOT NULL, time_archived integer)")
	d.Exec("CREATE TABLE session_message (id text PRIMARY KEY, session_id text NOT NULL, type text NOT NULL, seq integer NOT NULL, time_created integer NOT NULL, data text NOT NULL)")
	return d
}

func (d *Database) Exec(query string, args ...any) {
	if _, err := d.db.Exec(query, args...); err != nil {
		panic(err)
	}
}

// Add stores a credential. Later calls are newer.
func (d *Database) Add(id, integration, label string, active bool, value map[string]any) {
	data, err := json.Marshal(value)
	if err != nil {
		panic(err)
	}
	d.rows++
	d.Exec("INSERT INTO credential VALUES (?, ?, ?, ?, NULL, NULL, ?, ?, ?)", id, integration, label, string(data), active, d.rows, d.rows)
}

// Thread stores a session, with its metadata as JSON. A subagent has a parent.
func (d *Database) Thread(id, parent, title, metadata string) {
	d.rows++
	d.Exec("INSERT INTO session_v2 (id, parent_id, title, metadata, time_created, time_updated) VALUES (?1, nullif(?2, ''), ?3, ?4, ?5, ?5)", id, parent, title, metadata, d.rows)
}

// Metadata returns a session's metadata as stored.
func (d *Database) Metadata(session string) string {
	var value sql.NullString
	if err := d.db.QueryRow("SELECT metadata FROM session_v2 WHERE id = ?", session).Scan(&value); err != nil {
		panic(err)
	}
	return value.String
}

// Message records one model request in a session, creating the session.
func (d *Database) Message(session, id string, at time.Time, provider, model, tokens string) {
	d.rows++
	d.Exec("INSERT OR IGNORE INTO session_v2 (id, time_created, time_updated) VALUES (?1, ?2, ?2)", session, at.UnixMilli())
	d.Exec("INSERT INTO session_message VALUES (?, ?, 'assistant', ?, ?, ?)", id, session, d.rows, at.UnixMilli(),
		`{"model":{"providerID":"`+provider+`","id":"`+model+`"},"tokens":`+tokens+`}`)
}

// Service answers like OpenCode's background service for this database, and
// writes the file that describes it to path.
func (d *Database) Service(path string) *httptest.Server {
	routes := http.NewServeMux()
	routes.HandleFunc("GET /api/credential", func(w http.ResponseWriter, _ *http.Request) {
		rows, err := d.db.Query("SELECT id FROM credential")
		if err != nil {
			panic(err)
		}
		defer rows.Close()
		data := []map[string]string{}
		for rows.Next() {
			var id string
			if err := rows.Scan(&id); err != nil {
				panic(err)
			}
			data = append(data, map[string]string{"id": id})
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"data": data})
	})
	routes.HandleFunc("POST /api/credential/{id}/activate", func(w http.ResponseWriter, r *http.Request) {
		d.Exec("UPDATE credential SET active = (id = ?1) WHERE integration_id = (SELECT integration_id FROM credential WHERE id = ?1)", r.PathValue("id"))
		w.WriteHeader(http.StatusNoContent)
	})
	routes.HandleFunc("GET /api/session/{id}", func(w http.ResponseWriter, r *http.Request) {
		data := map[string]any{"id": r.PathValue("id")}
		if metadata := d.Metadata(r.PathValue("id")); metadata != "" {
			data["metadata"] = json.RawMessage(metadata)
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"data": data})
	})
	routes.HandleFunc("PATCH /api/session/{id}", func(w http.ResponseWriter, r *http.Request) {
		var body struct{ Metadata json.RawMessage }
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
			panic(err)
		}
		d.Exec("UPDATE session_v2 SET metadata = ? WHERE id = ?", string(body.Metadata), r.PathValue("id"))
		w.WriteHeader(http.StatusNoContent)
	})
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if _, password, _ := r.BasicAuth(); password != "opencode-password" {
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		routes.ServeHTTP(w, r)
	}))
	if err := os.WriteFile(path, []byte(`{"url":"`+server.URL+`","password":"opencode-password"}`), 0o600); err != nil {
		panic(err)
	}
	return server
}

// Providers answers provider requests. Keys are "host/path"; a request with no
// answer gets HTTP 404.
type Providers struct {
	mu      sync.Mutex
	answers map[string]func(*http.Request) (int, string)
	counts  map[string]int
}

func NewProviders() *Providers {
	return &Providers{answers: map[string]func(*http.Request) (int, string){}, counts: map[string]int{}}
}

func (p *Providers) Handle(route string, answer func(*http.Request) (int, string)) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.answers[route] = answer
}

func (p *Providers) Respond(route, body string) {
	p.Handle(route, func(*http.Request) (int, string) { return http.StatusOK, body })
}

func (p *Providers) Count(route string) int {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.counts[route]
}

func (p *Providers) RoundTrip(r *http.Request) (*http.Response, error) {
	route := r.URL.Host + r.URL.Path
	p.mu.Lock()
	p.counts[route]++
	answer := p.answers[route]
	p.mu.Unlock()
	status, body := http.StatusNotFound, ""
	if answer != nil {
		status, body = answer(r)
	}
	return &http.Response{StatusCode: status, Header: http.Header{}, Body: io.NopCloser(strings.NewReader(body)), Request: r}, nil
}
