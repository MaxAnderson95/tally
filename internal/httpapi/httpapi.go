// Package httpapi serves the Tally REST API and the web app.
package httpapi

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"net/http"
	"path"
	"reflect"
	"strings"
	"time"

	"github.com/coder/websocket"

	"github.com/MaxAnderson95/tally/api"
	"github.com/MaxAnderson95/tally/internal/access"
	"github.com/MaxAnderson95/tally/internal/fleet"
)

const (
	heartbeat  = 25 * time.Second
	maxBody    = 1 << 20
	cookieName = "tally_session"
	cookieAge  = 400 * 24 * time.Hour // the longest browsers allow
)

type server struct {
	fleet   *fleet.Fleet
	access  *access.Store
	machine api.Machine
}

// New returns the server's handler and gives the fleet its machine routes.
// Every API route needs a token or session, including from this machine,
// because a tunnel's local end also connects from loopback.
func New(f *fleet.Fleet, clients *access.Store, machine api.Machine, web fs.FS) http.Handler {
	s := &server{f, clients, machine}
	f.Machine = s.machineRoutes()

	private := http.NewServeMux()
	private.HandleFunc("GET /api/v2/state", s.state)
	private.HandleFunc("POST /api/v2/refresh", func(w http.ResponseWriter, r *http.Request) {
		// A client that stops waiting should not cancel reads other clients will see.
		f.Refresh(context.WithoutCancel(r.Context()))
		s.state(w, r)
	})
	private.HandleFunc("GET /api/v2/events", s.events)
	private.HandleFunc("GET /api/v2/openapi.yaml", func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/yaml")
		_, _ = w.Write(api.OpenAPI)
	})
	private.HandleFunc("/api/v2/machines/{machineId}/", s.onMachine)
	private.HandleFunc("PUT /api/v2/pins", change(s, func(_ *http.Request, body api.PinsRequest) error {
		return f.SetPins(body.SubscriptionIDs)
	}))
	private.HandleFunc("PATCH /api/v2/subscriptions/{subscriptionId}", change(s, func(r *http.Request, body api.SubscriptionUpdate) error {
		return f.Update(r.PathValue("subscriptionId"), body)
	}))
	private.HandleFunc("POST /api/v2/links", change(s, func(r *http.Request, body api.LinkRequest) error {
		return f.Link(r.Context(), body)
	}))
	private.HandleFunc("DELETE /api/v2/links/{machineId}", func(w http.ResponseWriter, r *http.Request) {
		if err := f.Unlink(r.Context(), r.PathValue("machineId")); err != nil {
			fail(w, err)
			return
		}
		s.state(w, r)
	})
	private.HandleFunc("GET /api/v2/link", s.link)
	private.HandleFunc("POST /api/v2/pairing-codes", func(w http.ResponseWriter, r *http.Request) {
		body, err := read[api.PairingCodeRequest](r)
		if err != nil {
			fail(w, err)
			return
		}
		answer(w)(clients.NewCode(body.Access))
	})
	private.HandleFunc("GET /api/v2/clients", func(w http.ResponseWriter, _ *http.Request) {
		write(w, http.StatusOK, api.Clients{Clients: clients.Clients()})
	})
	private.HandleFunc("DELETE /api/v2/clients/{clientId}", func(w http.ResponseWriter, r *http.Request) {
		done(w, f.Revoke(r.Context(), r.PathValue("clientId")))
	})
	private.HandleFunc("GET /api/v2/session", func(w http.ResponseWriter, r *http.Request) {
		write(w, http.StatusOK, caller(r))
	})
	private.HandleFunc("DELETE /api/v2/session", func(w http.ResponseWriter, r *http.Request) {
		http.SetCookie(w, sessionCookie(r, "", -1))
		if client := caller(r); client.ID != access.OwnerID {
			done(w, f.Revoke(r.Context(), client.ID))
			return
		}
		w.WriteHeader(http.StatusNoContent)
	})
	private.HandleFunc("/", notFound)

	root := http.NewServeMux()
	root.HandleFunc("GET /healthz", func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(http.StatusNoContent) })
	root.HandleFunc("GET /readyz", func(w http.ResponseWriter, _ *http.Request) {
		if !f.Ready() {
			w.WriteHeader(http.StatusServiceUnavailable)
			return
		}
		w.WriteHeader(http.StatusNoContent)
	})
	root.HandleFunc("POST /api/v2/pair", s.pair)
	root.Handle("/api/", s.authenticate(private))
	root.Handle("/", site(web))
	return root
}

