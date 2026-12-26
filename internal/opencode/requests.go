package opencode

import (
	"context"
	"database/sql"
	"encoding/json"
	"time"

	"github.com/MaxAnderson95/tally/api"
)

// Request is one model request OpenCode recorded. Tokens is nil when OpenCode
// did not record its usage.
type Request struct {
	At       time.Time
	Provider string
	Model    string
	Tokens   *api.Tokens
}

// A forked session copies its parent's messages, so copies are left out: by the
// fork point when the parent still exists, and by age when it does not.
const requestsQuery = `
SELECT m.time_created, json_extract(m.data, '$.model.providerID'), json_extract(m.data, '$.model.id'), json_extract(m.data, '$.tokens')
FROM session_message m JOIN session_v2 s ON s.id = m.session_id
WHERE m.type = 'assistant' AND m.time_created >= ? AND m.time_created < ?
  AND (s.fork_session_id IS NULL OR (
    m.time_created >= s.time_created AND NOT EXISTS (
      SELECT 1 FROM session_message b
      WHERE b.session_id = s.fork_session_id AND b.id = json_extract(s.fork_boundary, '$.messageID')
        AND ((json_extract(s.fork_boundary, '$.type') = 'before' AND m.seq < b.seq)
          OR (json_extract(s.fork_boundary, '$.type') = 'through' AND m.seq <= b.seq)))))`

// ReadRequests calls each for every request recorded from start until end. It
// reads no conversation content.
func ReadRequests(ctx context.Context, path string, start, end time.Time, each func(Request)) error {
	db, err := open(path)
	if err != nil {
		return err
	}
	defer db.Close()
	rows, err := db.QueryContext(ctx, requestsQuery, start.UnixMilli(), end.UnixMilli())
	if err != nil {
		return readFault(err, "This OpenCode version records activity in a way Tally does not understand.")
	}
	defer rows.Close()
	for rows.Next() {
		var at int64
		var provider, model, usage sql.NullString
		if err := rows.Scan(&at, &provider, &model, &usage); err != nil {
			return readFault(err, "")
		}
		request := Request{At: time.UnixMilli(at), Provider: provider.String, Model: model.String}
		var tokens struct {
			Input     float64 `json:"input"`
			Output    float64 `json:"output"`
			Reasoning float64 `json:"reasoning"`
			Cache     struct {
				Read  float64 `json:"read"`
				Write float64 `json:"write"`
			} `json:"cache"`
		}
		if usage.Valid && json.Unmarshal([]byte(usage.String), &tokens) == nil {
			request.Tokens = &api.Tokens{Input: tokens.Input, Output: tokens.Output, Reasoning: tokens.Reasoning,
				CacheRead: tokens.Cache.Read, CacheWrite: tokens.Cache.Write}
		}
		each(request)
	}
	if err := rows.Err(); err != nil {
		return readFault(err, "")
	}
	return nil
}
