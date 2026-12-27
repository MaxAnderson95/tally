package fleet

import (
	"slices"
	"testing"
	"time"

	"github.com/MaxAnderson95/tally/api"
)

func ptr[T any](v T) *T { return &v }

func TestWarmupSchedule(t *testing.T) {
	now := time.Date(2030, 1, 1, 12, 0, 0, 0, time.Local)
	tenMinutes := func() time.Duration { return 10 * time.Minute }
	reading := func(used float64, resets *time.Time) api.Subscription {
		return api.Subscription{Reading: api.Reading{ObservedAt: &now}, Usage: &api.Usage{Windows: []api.Window{
			{ID: "session", Scope: api.ScopeAccount, DurationSeconds: ptr(window.Seconds()), UsedPercent: &used, ResetsAt: resets}}}}
	}
	at := func(hour, minute int) *time.Time { return ptr(time.Date(2030, 1, 1, hour, minute, 0, 0, time.Local)) }
	for name, test := range map[string]struct {
		warmup warmup
		s      api.Subscription
		send   bool
		next   *time.Time
	}{
		"idle window gets a random moment":        {warmup{}, reading(0, nil), false, at(12, 10)},
		"scheduled moment has come":               {warmup{NextAt: at(11, 59)}, reading(0, nil), true, at(11, 59)},
		"missed moment is not made up":            {warmup{NextAt: at(9, 0)}, reading(0, nil), false, at(12, 10)},
		"used window schedules after its reset":   {warmup{}, reading(30, at(14, 0)), false, at(14, 10)},
		"recent attempt waits five hours":         {warmup{LastAttemptAt: at(10, 0)}, reading(0, nil), false, at(15, 10)},
		"passed reset needs a new reading":        {warmup{}, reading(30, at(11, 0)), false, nil},
		"start time holds it until the evening":   {warmup{WarmupSettings: api.WarmupSettings{StartTime: ptr("18:30")}}, reading(0, nil), false, at(18, 40)},
		"old schedule outside the hours is moved": {warmup{WarmupSettings: api.WarmupSettings{StartTime: ptr("18:30")}, NextAt: at(11, 59)}, reading(0, nil), false, at(18, 40)},
		"no 5-hour window":                        {warmup{NextAt: at(13, 0)}, api.Subscription{Reading: api.Reading{ObservedAt: &now}, Usage: &api.Usage{}}, false, nil},
	} {
		w := test.warmup
		if send := w.prepare(test.s, now, tenMinutes); send != test.send {
			t.Errorf("%s: send = %v (%s)", name, send, w.Message)
		}
		if (w.NextAt == nil) != (test.next == nil) || w.NextAt != nil && !w.NextAt.Equal(*test.next) {
			t.Errorf("%s: next = %v, want %v", name, w.NextAt, test.next)
		}
	}
}

// twoAndAKey is a machine with subscriptions a and b, used this much, and an
// API key.
func twoAndAKey(active string, usedA, usedB float64) api.State {
	sub := func(id string, used float64) api.Subscription {
		return api.Subscription{ID: id, Kind: api.KindSubscription, Usage: &api.Usage{Windows: []api.Window{{Label: "5-hour", Scope: api.ScopeAccount, RemainingPercent: ptr(100 - used)}}}}
	}
	s := api.State{Machines: []api.Machine{{}}, Subscriptions: []api.Subscription{sub("a", usedA), sub("b", usedB), {ID: "key", Kind: api.KindAPIKey}}}
	for _, id := range []string{"a", "b", "key"} {
		s.Machines[0].Logins = append(s.Machines[0].Logins, api.Login{ID: id, SubscriptionID: id, Integration: "anthropic", Active: id == active})
	}
	return s
}

// A thread's pin keeps its order while the thread moves within it.
func TestAPinIsFollowedInOrder(t *testing.T) {
	pin := func(preferred []string, login string, backups ...string) api.ThreadPin {
		return api.ThreadPin{Integration: "anthropic", PreferredLoginIDs: preferred, LoginID: login, BackupLoginIDs: backups}
	}
	for name, test := range map[string]struct {
		usedA, usedB float64
		pin, want    api.ThreadPin
	}{
		"key before a later subscription":    {100, 100, pin(nil, "a", "key", "b"), pin([]string{"a"}, "key", "b")},
		"a later subscription ends the key":  {100, 0, pin([]string{"a"}, "key", "b"), pin([]string{"a", "key"}, "b")},
		"key that is first does not stay":    {100, 100, pin([]string{"key"}, "b", "a"), pin([]string{"b", "a"}, "key")},
		"no return within the margin":        {97, 100, pin([]string{"a"}, "b"), pin([]string{"a"}, "b")},
		"backup subscription before a key":   {0, 100, pin([]string{"key"}, "b", "a"), pin([]string{"key", "b"}, "a")},
		"key again when that is used up":     {100, 100, pin([]string{"a", "key"}, "b"), pin([]string{"a"}, "key", "b")},
		"best account after its reset":       {0, 100, pin([]string{"a", "key"}, "b"), pin(nil, "a", "key", "b")},
		"key a person pinned a thread to":    {0, 0, pin(nil, "key", "a"), pin(nil, "key", "a")},
		"nothing better has allowance":       {97, 50, pin([]string{"a", "key"}, "b"), pin([]string{"a", "key"}, "b")},
		"back from following the active one": {0, 100, pin([]string{"a", "b"}, ""), pin(nil, "a", "b")},
	} {
		got, _, _ := nextPin(twoAndAKey("key", test.usedA, test.usedB), test.pin, 2)
		if !slices.Equal(got.PreferredLoginIDs, test.want.PreferredLoginIDs) || got.LoginID != test.want.LoginID || !slices.Equal(got.BackupLoginIDs, test.want.BackupLoginIDs) {
			t.Errorf("%s: pin = %+v, want %+v", name, got, test.want)
		}
	}
}