// machineRoutes are the commands and reads that run on the machine they name.
// Changes answer 204, and onMachine turns that into the asking server's State.
func (s *server) machineRoutes() http.Handler {
	const prefix = "/api/v2/machines/{machineId}/"
	f, routes := s.fleet, http.NewServeMux()
	routes.HandleFunc("POST "+prefix+"active", command(func(r *http.Request, body api.SwitchRequest) error {
		return f.Switch(r.Context(), body.LoginID)
	}))
	routes.HandleFunc("PUT "+prefix+"profile", command(func(_ *http.Request, body api.MachineProfile) error {
		return f.SetProfile(body)
	}))
	routes.HandleFunc("PUT "+prefix+"failover/{integration}", command(func(r *http.Request, body api.FailoverSettings) error {
		return f.SetFailover(r.PathValue("integration"), body)
	}))
	routes.HandleFunc("POST "+prefix+"failover/{integration}/wake", func(w http.ResponseWriter, r *http.Request) {
		done(w, f.WakeFailover(r.PathValue("integration")))
	})
	routes.HandleFunc("GET "+prefix+"thread-pins", func(w http.ResponseWriter, r *http.Request) {
		answer(w)(f.ThreadPins(r.Context()))
	})
	routes.HandleFunc("PUT "+prefix+"threads/{threadId}/pins/{integration}", command(func(r *http.Request, body api.ThreadPinRequest) error {
		return f.PinThread(r.Context(), r.PathValue("threadId"), r.PathValue("integration"), body)
	}))
	routes.HandleFunc("DELETE "+prefix+"threads/{threadId}/pins/{integration}", func(w http.ResponseWriter, r *http.Request) {
		done(w, f.UnpinThread(r.Context(), r.PathValue("threadId"), r.PathValue("integration")))
	})
	routes.HandleFunc("POST "+prefix+"observations", command(func(r *http.Request, body api.Observation) error {
		return f.Observe(r.Context(), body)
	}))
	routes.HandleFunc("PUT "+prefix+"subscriptions/{subscriptionId}/warmup", command(func(r *http.Request, body api.WarmupSettings) error {
		return f.SetWarmup(r.Context(), r.PathValue("subscriptionId"), body)
	}))
	routes.HandleFunc("GET "+prefix+"activity", func(w http.ResponseWriter, r *http.Request) {
		answer(w)(f.Activity(r.Context()))
	})
	routes.HandleFunc("GET "+prefix+"subscriptions/{subscriptionId}/models", func(w http.ResponseWriter, r *http.Request) {
		answer(w)(f.Models(r.Context(), r.PathValue("subscriptionId")))
	})
	routes.HandleFunc("GET "+prefix+"subscriptions/{subscriptionId}/reset-credits", func(w http.ResponseWriter, r *http.Request) {
		answer(w)(f.ResetCredits(r.Context(), r.PathValue("subscriptionId")))
	})
	routes.HandleFunc("POST "+prefix+"resets", func(w http.ResponseWriter, r *http.Request) {
		body, err := read[api.ResetRequest](r)
		if err != nil {
			fail(w, err)
			return
		}
		answer(w)(f.UseReset(r.Context(), body))
	})
	routes.HandleFunc("POST "+prefix+"resets/{operationId}/acknowledge", func(w http.ResponseWriter, r *http.Request) {
		answer(w)(f.AcknowledgeReset(r.PathValue("operationId")))
	})
	routes.HandleFunc("/", notFound)
	return routes
}

func (s *server) onMachine(w http.ResponseWriter, r *http.Request) {
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxBody))
	if err != nil {
		fail(w, invalid("The request body is too large."))
		return
	}
	// A browser that goes away must not interrupt a reset or a switch.
	status, result, err := s.fleet.Do(context.WithoutCancel(r.Context()), r.PathValue("machineId"), r.Method, r.URL.EscapedPath(), body)
	switch {
	case err != nil:
		fail(w, err)
	case status == http.StatusNoContent && !strings.HasSuffix(r.URL.Path, "/observations"):
		s.state(w, r)
	default:
		if len(result) > 0 {
			w.Header().Set("Content-Type", "application/json")
		}
		w.Header().Set("Cache-Control", "no-store")
		w.WriteHeader(status)
		_, _ = w.Write(result)
	}
}

type callerKey struct{}

func caller(r *http.Request) api.Client {
	client, _ := r.Context().Value(callerKey{}).(api.Client)
	return client
}

func token(r *http.Request) (value string, cookie bool) {
	if scheme, given, _ := strings.Cut(r.Header.Get("Authorization"), " "); strings.EqualFold(scheme, "Bearer") {
		return given, false
	}
	if c, err := r.Cookie(cookieName); err == nil {
		return c.Value, true
	}
	return "", false
}

