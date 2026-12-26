package fleet

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"

	"github.com/MaxAnderson95/tally/api"
)

const (
	refreshPath    = "/api/v2/refresh"
	pingInterval   = 20 * time.Second
	forwardTimeout = 45 * time.Second
	maxMessage     = 16 << 20
	maxRetry       = time.Minute
)

// link is a server this one connects to. The connection carries reports and
// commands both ways, so the other side needs no route back.
type link struct {
	MachineID string `json:"machineId"`
	URL       string `json:"url"`
	Token     string `json:"token"`
	ClientID  string `json:"clientId"`
}

// frame is one message on a link; exactly one field is set.
type frame struct {
	Update   *update   `json:"update,omitempty"`
	Request  *request  `json:"request,omitempty"`
	Response *response `json:"response,omitempty"`
}

type update struct {
	State  api.State `json:"state"`
	Shared shared    `json:"shared"`
}

type request struct {
	ID     uint64          `json:"id"`
	Method string          `json:"method"`
	Path   string          `json:"path"`
	Body   json.RawMessage `json:"body,omitempty"`
}

type response struct {
	ID     uint64          `json:"id"`
	Status int             `json:"status"`
	Body   json.RawMessage `json:"body,omitempty"`
}

// peer is an open connection to a linked machine.
type peer struct {
	conn *websocket.Conn
	wake chan struct{} // asks for a report

	// reporting is held from building a report until it is sent, so reports
	// arrive in the order they were made.
	reporting sync.Mutex
	sent      *update

	mu      sync.Mutex
	next    uint64
	waiting map[uint64]chan response
}

func (p *peer) send(ctx context.Context, f frame) error {
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	return wsjson.Write(ctx, p.conn, f)
}

func offline(name string) error {
	return &api.Fault{Code: "machine_offline", Message: name + " cannot be reached right now, so nothing was changed there."}
}

// Do runs one of a machine's own API routes, here or over its link.
func (f *Fleet) Do(ctx context.Context, machineID, method, path string, body []byte) (int, []byte, error) {
	if machineID != f.cfg.Machine.ID {
		return f.Forward(ctx, machineID, method, path, body)
	}
	req, err := http.NewRequestWithContext(ctx, method, path, bytes.NewReader(body))
	if err != nil {
		return 0, nil, &api.Fault{Code: "invalid_request", Message: "This is not a valid path."}
	}
	w := &recorder{header: http.Header{}, status: http.StatusOK}
	f.Machine.ServeHTTP(w, req)
	return w.status, bytes.TrimSpace(w.body.Bytes()), nil
}

// Forward runs an API request on a linked machine.
func (f *Fleet) Forward(ctx context.Context, machineID, method, path string, body []byte) (int, []byte, error) {
	f.mu.Lock()
	p, known := f.peers[machineID], f.seen[machineID]
	f.mu.Unlock()
	if known == nil {
		return 0, nil, &api.Fault{Code: "not_found", Message: "There is no such machine."}
	}
	if p == nil {
		return 0, nil, offline(known.Machine.Name)
	}
	answer := make(chan response, 1)
	p.mu.Lock()
	p.next++
	id := p.next
	p.waiting[id] = answer
	p.mu.Unlock()
	defer func() {
		p.mu.Lock()
		defer p.mu.Unlock()
		delete(p.waiting, id)
	}()
	ctx, cancel := context.WithTimeout(ctx, forwardTimeout)
	defer cancel()
	lost := &api.Fault{Code: "machine_no_answer", Message: known.Machine.Name + " did not answer. The change may still have happened, so check before trying again."}
	if err := p.send(ctx, frame{Request: &request{ID: id, Method: method, Path: path, Body: body}}); err != nil {
		return 0, nil, lost
	}
	select {
	case r, ok := <-answer:
		if !ok {
			return 0, nil, lost
		}
		return r.Status, r.Body, nil
	case <-ctx.Done():
		return 0, nil, lost
	}
}

// command forwards a change to a machine's own route.
func (f *Fleet) command(ctx context.Context, machineID, method, path string, body any) error {
	data, err := json.Marshal(body)
	if err != nil {
		return err
	}
	status, answer, err := f.Forward(ctx, machineID, method, "/api/v2/machines/"+machineID+path, data)
	if err != nil {
		return err
	}
	if status >= 300 {
		var failure api.ErrorResponse
		if json.Unmarshal(answer, &failure) == nil && failure.Error.Code != "" {
			return &failure.Error
		}
		return &api.Fault{Code: "machine_error", Message: fmt.Sprintf("The other machine answered HTTP %d.", status)}
	}
	return nil
}

