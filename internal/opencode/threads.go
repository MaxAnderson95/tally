package opencode

import (
	"context"
	"database/sql"
	"encoding/json"
	"net/http"
	"path/filepath"
	"slices"
	"time"

	"github.com/MaxAnderson95/tally/api"
)

// The root session's metadata holds a thread's pins. The first key's shape,
// { integration: credential ID }, is shared with the plugins that read it.
const (
	pinsKey    = "sessionAccount"
	backupsKey = "tallyBackupAccounts"
)

// ReadThreadPins returns every thread's pins, most recently active first. A
// session's own update time would not do, because changing a pin sets it. T3
// Code keeps its databases under t3.
func ReadThreadPins(ctx context.Context, path, t3 string) ([]api.ThreadPin, error) {
	db, err := open(path)
	if err != nil {
		return nil, err
	}
	defer db.Close()
	rows, err := db.QueryContext(ctx, `
SELECT s.id, coalesce(s.title, ''), coalesce((SELECT max(m.time_created) FROM session_message m WHERE m.session_id = s.id), s.time_created) AS active, s.time_archived IS NOT NULL, p.key, p.value, json_extract(s.metadata, '$.`+backupsKey+`')
FROM session_v2 s, json_each(s.metadata, '$.`+pinsKey+`') p
WHERE s.parent_id IS NULL AND p.type = 'text'
ORDER BY active DESC, s.id, p.key`)
	if err != nil {
		return nil, readFault(err, "This OpenCode version stores threads in a way Tally does not understand.")
	}
	defer rows.Close()
	pins := []api.ThreadPin{}
	for rows.Next() {
		pin := api.ThreadPin{}
		var active int64
		var saved sql.NullString
		if err := rows.Scan(&pin.SessionID, &pin.Title, &active, &pin.Archived, &pin.Integration, &pin.LoginID, &saved); err != nil {
			return nil, readFault(err, "")
		}
		var backups map[string][]string
		_ = json.Unmarshal([]byte(saved.String), &backups)
		pin.ActiveAt, pin.BackupLoginIDs = time.UnixMilli(active).UTC(), append([]string{}, backups[pin.Integration]...)
		pins = append(pins, pin)
	}
	if err := rows.Err(); err != nil {
		return nil, readFault(err, "")
	}
	if len(pins) == 0 {
		return pins, nil
	}
	threads := map[string]string{}
	for _, run := range t3Runs(ctx, t3) {
		if threads[run.session] == "" {
			threads[run.session] = run.thread
		}
	}
	for i := range pins {
		if thread := threads[pins[i].SessionID]; thread != "" {
			pins[i].T3ThreadID = &thread
		}
	}
	return pins, nil
}

// FindThread returns the root session of a thread, given the ID of any of its
// sessions or of the T3 Code thread that runs it.
func FindThread(ctx context.Context, path, t3, id string) (string, error) {
	missing := &api.Fault{Code: "thread_not_found", Message: "There is no such thread on this machine."}
	db, err := open(path)
	if err != nil {
		return "", err
	}
	defer db.Close()
	sessions := []string{id}
	for _, run := range t3Runs(ctx, t3) {
		if run.thread == id {
			sessions = append(sessions, run.session)
		}
	}
	for _, session := range sessions {
		var root string
		err := db.QueryRowContext(ctx, `
WITH RECURSIVE line(id, parent_id) AS (
  SELECT id, parent_id FROM session_v2 WHERE id = ?
  UNION SELECT s.id, s.parent_id FROM session_v2 s JOIN line ON s.id = line.parent_id)
SELECT id FROM line WHERE parent_id IS NULL`, session).Scan(&root)
		if err == nil {
			return root, nil
		}
		if err != sql.ErrNoRows { //nolint:errorlint // database/sql returns it unwrapped
			return "", readFault(err, "This OpenCode version stores threads in a way Tally does not understand.")
		}
	}
	return "", missing
}