func (s *server) authenticate(next http.Handler) http.Handler {
	sameOrigin := http.NewCrossOriginProtection()
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		value, cookie := token(r)
		client, ok := s.access.Authenticate(value)
		if !ok {
			w.Header().Set("WWW-Authenticate", "Bearer")
			fail(w, &api.Fault{Code: "unauthorized", Message: "Sign in with a pairing code, or send an API token."})
			return
		}
		if cookie && sameOrigin.Check(r) != nil {
			fail(w, &api.Fault{Code: "forbidden", Message: "This request came from another site."})
			return
		}
		// A linked server's token opens its link and ends it. Everything else goes
		// through the link, which stops working as soon as it is removed.
		if client.MachineID != nil && (r.Method != http.MethodGet || r.URL.Path != "/api/v2/link") &&
			(r.Method != http.MethodDelete || r.URL.Path != "/api/v2/clients/"+client.ID) {
			fail(w, &api.Fault{Code: "forbidden", Message: "A linked server can only use its link."})
			return
		}
		private := r.URL.Path == "/api/v2/clients" || r.URL.Path == "/api/v2/link"
		signOut := r.Method == http.MethodDelete && r.URL.Path == "/api/v2/session"
		if client.Access != api.AccessFull && !signOut && (r.Method != http.MethodGet || private) {
			fail(w, &api.Fault{Code: "forbidden", Message: "This client can only read."})
			return
		}
		next.ServeHTTP(w, r.WithContext(context.WithValue(r.Context(), callerKey{}, client)))
	})
}

func (s *server) pair(w http.ResponseWriter, r *http.Request) {
	body, err := read[api.PairRequest](r)
	if err != nil {
		fail(w, err)
		return
	}
	client, secret, err := s.access.Pair(body)
	if err != nil {
		fail(w, err)
		return
	}
	if body.MachineID != "" {
		if err := s.fleet.Accept(body.MachineID, client.Name); err != nil {
			_, _ = s.access.Revoke(func(c api.Client) bool { return c.ID == client.ID })
			fail(w, err)
			return
		}
	}
	result := api.PairResponse{ClientID: client.ID, Access: client.Access, MachineID: s.machine.ID, MachineName: s.fleet.Name()}
	if body.Cookie {
		http.SetCookie(w, sessionCookie(r, secret, int(cookieAge.Seconds())))
	} else {
		result.Token = &secret
	}
	write(w, http.StatusOK, result)
}

func sessionCookie(r *http.Request, value string, age int) *http.Cookie {
	// A blind tunnel adds no X-Forwarded-Proto, but the browser names its origin.
	secure := r.TLS != nil || r.Header.Get("X-Forwarded-Proto") == "https" || strings.HasPrefix(r.Header.Get("Origin"), "https://")
	return &http.Cookie{Name: cookieName, Value: value, Path: "/", MaxAge: age, HttpOnly: true, SameSite: http.SameSiteStrictMode, Secure: secure}
}

func (s *server) link(w http.ResponseWriter, r *http.Request) {
	client := caller(r)
	if client.MachineID == nil {
		fail(w, &api.Fault{Code: "forbidden", Message: "Only a linked Tally server can open this connection."})
		return
	}
	conn, err := websocket.Accept(w, r, &websocket.AcceptOptions{CompressionMode: websocket.CompressionContextTakeover})
	if err != nil {
		return // Accept has answered
	}
	_ = s.fleet.Attach(r.Context(), *client.MachineID, conn)
}

func (s *server) state(w http.ResponseWriter, _ *http.Request) {
	write(w, http.StatusOK, s.fleet.Snapshot())
}

// events sends the whole state at once and again after every change, so a
// client that reconnects needs no catch-up.
func (s *server) events(w http.ResponseWriter, r *http.Request) {
	changes, stop := s.fleet.Watch()
	defer stop()
	w.Header().Set("Content-Type", "text/event-stream")
	w.Header().Set("Cache-Control", "no-store")
	stream := http.NewResponseController(w)
	ticker := time.NewTicker(heartbeat)
	defer ticker.Stop()
	secret, _ := token(r)
	send := func() error {
		if _, ok := s.access.Authenticate(secret); !ok {
			return errors.New("revoked")
		}
		data, err := json.Marshal(s.fleet.Snapshot())
		if err != nil {
			return err
		}
		if _, err := fmt.Fprintf(w, "event: state\ndata: %s\n\n", data); err != nil {
			return err
		}
		return stream.Flush()
	}
	if send() != nil {
		return
	}
	for {
		select {
		case <-r.Context().Done():
			return
		case <-changes:
		case <-ticker.C: // also keeps the connection open
		}
		if send() != nil {
			return
		}
	}
}

