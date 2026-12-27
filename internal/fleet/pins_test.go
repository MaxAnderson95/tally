package fleet_test

import (
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/MaxAnderson95/tally/api"
	"github.com/MaxAnderson95/tally/internal/testkit"
)

func pins(t *testing.T, m *machine) map[string][]string {
	t.Helper()
	list, err := m.ThreadPins(t.Context())
	if err != nil {
		t.Fatal(err)
	}
	found := map[string][]string{}
	for _, p := range list.Pins {
		found[p.SessionID] = append(append(p.PreferredLoginIDs, "> "+p.LoginID), p.BackupLoginIDs...)
	}
	return found
}

func TestAThreadIsPinnedByAnyOfItsIDsAndKeepsItsOtherMetadata(t *testing.T) {
	a, b, _ := pair(t)
	a.link(b)
	a.eventually("linked", func(s api.State) bool {
		return len(s.Machines) == 2 && s.Machines[1].Connection == api.ConnectionOnline
	})
	b.db.Thread("ses_1", "", "One", `{"mine":{"big":9007199254740993},"sessionAccount":{"openai":"gpt"}}`)
	b.db.Thread("ses_child", "ses_1", "Subagent", `{"sessionAccount":{"anthropic":"b-only"}}`)
	b.db.Thread("ses_plain", "", "Plain", "")
	userdata := filepath.Join(b.dir, "serve", "userdata")
	if err := os.MkdirAll(userdata, 0o700); err != nil {
		t.Fatal(err)
	}
	t3 := testkit.OpenDatabase(filepath.Join(userdata, "statev2.sqlite"))
	t3.Exec("CREATE TABLE orchestration_v2_projection_provider_threads (thread_id text, provider text, payload_json text)")
	t3.Exec(`INSERT INTO orchestration_v2_projection_provider_threads VALUES ('thread:a%3Ab', 'opencode', '{"nativeThreadRef":{"nativeId":"ses_plain"},"updatedAt":"2026-01-01"}')`)

	last := time.UnixMilli(1_800_000_000_000).UTC()
	b.db.Message("ses_plain", "msg_1", last, "anthropic", "model", "{}")

	const path = "/api/v2/machines/machine_b/"
	pin := func(thread, login string, status int) {
		t.Helper()
		if got, body := a.call("PUT", path+"threads/"+thread+"/pins/anthropic", "owner-token-0123456789", `{"loginId":"`+login+`","backupLoginIds":["b-only","b-shared"]}`); got != status {
			t.Fatalf("pin %s = %d %s", thread, got, body)
		}
	}
	pin("ses_child", "b-shared", 200)
	pin("thread:a%253Ab", "b-only", 200)
	pin("ses_nope", "b-only", 404)
	pin("ses_1", "a-shared", 404)

	status, body := a.call("GET", path+"thread-pins", "owner-token-0123456789", "")
	var list api.ThreadPins
	if err := json.Unmarshal([]byte(body), &list); err != nil || status != 200 {
		t.Fatal(status, body, err)
	}
	if first := list.Pins[0]; first.SessionID != "ses_plain" || !first.ActiveAt.Equal(last) {
		t.Errorf("first pin = %s, last active %s", first.SessionID, first.ActiveAt)
	}
	got := map[string]string{}
	for _, p := range list.Pins {
		if wants := p.SessionID == "ses_plain"; wants != (p.T3ThreadID != nil && *p.T3ThreadID == "thread:a%3Ab") {
			t.Errorf("%s runs in T3 thread %v", p.SessionID, p.T3ThreadID)
		}
		got[p.Title+" "+p.Integration] = strings.Join(append([]string{p.LoginID}, p.BackupLoginIDs...), " ")
	}
	if want := map[string]string{"One anthropic": "b-shared b-only", "One openai": "gpt", "Plain anthropic": "b-only b-shared"}; !reflect.DeepEqual(got, want) {
		t.Errorf("pins = %v, want %v", got, want)
	}
	if status, body := a.call("DELETE", path+"threads/ses_1/pins/anthropic", "owner-token-0123456789", ""); status != 200 {
		t.Fatal(status, body)
	}
	if got := b.db.Metadata("ses_1"); got != `{"mine":{"big":9007199254740993},"sessionAccount":{"openai":"gpt"}}` {
		t.Errorf("metadata = %s", got)
	}
}