// t3Run is a T3 Code thread's use of an OpenCode session.
type t3Run struct{ thread, session string }

// t3Runs returns the OpenCode sessions that T3 Code's threads have used, newest
// first. T3 Code's tables are its own, so a layout Tally does not know only
// means that its threads are not recognized.
func t3Runs(ctx context.Context, root string) []t3Run {
	if root == "" {
		return nil
	}
	direct, _ := filepath.Glob(filepath.Join(root, "userdata", "statev2.sqlite"))
	nested, _ := filepath.Glob(filepath.Join(root, "*", "userdata", "statev2.sqlite"))
	runs := []t3Run{}
	for _, path := range slices.Concat(direct, nested) {
		db, err := open(path)
		if err != nil {
			continue
		}
		rows, err := db.QueryContext(ctx, `
SELECT thread_id, json_extract(payload_json, '$.nativeThreadRef.nativeId') AS session FROM orchestration_v2_projection_provider_threads
WHERE provider = 'opencode' AND session IS NOT NULL ORDER BY json_extract(payload_json, '$.updatedAt') DESC`)
		if err == nil {
			for rows.Next() {
				var run t3Run
				if rows.Scan(&run.thread, &run.session) == nil {
					runs = append(runs, run)
				}
			}
			_ = rows.Close()
		}
		_ = db.Close()
	}
	return runs
}

// SetThreadPin pins a root session through the local service, so that a running
// thread notices, or unpins it when the pin has no login. With from, it changes
// nothing unless the thread is still pinned to that login.
func SetThreadPin(ctx context.Context, servicePath string, pin api.ThreadPin, from string) error {
	send, err := connect(ctx, servicePath)
	if err != nil {
		return err
	}
	resp, err := send(http.MethodGet, nil, "api", "session", pin.SessionID)
	if err != nil {
		return unavailable
	}
	defer resp.Body.Close()
	var session struct {
		Data struct {
			ID       string         `json:"id"`
			Metadata map[string]any `json:"metadata"`
		} `json:"data"`
	}
	answer := json.NewDecoder(resp.Body)
	answer.UseNumber()
	if resp.StatusCode != http.StatusOK || answer.Decode(&session) != nil || session.Data.ID != pin.SessionID {
		return &api.Fault{Code: "opencode_other_database", Message: "OpenCode's running service does not have this thread. It may be using another database."}
	}
	// An update replaces all of the metadata, so what is not Tally's goes back.
	metadata := session.Data.Metadata
	if metadata == nil {
		metadata = map[string]any{}
	}
	entries := func(key string) map[string]any {
		values, _ := metadata[key].(map[string]any)
		if values == nil {
			values = map[string]any{}
		}
		metadata[key] = values
		return values
	}
	pins, backups := entries(pinsKey), entries(backupsKey)
	if from != "" && pins[pin.Integration] != from {
		return nil
	}
	if pin.LoginID == "" && pins[pin.Integration] == nil && backups[pin.Integration] == nil {
		return nil
	}
	delete(pins, pin.Integration)
	delete(backups, pin.Integration)
	if pin.LoginID != "" {
		pins[pin.Integration] = pin.LoginID
		if len(pin.BackupLoginIDs) > 0 {
			backups[pin.Integration] = pin.BackupLoginIDs
		}
	}
	for key, values := range map[string]map[string]any{pinsKey: pins, backupsKey: backups} {
		if len(values) == 0 {
			delete(metadata, key)
		}
	}
	updated, err := send(http.MethodPatch, map[string]any{"metadata": metadata}, "api", "session", pin.SessionID)
	if err == nil {
		defer updated.Body.Close()
	}
	if err != nil || updated.StatusCode != http.StatusNoContent {
		return &api.Fault{Code: "pin_unconfirmed", Message: "OpenCode did not confirm the pin. Check which account the thread uses before trying again."}
	}
	return nil
}