// site serves the web app. Paths without a file are the app's own routes.
func site(files fs.FS) http.Handler {
	server := http.FileServerFS(files)
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		header := w.Header()
		header.Set("Content-Security-Policy", "default-src 'self'; img-src 'self' data:; style-src 'self' 'unsafe-inline'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'")
		header.Set("X-Content-Type-Options", "nosniff")
		header.Set("Referrer-Policy", "no-referrer")
		header.Set("Cache-Control", "no-cache")
		name := strings.TrimPrefix(path.Clean(r.URL.Path), "/")
		if strings.HasPrefix(name, "assets/") {
			header.Set("Cache-Control", "public, max-age=31536000, immutable")
		}
		if name != "" {
			if info, err := fs.Stat(files, name); err != nil || info.IsDir() {
				if path.Ext(name) != "" {
					header.Set("Cache-Control", "no-cache")
					http.NotFound(w, r)
					return
				}
				r.URL.Path = "/"
			}
		}
		server.ServeHTTP(w, r)
	})
}

func read[T any](r *http.Request) (body T, err error) {
	data, err := io.ReadAll(io.LimitReader(r.Body, maxBody))
	if err != nil {
		return body, invalid("The request body could not be read.")
	}
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&body); err != nil {
		return body, invalid("The request body is not valid: " + strings.TrimPrefix(err.Error(), "json: ") + ".")
	}
	if field := missing(reflect.TypeFor[T](), data); field != "" {
		return body, invalid("The request body needs " + field + ".")
	}
	return body, nil
}

// missing names a required field that data leaves out, because a missing list
// or switch would otherwise clear what it sets. A field is optional when its
// tag has omitempty, and may be null when it is a pointer.
func missing(t reflect.Type, data json.RawMessage) string {
	switch t.Kind() {
	case reflect.Slice:
		var items []json.RawMessage
		_ = json.Unmarshal(data, &items) // read has decoded it already
		for _, item := range items {
			if field := missing(t.Elem(), item); field != "" {
				return field
			}
		}
	case reflect.Struct:
		var given map[string]json.RawMessage
		_ = json.Unmarshal(data, &given)
		for field := range t.Fields() {
			name, option, _ := strings.Cut(field.Tag.Get("json"), ",")
			value, ok := given[name]
			switch {
			case option == "omitempty" || ok && field.Type.Kind() == reflect.Pointer:
			case !ok || string(value) == "null":
				return name
			default:
				if inner := missing(field.Type, value); inner != "" {
					return inner
				}
			}
		}
	}
	return ""
}

func invalid(message string) error { return &api.Fault{Code: "invalid_request", Message: message} }

// command handles a change that answers 204.
func command[T any](run func(*http.Request, T) error) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		body, err := read[T](r)
		if err == nil {
			err = run(r, body)
		}
		done(w, err)
	}
}

// change handles a change that answers with the new State.
func change[T any](s *server, run func(*http.Request, T) error) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		body, err := read[T](r)
		if err == nil {
			err = run(r, body)
		}
		if err != nil {
			fail(w, err)
			return
		}
		s.state(w, r)
	}
}

func done(w http.ResponseWriter, err error) {
	if err != nil {
		fail(w, err)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func answer(w http.ResponseWriter) func(body any, err error) {
	return func(body any, err error) {
		if err != nil {
			fail(w, err)
			return
		}
		write(w, http.StatusOK, body)
	}
}

func write(w http.ResponseWriter, status int, body any) {
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(body)
}

func notFound(w http.ResponseWriter, _ *http.Request) {
	fail(w, &api.Fault{Code: "not_found", Message: "There is no such route."})
}

var statuses = map[string]int{
	"unauthorized":         http.StatusUnauthorized,
	"code_invalid":         http.StatusForbidden,
	"code_read_only":       http.StatusForbidden,
	"forbidden":            http.StatusForbidden,
	"not_found":            http.StatusNotFound,
	"thread_not_found":     http.StatusNotFound,
	"invalid_request":      http.StatusBadRequest,
	"already_linked":       http.StatusConflict,
	"reset_blocked":        http.StatusConflict,
	"reset_conflict":       http.StatusConflict,
	"credentials_expired":  http.StatusConflict,
	"machine_offline":      http.StatusServiceUnavailable,
	"opencode_not_running": http.StatusServiceUnavailable,
	"not_saved":            http.StatusInternalServerError,
}

func fail(w http.ResponseWriter, err error) {
	var fault *api.Fault
	if !errors.As(err, &fault) {
		fault = &api.Fault{Code: "internal", Message: "Tally could not do this. Its log has the reason."}
	}
	status, ok := statuses[fault.Code]
	if !ok {
		status = http.StatusBadGateway
	}
	if fault.Code == "internal" {
		status = http.StatusInternalServerError
	}
	write(w, status, api.ErrorResponse{Error: *fault})
}