// serve answers a request from a linked machine. Only this machine's own
// routes are open to it, so a request can never travel further.
func (f *Fleet) serve(ctx context.Context, p *peer, r request) {
	// A link that drops must not interrupt a reset or a switch.
	ctx = context.WithoutCancel(ctx)
	answer := response{ID: r.ID, Status: http.StatusNotFound}
	switch {
	case r.Method == http.MethodPost && r.Path == refreshPath:
		f.logins.Refresh(ctx)
		answer.Status = http.StatusNoContent
	case strings.HasPrefix(r.Path, "/api/v2/machines/"+f.cfg.Machine.ID+"/"):
		status, body, err := f.Do(ctx, f.cfg.Machine.ID, r.Method, r.Path, r.Body)
		if err != nil {
			status = http.StatusBadRequest
		}
		answer.Status, answer.Body = status, body
	}
	// The new state goes first, so the asking machine answers its client with it.
	_ = f.sendReport(ctx, p)
	_ = p.send(ctx, frame{Response: &answer})
}

type recorder struct {
	header http.Header
	status int
	body   bytes.Buffer
}

func (r *recorder) Header() http.Header         { return r.header }
func (r *recorder) WriteHeader(status int)      { r.status = status }
func (r *recorder) Write(b []byte) (int, error) { return r.body.Write(b) }

func (f *Fleet) report() update {
	state := f.local()
	f.mu.Lock()
	defer f.mu.Unlock()
	return update{state, f.shared.clone()}
}

// sendReport tells a peer about this machine, unless it already knows.
func (f *Fleet) sendReport(ctx context.Context, p *peer) error {
	p.reporting.Lock()
	defer p.reporting.Unlock()
	report := f.report()
	if p.sent != nil && unchanged(report, *p.sent) {
		return nil
	}
	if err := p.send(ctx, frame{Update: &report}); err != nil {
		return err
	}
	p.sent = &report
	return nil
}

func (f *Fleet) broadcast() {
	f.mu.Lock()
	defer f.mu.Unlock()
	for _, p := range f.peers {
		p.report()
	}
}

func (p *peer) report() {
	select {
	case p.wake <- struct{}{}:
	default:
	}
}

// Attach carries a link until it closes. It is called by whichever side opened
// the connection and by the side that accepted it.
func (f *Fleet) Attach(ctx context.Context, machineID string, conn *websocket.Conn) error {
	if !f.work.begin() {
		return conn.CloseNow()
	}
	defer f.work.running.Done()
	conn.SetReadLimit(maxMessage)
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	p := &peer{conn: conn, wake: make(chan struct{}, 1), waiting: map[uint64]chan response{}}
	if err := f.sendReport(ctx, p); err != nil {
		return err
	}
	joined := false
	defer func() {
		_ = conn.CloseNow()
		p.mu.Lock()
		for id, answer := range p.waiting {
			close(answer)
			delete(p.waiting, id)
		}
		p.mu.Unlock()
		f.mu.Lock()
		if joined && f.peers[machineID] == p {
			delete(f.peers, machineID)
			if r := f.seen[machineID]; r != nil {
				now := f.cfg.Now().UTC()
				r.LastSeenAt = &now
			}
			_ = f.save("machines", f.seen)
		}
		f.mu.Unlock()
		f.changed()
	}()
	go func() {
		ticker := time.NewTicker(pingInterval)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-p.wake:
				if f.sendReport(ctx, p) != nil {
					cancel()
					return
				}
			case <-ticker.C:
				ping, done := context.WithTimeout(ctx, 10*time.Second)
				err := conn.Ping(ping)
				done()
				if err != nil {
					cancel()
					return
				}
			}
		}
	}()
	for {
		var message frame
		if err := wsjson.Read(ctx, conn, &message); err != nil {
			return err
		}
		switch {
		case message.Update != nil:
			if err := f.receive(machineID, p, *message.Update, !joined); err != nil {
				return err
			}
			joined = true
		case message.Request != nil:
			// Unlinking closes only connections that have joined, so an earlier
			// request could come from a machine that is no longer linked.
			if !f.joined(machineID, p) {
				return errors.New("a request came before the first report")
			}
			f.work.start(func() { f.serve(ctx, p, *message.Request) })
		case message.Response != nil:
			p.mu.Lock()
			answer := p.waiting[message.Response.ID]
			delete(p.waiting, message.Response.ID)
			p.mu.Unlock()
			if answer != nil {
				answer <- *message.Response
			}
		}
	}
}

func (f *Fleet) joined(machineID string, p *peer) bool {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.peers[machineID] == p
}