func TestFailoverChoosesByListOrder(t *testing.T) {
	state := twoAndAKey
	rule := failover{FailoverSettings: api.FailoverSettings{ThresholdPercent: 2, LoginIDs: []string{"a", "b", "key"}}}
	chose := func(id string) failover {
		automatic := rule
		automatic.Chosen = id
		return automatic
	}
	for name, test := range map[string]struct {
		state   api.State
		rule    failover
		to      string
		problem bool
	}{
		"enough left":                        {state("a", 97.9, 0), rule, "", false},
		"first account with allowance":       {state("a", 98, 0), rule, "b", false},
		"listed key when nothing else has":   {state("a", 100, 100), rule, "key", false},
		"key chosen by failover is left":     {state("key", 0, 0), chose("key"), "a", false},
		"key stays while accounts are full":  {state("key", 100, 100), chose("key"), "", false},
		"key chosen by a person is kept":     {state("key", 0, 0), rule, "", false},
		"key is left for any subscription":   {state("key", 100, 0), chose("key"), "b", false},
		"returns to a better account":        {state("b", 0, 50), chose("b"), "a", false},
		"a wobbling reading is not a reset":  {state("b", 97, 50), chose("b"), "", false},
		"does not go down the list":          {state("a", 50, 0), chose("a"), "", false},
		"account chosen by a person is kept": {state("b", 0, 50), rule, "", false},
		"key that is not listed is not used": {state("a", 100, 100), failover{FailoverSettings: api.FailoverSettings{ThresholdPercent: 2, LoginIDs: []string{"b"}}}, "", true},
	} {
		if _, to, _, problem := decide(test.state, "anthropic", test.rule); to != test.to || (problem != nil) != test.problem {
			t.Errorf("%s: to %q, problem %v", name, to, problem)
		}
	}
}

func TestFailoverReportsWhereItWouldGo(t *testing.T) {
	left := func(percent float64) *api.Usage {
		return &api.Usage{Windows: []api.Window{{Label: "5-hour", Scope: api.ScopeAccount, RemainingPercent: &percent}}}
	}
	next := func(change func(*api.State)) string {
		s := api.State{
			Machines: []api.Machine{{}, {
				Logins: []api.Login{
					{ID: "a", SubscriptionID: "a", Integration: "openai", Active: true},
					{ID: "low", SubscriptionID: "low", Integration: "openai"},
					{ID: "b", SubscriptionID: "b", Integration: "openai"},
				},
				Failover: []api.Failover{{Integration: "openai", FailoverSettings: api.FailoverSettings{Enabled: true, ThresholdPercent: 2, LoginIDs: []string{"a", "low", "b"}}}},
			}},
			Subscriptions: []api.Subscription{
				{ID: "a", Kind: api.KindSubscription, Usage: left(80)},
				{ID: "low", Kind: api.KindSubscription, Usage: left(1)},
				{ID: "b", Kind: api.KindSubscription, Usage: left(60)},
			},
		}
		change(&s)
		setNext(s)
		if id := s.Machines[1].Failover[0].NextLoginID; id != nil {
			return *id
		}
		return ""
	}
	for name, test := range map[string]struct {
		change func(*api.State)
		want   string
	}{
		"before it is needed": {func(*api.State) {}, "b"},
		"off":                 {func(s *api.State) { s.Machines[1].Failover[0].Enabled = false }, ""},
		"nothing left":        {func(s *api.State) { s.Subscriptions[2].Usage = left(0) }, ""},
		"active key":          {func(s *api.State) { s.Subscriptions[0].Kind = api.KindAPIKey }, ""},
	} {
		if got := next(test.change); got != test.want {
			t.Errorf("%s: next = %q, want %q", name, got, test.want)
		}
	}
}

func TestAPeersUnknownColorIsIgnored(t *testing.T) {
	var s shared
	if s.adopt(shared{Colors: map[string]stamped[int]{"a": {Value: 7, At: time.Now()}, "b": {Value: -1, At: time.Now()}}}) || len(s.Colors) != 0 {
		t.Errorf("adopted %v", s.Colors)
	}
}
