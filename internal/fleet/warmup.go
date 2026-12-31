package fleet

import (
	"context"
	"errors"
	"maps"
	"math/rand/v2"
	"net/http"
	"regexp"
	"slices"
	"strconv"
	"time"

	"github.com/MaxAnderson95/tally/api"
)

const (
	window = 5 * time.Hour
	// maxDelay spreads warm-ups, so they do not all start as a window ends.
	maxDelay = 20 * time.Minute
	// readingRoom leaves time for a reading taken after the scheduled moment.
	readingRoom = 3 * time.Minute
)

// warmup is one subscription's schedule on the machine that sends it.
type warmup struct {
	api.WarmupSettings
	NextAt        *time.Time `json:"nextAt"`
	LastAttemptAt *time.Time `json:"lastAttemptAt"`
	Message       string     `json:"message"`
	// Suspended is saved before each send, so a crash or an unclear answer
	// never leads to a second message.
	Suspended bool `json:"suspended"`
	// After is the reset or attempt that NextAt was scheduled for.
	After time.Time `json:"after"`
	// sending is true while a request is open.
	sending bool
}

func (w *warmup) state(machineID string) *api.Warmup {
	return &api.Warmup{WarmupSettings: w.WarmupSettings, MachineID: machineID, NextAt: w.NextAt, LastAttemptAt: w.LastAttemptAt,
		Message: w.Message, NeedsAttention: w.Enabled && w.Suspended && !w.sending}
}

var clock = regexp.MustCompile(`^([01][0-9]|2[0-3]):([0-5][0-9])$`)

