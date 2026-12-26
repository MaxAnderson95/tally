// Package access decides who may use a Tally server. The owner's token is made
// with the server; every other client gets its own token by pairing.
package access

import (
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/MaxAnderson95/tally/api"
	"github.com/MaxAnderson95/tally/internal/store"
)

const (
	codeLifetime = 10 * time.Minute
	// maxGuesses wrong codes cancel every open code.
	maxGuesses = 10
	// No 0, O, 1, I or L, because people read codes to each other.
	codeAlphabet = "23456789ABCDEFGHJKMNPQRSTUVWXYZ"
)

// OwnerID is the client ID of the server's own token.
const OwnerID = "owner"

type Store struct {
	path  string
	owner [32]byte
	now   func() time.Time

	mu      sync.Mutex
	clients []record
	codes   map[string]code
	guesses int
}

type record struct {
	api.Client
	TokenHash string `json:"tokenHash"`
}

type code struct {
	access  api.Access
	expires time.Time
}

func Open(path, ownerToken string, now func() time.Time) (*Store, error) {
	s := &Store{path: path, owner: sha256.Sum256([]byte(ownerToken)), now: now, codes: map[string]code{}}
	return s, store.Read(path, &s.clients)
}

// Authenticate returns the client holding token.
func (s *Store) Authenticate(token string) (api.Client, bool) {
	if token == "" {
		return api.Client{}, false
	}
	hash := sha256.Sum256([]byte(token))
	if subtle.ConstantTimeCompare(hash[:], s.owner[:]) == 1 {
		return api.Client{ID: OwnerID, Name: "Owner", Access: api.AccessFull}, true
	}
	want := hex.EncodeToString(hash[:])
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, r := range s.clients {
		if subtle.ConstantTimeCompare([]byte(r.TokenHash), []byte(want)) == 1 {
			return r.Client, true
		}
	}
	return api.Client{}, false
}

func (s *Store) NewCode(access api.Access) (api.PairingCode, error) {
	if access != api.AccessRead && access != api.AccessFull {
		return api.PairingCode{}, &api.Fault{Code: "invalid_request", Message: "access must be read or full."}
	}
	var text strings.Builder
	for i := range 8 {
		if i == 4 {
			text.WriteByte('-')
		}
		text.WriteByte(codeAlphabet[randomBelow(len(codeAlphabet))])
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	expires := s.now().Add(codeLifetime)
	s.codes[text.String()] = code{access, expires}
	s.guesses = 0
	return api.PairingCode{Code: text.String(), ExpiresAt: expires}, nil
}

func randomBelow(n int) int {
	var b [1]byte
	for {
		_, _ = rand.Read(b[:])
		if int(b[0]) < 256/n*n {
			return int(b[0]) % n
		}
	}
}

// Pair spends a code and returns the new client with its token. A server that
// pairs again replaces its earlier client.
func (s *Store) Pair(req api.PairRequest) (api.Client, string, error) {
	name := strings.TrimSpace(req.Name)
	if name == "" || len(name) > 100 {
		return api.Client{}, "", &api.Fault{Code: "invalid_request", Message: "Send a name of up to 100 characters."}
	}
	given := strings.ToUpper(strings.ReplaceAll(strings.TrimSpace(req.Code), "-", ""))
	if len(given) == 8 {
		given = given[:4] + "-" + given[4:]
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	now := s.now()
	found, ok := s.codes[given]
	if !ok || !now.Before(found.expires) {
		if s.guesses++; s.guesses >= maxGuesses {
			clear(s.codes)
		}
		return api.Client{}, "", &api.Fault{Code: "code_invalid", Message: "This code is wrong or has expired. Create a new one."}
	}
	if req.MachineID != "" && found.access != api.AccessFull {
		return api.Client{}, "", &api.Fault{Code: "code_read_only", Message: "Linking machines needs a code with full access."}
	}
	token := "tally_" + strings.ToLower(rand.Text())
	hash := sha256.Sum256([]byte(token))
	paired := now.UTC()
	client := api.Client{ID: "client_" + strings.ToLower(rand.Text())[:16], Name: name, Access: found.access, CreatedAt: &paired}
	clients := slices.Clone(s.clients)
	if req.MachineID != "" {
		client.MachineID = &req.MachineID
		clients = slices.DeleteFunc(clients, func(r record) bool { return r.MachineID != nil && *r.MachineID == req.MachineID })
	}
	clients = append(clients, record{client, hex.EncodeToString(hash[:])})
	if err := store.Write(s.path, clients); err != nil {
		return api.Client{}, "", err
	}
	s.clients = clients
	delete(s.codes, given)
	return client, token, nil
}

func (s *Store) Clients() []api.Client {
	s.mu.Lock()
	defer s.mu.Unlock()
	clients := make([]api.Client, 0, len(s.clients))
	for _, r := range s.clients {
		clients = append(clients, r.Client)
	}
	return clients
}

// Revoke removes the clients that match and returns them.
func (s *Store) Revoke(match func(api.Client) bool) ([]api.Client, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	var kept []record
	var removed []api.Client
	for _, r := range s.clients {
		if match(r.Client) {
			removed = append(removed, r.Client)
		} else {
			kept = append(kept, r)
		}
	}
	if len(removed) == 0 {
		return nil, nil
	}
	if err := store.Write(s.path, kept); err != nil {
		return nil, err
	}
	s.clients = kept
	return removed, nil
}
