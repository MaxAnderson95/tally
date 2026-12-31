package collector

import (
	"log/slog"

	"github.com/MaxAnderson95/tally/internal/store"
)

// loadState returns empty state when the file is missing or damaged, because
// every value in it can be read again from the providers.
func loadState(path string, log *slog.Logger) savedState {
	var state savedState
	if err := store.Read(path, &state); err != nil {
		log.Warn("saved readings ignored", "error", err)
		state = savedState{}
	}
	if state.Identities == nil {
		state.Identities = map[string]identity{}
	}
	if state.Logins == nil {
		state.Logins = map[string]evidence{}
	}
	if state.Readings == nil {
		state.Readings = map[string]reading{}
	}
	return state
}