// SetWarmup saves a schedule here. Turning warm-ups on stops every other
// machine's schedule; turning them off reaches the machine that sends them.
func (f *Fleet) SetWarmup(ctx context.Context, subscriptionID string, settings api.WarmupSettings) error {
	if settings.StartTime != nil && !clock.MatchString(*settings.StartTime) {
		return &api.Fault{Code: "invalid_request", Message: "startTime must be a time of day such as 08:30."}
	}
	if settings.Enabled && settings.Model == "" {
		return &api.Fault{Code: "invalid_request", Message: "Choose a model for the warm-up."}
	}
	merged, err := find(f.Snapshot(), subscriptionID)
	if err != nil {
		return err
	}
	if merged.Kind == api.KindAPIKey {
		return &api.Fault{Code: "invalid_request", Message: "API keys have no 5-hour window to start."}
	}
	login, err := f.login(subscriptionID)
	if err != nil && login.ID == "" {
		return err
	}
	f.mu.Lock()
	here, elsewhere := f.senders(merged.ID)
	f.mu.Unlock()
	// A machine that is told to stop has its own schedule, so it asks no other.
	if settings.Enabled || !here {
		for machineID, off := range elsewhere {
			off.Enabled = false
			if err := f.command(ctx, machineID, http.MethodPut, "/subscriptions/"+merged.ID+"/warmup", off); err != nil {
				return err
			}
		}
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	next := &warmup{WarmupSettings: settings, Message: "Off", LastAttemptAt: f.lastAttempt(merged.ID)}
	if settings.Enabled {
		next.Message = "Waiting for a usage reading"
	}
	// Accounts marked as the same can each have left a schedule.
	warmups := maps.Clone(f.warmups)
	maps.DeleteFunc(warmups, func(id string, _ *warmup) bool { return f.shared.canonical(id) == f.shared.canonical(merged.ID) })
	warmups[login.SubscriptionID] = next
	if err := f.save("warmups", warmups); err != nil {
		return err
	}
	f.warmups = warmups
	f.changed()
	return nil
}

// senders reports whether this machine sends a subscription's warm-ups, and
// the settings of every other machine that does. The caller holds f.mu.
func (f *Fleet) senders(id string) (here bool, elsewhere map[string]api.WarmupSettings) {
	id = f.shared.canonical(id)
	for other, w := range f.warmups {
		here = here || w.Enabled && f.shared.canonical(other) == id
	}
	elsewhere = map[string]api.WarmupSettings{}
	for machineID, r := range f.seen {
		for _, s := range r.Subscriptions {
			if s.Warmup != nil && s.Warmup.Enabled && f.shared.canonical(s.ID) == id {
				elsewhere[machineID] = s.Warmup.WarmupSettings
			}
		}
	}
	return here, elsewhere
}

// lastAttempt is when any machine last sent a subscription's warm-up. The
// caller holds f.mu.
func (f *Fleet) lastAttempt(id string) (latest *time.Time) {
	id = f.shared.canonical(id)
	consider := func(other string, at *time.Time) {
		if at != nil && (latest == nil || at.After(*latest)) && f.shared.canonical(other) == id {
			latest = at
		}
	}
	for other, w := range f.warmups {
		consider(other, w.LastAttemptAt)
	}
	for _, r := range f.seen {
		for _, s := range r.Subscriptions {
			if s.Warmup != nil {
				consider(s.ID, s.Warmup.LastAttemptAt)
			}
		}
	}
	return latest
}

func (f *Fleet) runWarmups(ctx context.Context) {
	f.mu.Lock()
	idle := len(f.warmups) == 0
	f.mu.Unlock()
	if idle || !f.logins.Ready() {
		return
	}
	state := f.Snapshot()
	now := f.cfg.Now()
	var due []string
	f.mu.Lock()
	before := map[string]warmup{}
	sender := map[string]string{} // the one schedule kept for each merged subscription
	for _, id := range slices.Sorted(maps.Keys(f.warmups)) {
		w := f.warmups[id]
		before[id] = *w
		merged, err := find(state, id)
		if err != nil || !w.Enabled {
			continue
		}
		if sender[merged.ID] != "" {
			w.Enabled, w.NextAt, w.Message = false, nil, "Another schedule sends this subscription's warm-ups"
			continue
		}
		// Two machines can both send after a time apart. The merged state names
		// the same one everywhere once either stops; the larger ID stops.
		if f.sentElsewhere(id) {
			w.Enabled, w.NextAt, w.Message = false, nil, "Another machine sends this subscription's warm-ups"
			continue
		}
		sender[merged.ID] = id
		if w.Suspended {
			continue
		}
		w.LastAttemptAt = f.lastAttempt(id)
		if w.prepare(merged, now, delay) {
			due = append(due, id)
		}
	}
	changed := false
	for id, w := range f.warmups {
		changed = changed || *w != before[id]
	}
	if changed {
		_ = f.save("warmups", f.warmups)
	}
	f.mu.Unlock()
	for _, id := range due {
		f.sendWarmup(ctx, id)
	}
}

// sentElsewhere reports whether a linked machine with a smaller ID also sends
// this subscription's warm-ups. The caller holds f.mu.
func (f *Fleet) sentElsewhere(id string) bool {
	_, elsewhere := f.senders(id)
	for machineID := range elsewhere {
		if machineID < f.cfg.Machine.ID {
			return true
		}
	}
	return false
}

func (f *Fleet) sendWarmup(ctx context.Context, id string) {
	login, err := f.login(id)
	f.mu.Lock()
	defer f.mu.Unlock()
	w := f.warmups[id]
	if w == nil || !w.Enabled {
		return // changed since it was due
	}
	if err != nil {
		w.Message = "Waiting for OpenCode to refresh this account's token"
		if login.SignedOut {
			w.Message = "Waiting for a new sign-in to this account"
		}
		return
	}
	now := f.cfg.Now().UTC()
	w.LastAttemptAt, w.NextAt, w.Suspended, w.sending, w.Message = &now, nil, true, true, "Sending"
	if f.save("warmups", f.warmups) != nil {
		w.sending, w.Message = false, "Stopped because Tally could not save its progress"
		return
	}
	model := w.Model
	f.work.start(func() {
		err := f.provider.WarmUp(ctx, login.Credential, model, prompts[rand.IntN(len(prompts))])
		f.mu.Lock()
		w.sending = false
		var fault *api.Fault
		switch {
		case err == nil:
			w.Suspended, w.Message = false, "Started a new window"
		case errors.As(err, &fault):
			w.Message = fault.Message
		}
		_ = f.save("warmups", f.warmups)
		f.mu.Unlock()
		f.logins.Refresh(ctx)
		f.changed()
	})
}

func delay() time.Duration { return time.Second + rand.N(maxDelay-time.Second) }

// prepare updates the schedule from the latest reading and reports whether to
// send now. It sends only into a window the provider reports as unused.
func (w *warmup) prepare(s api.Subscription, now time.Time, delay func() time.Duration) bool {
	if s.Usage == nil || s.Reading.Stale {
		w.Message = "Waiting for a usage reading"
		return false
	}
	observed := *s.Reading.ObservedAt
	var short *api.Window
	var blocked time.Time
	full, unknownReset := false, false
	for i := range s.Usage.Windows {
		o := &s.Usage.Windows[i]
		if o.Scope != api.ScopeAccount {
			continue
		}
		if o.DurationSeconds != nil && *o.DurationSeconds == window.Seconds() {
			short = o
		}
		if o.UsedPercent != nil && *o.UsedPercent >= 100 && !o.ResetPassed {
			full = true
			if o.ResetsAt == nil {
				unknownReset = true
			} else if o.ResetsAt.After(blocked) {
				blocked = *o.ResetsAt
			}
		}
	}
	switch {
	case short == nil:
		w.NextAt, w.Message = nil, "Not needed: this plan has no 5-hour window"
		return false
	case short.UsedPercent == nil:
		w.Message = "Waiting for a usage reading"
		return false
	case unknownReset:
		w.NextAt, w.Message = nil, "Waiting for the limit to reset"
		return false
	case full:
		if short.ResetsAt != nil && *short.UsedPercent > 0 && short.ResetsAt.After(blocked) {
			blocked = *short.ResetsAt
		}
		w.schedule(blocked, now, delay)
		w.Message = "Waiting for the limit to reset"
		return false
	case *short.UsedPercent > 0 && short.ResetsAt == nil:
		w.Message = "Waiting for a reset time"
		return false
	case *short.UsedPercent > 0 && short.ResetsAt.After(now):
		w.schedule(*short.ResetsAt, now, delay)
		w.Message = "Scheduled after the current window"
		return false
	case short.ResetsAt != nil && !short.ResetsAt.After(now) && observed.Before(*short.ResetsAt), *short.UsedPercent > 0:
		// Time passing does not prove the provider restored the allowance.
		w.Message = "Waiting for the provider to confirm the reset"
		return false
	case w.LastAttemptAt != nil && now.Before(w.LastAttemptAt.Add(window)):
		w.schedule(w.LastAttemptAt.Add(window), now, delay)
		w.Message = "Scheduled after the current window"
		return false
	}
	// A late start, after sleep for example, gets a new time and is not made up.
	if w.NextAt == nil || now.Sub(*w.NextAt) > maxDelay || !w.allowed(*w.NextAt) {
		w.After = time.Time{}
		w.schedule(now, now, delay)
	}
	w.Message = "Scheduled"
	return !w.NextAt.After(now) && !observed.Before(*w.NextAt)
}

// schedule sets NextAt a random moment after start, inside the allowed hours.
// It keeps the time already chosen for the same start.
func (w *warmup) schedule(start, now time.Time, delay func() time.Duration) {
	if w.NextAt != nil && w.After.Equal(start) && w.allowed(*w.NextAt) {
		return
	}
	w.After = start
	next := w.earliest(start.In(now.Location()))
	begin, cutoff, _ := w.hours(next)
	at := next.Add(delay())
	if latest := cutoff.Add(-readingRoom); w.StartTime != nil && at.After(latest) {
		at = latest
		if at.Before(begin) || at.Before(next) {
			at = next
		}
	}
	at = at.UTC().Truncate(time.Second)
	w.NextAt = &at
}

func (w *warmup) allowed(at time.Time) bool { return w.earliest(at).Equal(at) }

// earliest returns the first allowed moment from at on.
func (w *warmup) earliest(at time.Time) time.Time {
	if w.StartTime == nil {
		return at
	}
	begin, cutoff, next := w.hours(at)
	switch {
	case at.Before(begin):
		return begin
	case at.Before(cutoff):
		return at
	}
	return next
}

// hours returns the day's start time, the moment after which a new window
// would run into the next day's start time, and that next start.
func (w *warmup) hours(at time.Time) (begin, cutoff, next time.Time) {
	if w.StartTime == nil {
		return at, at, at
	}
	at = at.Local()
	parts := clock.FindStringSubmatch(*w.StartTime)
	hour, _ := strconv.Atoi(parts[1])
	minute, _ := strconv.Atoi(parts[2])
	year, month, day := at.Date()
	begin = time.Date(year, month, day, hour, minute, 0, 0, at.Location())
	next = time.Date(year, month, day+1, hour, minute, 0, 0, at.Location())
	cutoff = time.Date(year, month, day+1, 0, 0, 0, 0, at.Location())
	if early := next.Add(-window); early.Before(cutoff) {
		cutoff = early
	}
	return begin, cutoff, next
}

var prompts = []string{
	"What is the capital of France?", "How many letters are in Mississippi?", "What is 17 plus 26?",
	"What is the chemical symbol for gold?", "How many sides does a hexagon have?", "Which planet is closest to the Sun?",
	"What is the square root of 144?", "What is the capital of Japan?", "How many minutes are in two hours?",
	"What is the opposite of clockwise?", "What is 9 times 7?", "What is the largest ocean?",
	"What is the capital of Canada?", "How many centimeters are in a meter?", "Which month follows September?",
	"What is the Roman numeral for ten?", "What is the plural of mouse?",
}