func TestPinnedThreadsLeaveAUsedUpAccount(t *testing.T) {
	p := newProviders()
	for name, used := range map[string]string{"paid": "50", "plain": "50", "full": "99", "spare": "20", "main": "10"} {
		p.set(name, used)
	}
	p.bills("paid")
	m := newMachine(t, "a", p)
	for _, name := range []string{"paid", "plain", "full", "spare", "main"} {
		m.oauth(name, name, name == "main")
	}
	thread := func(id, login, backups string) {
		m.db.Thread(id, "", id, `{"sessionAccount":{"anthropic":"`+login+`"},"tallyBackupAccounts":{"anthropic":[`+backups+`]}}`)
	}
	thread("paid-backed", "paid", `"full","spare"`)
	thread("paid-alone", "paid", "")
	thread("plain-backed", "plain", `"gone","spare"`)
	thread("plain-alone", "plain", "")
	thread("other", "spare", "")
	thread("archived", "paid", "")
	m.db.Exec("UPDATE session_v2 SET time_archived = 1 WHERE id = 'archived'")
	m.eventually("read", func(s api.State) bool {
		for _, name := range []string{"paid", "plain", "full", "spare", "main"} {
			if byName(s, name).Usage == nil {
				return false
			}
		}
		return true
	})
	settled := func(want map[string][]string) {
		t.Helper()
		deadline := time.Now().Add(10 * time.Second)
		for got := pins(t, m); !reflect.DeepEqual(got, want); got = pins(t, m) {
			if time.Now().After(deadline) {
				t.Fatalf("pins = %v, want %v", got, want)
			}
			time.Sleep(10 * time.Millisecond)
		}
	}
	observe := func(login string, used float64) {
		t.Helper()
		if err := m.Observe(api.Observation{LoginID: login, Windows: []api.ObservedWindow{{ID: "session", UsedPercent: used}}}); err != nil {
			t.Fatal(err)
		}
	}

	// Nothing moves above the threshold. Without a backup, only an account that
	// bills beyond its plan is left, for the active one.
	observe("plain", 97.9)
	observe("paid", 98)
	settled(map[string][]string{
		"paid-backed":  {"paid", "full", "> spare"},
		"paid-alone":   {"paid", "> "},
		"plain-backed": {"> plain", "gone", "spare"},
		"plain-alone":  {"> plain"},
		"other":        {"> spare"},
		"archived":     {"> paid"},
	})
	observe("plain", 98)
	moved := map[string][]string{
		"paid-backed":  {"paid", "full", "> spare"},
		"paid-alone":   {"paid", "> "},
		"plain-backed": {"plain", "gone", "> spare"},
		"plain-alone":  {"> plain"},
		"other":        {"> spare"},
		"archived":     {"> paid"},
	}
	settled(moved)

	// A reading that wobbles around the threshold is not a reset.
	observe("plain", 97)
	observe("paid", 97)
	time.Sleep(200 * time.Millisecond)
	settled(moved)

	// Every thread returns to the best account of its pin after a reset.
	observe("full", 0)
	observe("plain", 0)
	settled(map[string][]string{
		"paid-backed":  {"paid", "> full", "spare"},
		"paid-alone":   {"paid", "> "},
		"plain-backed": {"> plain", "gone", "spare"},
		"plain-alone":  {"> plain"},
		"other":        {"> spare"},
		"archived":     {"> paid"},
	})
	observe("paid", 0)
	settled(map[string][]string{
		"paid-backed":  {"> paid", "full", "spare"},
		"paid-alone":   {"> paid"},
		"plain-backed": {"> plain", "gone", "spare"},
		"plain-alone":  {"> plain"},
		"other":        {"> spare"},
		"archived":     {"> paid"},
	})
}

func TestAModelsLimitCountsOnlyWherePassingItCostsMoney(t *testing.T) {
	p := newProviders()
	p.sonnet = 98
	for _, name := range []string{"paid", "plain"} {
		p.set(name, "10")
	}
	p.bills("paid")
	m := newMachine(t, "a", p)
	m.oauth("plain", "plain", true)
	m.oauth("paid", "paid", false)
	m.db.Thread("on-paid", "", "", `{"sessionAccount":{"anthropic":"paid"}}`)
	m.db.Thread("on-plain", "", "", `{"sessionAccount":{"anthropic":"plain"},"tallyBackupAccounts":{"anthropic":["paid"]}}`)
	deadline := time.Now().Add(10 * time.Second)
	for want := map[string][]string{"on-paid": {"paid", "> "}, "on-plain": {"> plain", "paid"}}; !reflect.DeepEqual(pins(t, m), want); time.Sleep(10 * time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatalf("pins = %v, want %v", pins(t, m), want)
		}
	}

	// Failover judges the active account the same way.
	if err := m.Switch(t.Context(), "paid"); err != nil {
		t.Fatal(err)
	}
	if err := m.SetFailover("anthropic", api.FailoverSettings{Enabled: true, ThresholdPercent: 2, LoginIDs: []string{"plain"}}); err != nil {
		t.Fatal(err)
	}
	m.eventually("left the paid account", func(s api.State) bool { return active(s, m.id) == "plain" })
}
