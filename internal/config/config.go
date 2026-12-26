// Package config holds the settings a Tally server and its command line share.
package config

import (
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"io/fs"
	"net"
	"os"
	"path/filepath"
	"strings"

	"github.com/MaxAnderson95/tally/internal/opencode"
	"github.com/MaxAnderson95/tally/internal/store"
)

const DefaultListen = "127.0.0.1:7484"

type Config struct {
	Listen   string // TALLY_LISTEN
	StateDir string // TALLY_STATE_DIR
	Database string // TALLY_OPENCODE_DB
	Service  string // TALLY_OPENCODE_SERVICE
	T3       string // where T3 Code keeps its databases
	Name     string // TALLY_NAME
	LogFile  string // TALLY_LOG_FILE, empty for standard error
	token    string // TALLY_TOKEN
}

func Load() (Config, error) {
	home, err := os.UserHomeDir()
	if err != nil {
		return Config{}, err
	}
	hostname, _ := os.Hostname()
	state := os.Getenv("XDG_STATE_HOME")
	if state == "" {
		state = filepath.Join(home, ".local", "state")
	}
	c := Config{
		Listen:   env("TALLY_LISTEN", DefaultListen),
		StateDir: env("TALLY_STATE_DIR", filepath.Join(state, "tally")),
		Database: env("TALLY_OPENCODE_DB", opencode.DefaultPath(home)),
		Service:  env("TALLY_OPENCODE_SERVICE", opencode.DefaultServicePath(state)),
		T3:       filepath.Join(home, ".t3"),
		Name:     env("TALLY_NAME", hostname),
		token:    os.Getenv("TALLY_TOKEN"),
	}
	if file := os.Getenv("TALLY_LOG_FILE"); file != "" {
		c.LogFile = file
		if !filepath.IsAbs(file) {
			c.LogFile = filepath.Join(c.StateDir, file)
		}
	}
	if _, _, err := net.SplitHostPort(c.Listen); err != nil {
		return Config{}, fmt.Errorf("TALLY_LISTEN must be host:port, not %q", c.Listen)
	}
	if c.token != "" && len(c.token) < 16 {
		return Config{}, errors.New("TALLY_TOKEN must have at least 16 characters")
	}
	return c, nil
}

func env(name, fallback string) string {
	if value := os.Getenv(name); value != "" {
		return value
	}
	return fallback
}

// Token returns the API token: TALLY_TOKEN, or the one the server saved. With
// create it makes and saves one when neither exists.
func (c Config) Token(create bool) (string, error) {
	if c.token != "" {
		return c.token, nil
	}
	return c.secret("token", create)
}

// MachineID returns the ID this machine keeps across restarts and renames.
func (c Config) MachineID() (string, error) { return c.secret("machine-id", true) }

func (c Config) secret(name string, create bool) (string, error) {
	path := filepath.Join(c.StateDir, name)
	data, err := os.ReadFile(path)
	if value := strings.TrimSpace(string(data)); err == nil && value != "" {
		return value, nil
	}
	if err != nil && !errors.Is(err, fs.ErrNotExist) {
		return "", err
	}
	if !create {
		return "", fmt.Errorf("no token at %s: start the server first or set TALLY_TOKEN", path)
	}
	random := make([]byte, 32)
	if _, err := rand.Read(random); err != nil {
		return "", err
	}
	value := hex.EncodeToString(random)
	if name == "machine-id" {
		value = "machine_" + value[:24]
	}
	return value, store.WriteBytes(path, []byte(value+"\n"))
}