// receive stores a linked machine's report. The first one makes it online.
func (f *Fleet) receive(machineID string, p *peer, u update, first bool) error {
	if u.State.SchemaVersion != api.SchemaVersion {
		f.problem(machineID, &api.Fault{Code: "version_mismatch", Message: "The two machines run Tally versions that do not understand each other. Update both."})
		return errors.New("incompatible Tally version")
	}
	if len(u.State.Machines) != 1 || u.State.Machines[0].ID != machineID {
		return errors.New("a linked server reported a different machine")
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	if first {
		dialed := slices.ContainsFunc(f.links, func(l link) bool { return l.MachineID == machineID })
		if f.seen[machineID] == nil && !dialed {
			return errors.New("unlinked while connecting")
		}
		if old := f.peers[machineID]; old != nil {
			go old.conn.CloseNow() //nolint:errcheck // the newer connection replaces it
		}
		f.peers[machineID] = p
		p.report() // something may have changed since the first report was sent
	} else if f.peers[machineID] != p {
		return errors.New("replaced by a newer connection")
	}
	now := f.cfg.Now().UTC()
	f.seen[machineID] = &remote{Machine: u.State.Machines[0], Subscriptions: u.State.Subscriptions, LastSeenAt: &now}
	if f.shared.adopt(u.Shared) {
		_ = f.save("shared", f.shared)
	}
	_ = f.save("machines", f.seen)
	f.changed()
	return nil
}

func (f *Fleet) problem(machineID string, fault *api.Fault) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if r := f.seen[machineID]; r != nil && (r.Problem == nil || *r.Problem != *fault) {
		r.Problem = fault
		f.changed()
	}
}

// dial keeps a link open until it is removed. The caller holds f.mu.
func (f *Fleet) dial(l link) {
	ctx, cancel := context.WithCancel(f.ctx)
	f.dialing[l.MachineID] = cancel
	f.work.start(func() {
		defer cancel()
		wait := time.Second
		for ctx.Err() == nil {
			started := time.Now()
			err := f.connect(ctx, l)
			if ctx.Err() != nil {
				return
			}
			if time.Since(started) > maxRetry {
				wait = time.Second
			}
			f.cfg.Log.Info("link closed", "machine", l.MachineID, "retry", wait, "error", err)
			select {
			case <-ctx.Done():
				return
			case <-time.After(wait):
			}
			wait = min(wait*2, maxRetry)
		}
	})
}

func (f *Fleet) connect(ctx context.Context, l link) error {
	dialing, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	conn, resp, err := websocket.Dial(dialing, l.URL+"/api/v2/link", &websocket.DialOptions{ //nolint:bodyclose // Dial closes it
		HTTPClient:      &http.Client{CheckRedirect: noRedirect},
		HTTPHeader:      http.Header{"Authorization": {"Bearer " + l.Token}},
		CompressionMode: websocket.CompressionContextTakeover,
	})
	if err != nil {
		fault := &api.Fault{Code: "link_unreachable", Message: "Tally cannot connect to " + l.URL + "."}
		if resp != nil && resp.StatusCode == http.StatusUnauthorized {
			fault = &api.Fault{Code: "link_removed", Message: "That machine no longer accepts this link. Remove it, then link again."}
		}
		f.problem(l.MachineID, fault)
		return err
	}
	return f.Attach(ctx, l.MachineID, conn)
}

func noRedirect(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }

// Link pairs with another server and opens the connection.
func (f *Fleet) Link(ctx context.Context, req api.LinkRequest) error {
	base, err := url.Parse(strings.TrimRight(strings.TrimSpace(req.URL), "/"))
	if err != nil || base.Scheme != "http" && base.Scheme != "https" || base.Host == "" || base.User != nil || base.RawQuery != "" || base.Fragment != "" {
		return &api.Fault{Code: "invalid_request", Message: "Enter the other server's address, such as https://tally.example.com."}
	}
	var paired api.PairResponse
	pair := api.PairRequest{Code: req.Code, Name: f.cfg.Machine.Name, MachineID: f.cfg.Machine.ID}
	if err := call(ctx, http.MethodPost, base.String()+"/api/v2/pair", "", pair, &paired); err != nil {
		return err
	}
	if paired.Token == nil || paired.MachineID == "" {
		return &api.Fault{Code: "link_failed", Message: "That address did not answer like a Tally server."}
	}
	l := link{MachineID: paired.MachineID, URL: base.String(), Token: *paired.Token, ClientID: paired.ClientID}
	if err := f.addLink(l, paired.MachineName); err != nil {
		return err
	}
	// The caller shows the new machine next, so give it a moment to report.
	for range 60 {
		f.mu.Lock()
		online := f.peers[l.MachineID] != nil
		f.mu.Unlock()
		if online {
			break
		}
		select {
		case <-ctx.Done():
			return nil
		case <-time.After(50 * time.Millisecond):
		}
	}
	return nil
}

