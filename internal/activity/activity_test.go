package activity_test

import (
	"log/slog"
	"math"
	"net/http"
	"path/filepath"
	"testing"
	"time"

	"github.com/MaxAnderson95/tally/internal/activity"
	"github.com/MaxAnderson95/tally/internal/testkit"
)

func TestActivity(t *testing.T) {
	db, web := testkit.NewDatabase(t), testkit.NewProviders()
	web.Respond("models.dev/api.json", `{"openai":{"models":{"m":{"cost":{"input":1,"output":10,"cache_read":0.1,
		"tiers":[{"input":2,"output":20,"cache_read":0.2,"tier":{"type":"context","size":200000}}]}}}}}`)
	zone, err := time.LoadLocation("America/New_York")
	if err != nil {
		t.Fatal(err)
	}
	now := time.Date(2030, 3, 11, 0, 30, 0, 0, zone) // the day after clocks change
	million := `{"input":1000000,"output":0,"reasoning":100000,"cache":{"read":0,"write":0}}`
	small := `{"input":100000,"output":10000,"reasoning":0,"cache":{"read":0,"write":0}}`
	db.Message("s", "today", now.Add(-time.Minute), "openai", "m", small)
	db.Message("s", "yesterday", now.Add(-time.Hour), "openai", "m", million)
	db.Message("s", "unlisted", now.Add(-time.Hour), "openai", "other", small)
	db.Message("s", "missing", now.Add(-time.Hour), "openai", "m", "null")
	db.Message("s", "ignored", now.Add(-time.Hour), "github-copilot", "m", small)
	db.Message("s", "old", now.AddDate(0, 0, -30), "openai", "m", small)
	db.Message("fork", "copy", now.Add(-2*time.Hour), "openai", "m", small)
	db.Exec("UPDATE session_v2 SET fork_session_id = 's', time_created = ? WHERE id = 'fork'", now.UnixMilli())

	reader := &activity.Reader{Database: db.Path, PricesPath: filepath.Join(t.TempDir(), "prices.json"),
		HTTP: &http.Client{Transport: web}, Log: slog.New(slog.DiscardHandler), Now: func() time.Time { return now }}
	got, err := reader.Read(t.Context())
	if err != nil {
		t.Fatal(err)
	}
	if len(got.Days) != 30 || got.Days[29].Date != "2030-03-11" || got.Days[0].Date != "2030-02-10" || got.Timezone != "America/New_York" {
		t.Fatalf("days %s to %s in %s", got.Days[0].Date, got.Days[len(got.Days)-1].Date, got.Timezone)
	}
	today, yesterday := got.Days[29].Entries, got.Days[28].Entries
	if len(today) != 1 || math.Abs(today[0].EstimatedCost-0.2) > 1e-9 {
		t.Errorf("today = %+v, want $0.20", today)
	}
	// Over 200k tokens the long-context rate applies, and reasoning costs as output.
	if len(yesterday) != 2 || yesterday[0].Requests != 2 || yesterday[0].UnpricedRequests != 1 || math.Abs(yesterday[0].EstimatedCost-4) > 1e-9 {
		t.Errorf("yesterday = %+v, want $4 and one unpriced request", yesterday)
	}
	total := 0
	for _, day := range got.Days {
		for _, e := range day.Entries {
			total += e.Requests
		}
	}
	if total != 4 {
		t.Errorf("counted %d requests, want 4 without the fork's copy, the old one and other providers", total)
	}
}