func (f *Fleet) addLink(l link, name string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	old := f.links
	f.links = append(slices.DeleteFunc(slices.Clone(f.links), func(o link) bool { return o.MachineID == l.MachineID }), l)
	if err := f.save("links", f.links); err != nil {
		f.links = old
		return err
	}
	if f.seen[l.MachineID] == nil {
		f.seen[l.MachineID] = placeholder(l.MachineID, name)
	}
	if stop := f.dialing[l.MachineID]; stop != nil {
		stop()
	}
	f.dial(l)
	f.changed()
	return nil
}

// Accept notes a server that paired with this one and will connect to it.
func (f *Fleet) Accept(machineID, name string) error {
	if machineID == f.cfg.Machine.ID {
		return &api.Fault{Code: "invalid_request", Message: "A machine cannot be linked to itself."}
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	if slices.ContainsFunc(f.links, func(l link) bool { return l.MachineID == machineID }) {
		return &api.Fault{Code: "already_linked", Message: "These machines are already linked. Remove the link first to replace it."}
	}
	if f.seen[machineID] == nil {
		f.seen[machineID] = placeholder(machineID, name)
	}
	f.changed()
	return f.save("machines", f.seen)
}

func placeholder(id, name string) *remote {
	return &remote{Machine: api.Machine{ID: id, Name: name, Logins: []api.Login{}, Failover: []api.Failover{}}}
}

// Unlink forgets a machine and, when it can be reached, makes it forget this
// one.
func (f *Fleet) Unlink(ctx context.Context, machineID string) error {
	revoked, err := f.cfg.Access.Revoke(func(c api.Client) bool { return c.MachineID != nil && *c.MachineID == machineID })
	if err != nil {
		return err
	}
	f.mu.Lock()
	i := slices.IndexFunc(f.links, func(l link) bool { return l.MachineID == machineID })
	if i < 0 && len(revoked) == 0 && f.seen[machineID] == nil {
		f.mu.Unlock()
		return &api.Fault{Code: "not_found", Message: "There is no link to that machine."}
	}
	var removed *link
	if i >= 0 {
		removed = &f.links[i]
		links := slices.Delete(slices.Clone(f.links), i, i+1)
		if err := f.save("links", links); err != nil {
			f.mu.Unlock()
			return err
		}
		f.links = links
		f.dialing[machineID]()
		delete(f.dialing, machineID)
	}
	if p := f.peers[machineID]; p != nil {
		go p.conn.CloseNow() //nolint:errcheck // the link is gone either way
		delete(f.peers, machineID)
	}
	delete(f.seen, machineID)
	err = f.save("machines", f.seen)
	f.mu.Unlock()
	f.changed()
	if removed != nil {
		ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
		defer cancel()
		if err := call(ctx, http.MethodDelete, removed.URL+"/api/v2/clients/"+removed.ClientID, removed.Token, nil, nil); err != nil {
			f.cfg.Log.Warn("the other machine still lists this one", "machine", machineID, "error", err)
		}
	}
	return err
}

// Revoke removes a client's token. Revoking a linked server unlinks it.
func (f *Fleet) Revoke(ctx context.Context, clientID string) error {
	for _, c := range f.cfg.Access.Clients() {
		if c.ID == clientID && c.MachineID != nil {
			return f.Unlink(ctx, *c.MachineID)
		}
	}
	removed, err := f.cfg.Access.Revoke(func(c api.Client) bool { return c.ID == clientID })
	if err == nil && len(removed) == 0 {
		return &api.Fault{Code: "not_found", Message: "There is no such client."}
	}
	return err
}

// call sends one request to another server's API.
func call(ctx context.Context, method, url, token string, body, into any) error {
	unreachable := &api.Fault{Code: "link_unreachable", Message: "No Tally server answered at that address."}
	data, err := json.Marshal(body)
	if err != nil {
		return err
	}
	req, err := http.NewRequestWithContext(ctx, method, url, bytes.NewReader(data))
	if err != nil {
		return unreachable
	}
	req.Header.Set("Content-Type", "application/json")
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	resp, err := (&http.Client{Timeout: 15 * time.Second, CheckRedirect: noRedirect}).Do(req)
	if err != nil {
		return unreachable
	}
	defer resp.Body.Close()
	answer, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if err != nil {
		return unreachable
	}
	if resp.StatusCode >= 300 {
		var failure api.ErrorResponse
		if json.Unmarshal(answer, &failure) == nil && failure.Error.Code != "" {
			return &failure.Error
		}
		return unreachable
	}
	if into != nil && json.Unmarshal(answer, into) != nil {
		return unreachable
	}
	return nil
}
