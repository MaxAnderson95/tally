package fleet

import (
	"fmt"
	"maps"
	"slices"
	"strings"
	"time"

	"github.com/MaxAnderson95/tally/api"
)

const colors = 6

// shared is what every linked machine keeps a copy of.
type shared struct {
	Colors map[string]stamped[int]    `json:"colors"` // by subscription ID
	SameAs map[string]stamped[string] `json:"sameAs"` // by subscription ID; empty means separate
	Pins   stamped[[]string]          `json:"pins"`   // unset while At is zero
}

type stamped[T any] struct {
	Value T         `json:"value"`
	At    time.Time `json:"at"`
}

// newer decides ties the same way on every machine.
func newer[T any](a, b stamped[T]) bool {
	if !a.At.Equal(b.At) {
		return a.At.After(b.At)
	}
	return fmt.Sprint(a.Value) < fmt.Sprint(b.Value)
}

// after stamps a new value so that it replaces the old one even when another
// machine's clock runs ahead.
func after[T any](old stamped[T], value T, now time.Time) stamped[T] {
	if !now.After(old.At) {
		now = old.At.Add(time.Millisecond)
	}
	return stamped[T]{value, now.UTC()}
}

func adopt[T any](into *map[string]stamped[T], from map[string]stamped[T]) (changed bool) {
	for key, value := range from {
		if old, ok := (*into)[key]; !ok || newer(value, old) {
			if *into == nil {
				*into = map[string]stamped[T]{}
			}
			(*into)[key] = value
			changed = true
		}
	}
	return changed
}

// dropUnknownColors ignores colors that a damaged or newer server chose.
func (s *shared) dropUnknownColors() {
	maps.DeleteFunc(s.Colors, func(_ string, c stamped[int]) bool { return c.Value < 0 || c.Value >= colors })
}

func (s *shared) adopt(other shared) (changed bool) {
	other.dropUnknownColors()
	changed = adopt(&s.Colors, other.Colors)
	changed = adopt(&s.SameAs, other.SameAs) || changed
	if !other.Pins.At.IsZero() && newer(other.Pins, s.Pins) {
		s.Pins, changed = other.Pins, true
	}
	return changed
}

func (s *shared) clone() shared {
	return shared{maps.Clone(s.Colors), maps.Clone(s.SameAs), stamped[[]string]{slices.Clone(s.Pins.Value), s.Pins.At}}
}

// canonical follows "same account" marks to the ID clients see. Two machines
// can create a loop by marking opposite directions at once; its smallest ID
// wins everywhere.
func (s *shared) canonical(id string) string {
	visited := []string{id}
	for {
		next := s.SameAs[id].Value
		if next == "" {
			return id
		}
		if i := slices.Index(visited, next); i >= 0 {
			return slices.Min(visited[i:])
		}
		visited = append(visited, next)
		id = next
	}
}

// merge joins the machines' reports, the answering machine's first.
func (s *shared) merge(all []api.Subscription, now time.Time) []api.Subscription {
	merged := []api.Subscription{}
	index, names := map[string]int{}, map[string]string{}
	for _, next := range all {
		id := s.canonical(next.ID)
		if names[next.ID] == "" {
			names[next.ID] = next.Name
		}
		if i, ok := index[id]; ok {
			merged[i] = join(merged[i], next, now)
			continue
		}
		index[id] = len(merged)
		merged = append(merged, next)
	}
	for id := range index {
		m := &merged[index[id]]
		m.ID, m.Color, m.Merged = id, s.Colors[id].Value, []api.Merged{}
		for other := range s.SameAs {
			if other != id && s.canonical(other) == id {
				m.Merged = append(m.Merged, api.Merged{ID: other, Name: names[other]})
			}
		}
		slices.SortFunc(m.Merged, func(a, b api.Merged) int { return strings.Compare(a.ID, b.ID) })
		m.Derive(now)
	}
	slices.SortStableFunc(merged, func(a, b api.Subscription) int { return strings.Compare(a.Provider, b.Provider) })
	return merged
}

func join(a, b api.Subscription, now time.Time) api.Subscription {
	other := b.Usage
	if better(b, a, now) {
		other = a.Usage
		a.Usage, a.Reading = b.Usage, b.Reading
		if b.Plan != nil {
			a.Plan = b.Plan
		}
	}
	if a.Usage != nil && other != nil {
		usage := *a.Usage
		usage.Windows = slices.Clone(usage.Windows)
		for i, w := range usage.Windows {
			j := slices.IndexFunc(other.Windows, func(o api.Window) bool { return o.ID == w.ID })
			if j >= 0 && w.ObservedAt != nil && other.Windows[j].ObservedAt != nil && other.Windows[j].ObservedAt.After(*w.ObservedAt) {
				usage.Windows[i] = other.Windows[j]
			}
		}
		a.Usage = &usage
	}
	if a.Plan == nil {
		a.Plan = b.Plan
	}
	a.Identified = a.Identified || b.Identified
	if w := b.Warmup; w != nil && (a.Warmup == nil || w.Enabled && !a.Warmup.Enabled) {
		a.Warmup = w
	}
	if r := b.LastReset; r != nil && (a.LastReset == nil || r.Blocking() && !a.LastReset.Blocking() ||
		r.Blocking() == a.LastReset.Blocking() && r.CreatedAt.After(a.LastReset.CreatedAt)) {
		a.LastReset = r
	}
	return a
}

// better prefers a current reading without an error, then the newest.
func better(a, b api.Subscription, now time.Time) bool {
	good := func(s api.Subscription) bool {
		return s.Reading.ObservedAt != nil && s.Reading.Error == nil && now.Sub(*s.Reading.ObservedAt) < 5*time.Minute
	}
	if good(a) != good(b) {
		return good(a)
	}
	if a.Reading.ObservedAt == nil || b.Reading.ObservedAt == nil {
		return a.Reading.ObservedAt != nil
	}
	return a.Reading.ObservedAt.After(*b.Reading.ObservedAt)
}

// pins returns the chosen pins that still exist, or the active subscriptions
// while nobody has chosen.
func (s *shared) pins(state api.State) []string {
	pins := []string{}
	add := func(id string) {
		id = s.canonical(id)
		exists := slices.ContainsFunc(state.Subscriptions, func(sub api.Subscription) bool { return sub.ID == id })
		if exists && !slices.Contains(pins, id) {
			pins = append(pins, id)
		}
	}
	if !s.Pins.At.IsZero() {
		for _, id := range s.Pins.Value {
			add(id)
		}
		return pins
	}
	for _, sub := range state.Subscriptions {
		for _, m := range state.Machines {
			for _, l := range m.Logins {
				if l.Active && l.SubscriptionID == sub.ID && sub.Kind == api.KindSubscription {
					add(sub.ID)
				}
			}
		}
	}
	return pins
}

// assignColors gives each new subscription the least used color, looking at
// its provider first. Machines that linked after choosing alone can hold the
// same color twice for a provider, so an assigned color moves to a free one
// when it clashes. Every machine works this out in the same order.
func (f *Fleet) assignColors() {
	subscriptions := f.Snapshot().Subscriptions
	f.mu.Lock()
	defer f.mu.Unlock()
	// Assigned colors carry times from the year 1, which lose to any color a
	// person chooses.
	chosen := func(s api.Subscription) bool { return f.shared.Colors[s.ID].At.Year() > 1 }
	slices.SortFunc(subscriptions, func(a, b api.Subscription) int {
		if chosen(a) != chosen(b) {
			if chosen(a) {
				return -1
			}
			return 1
		}
		return strings.Compare(a.ID, b.ID)
	})
	var provider [colors]map[string]int
	var total [colors]int
	for i := range colors {
		provider[i] = map[string]int{}
	}
	take := func(color int, s api.Subscription) {
		provider[color][s.Provider]++
		total[color]++
	}
	var open []api.Subscription
	for _, s := range subscriptions {
		color, ok := f.shared.Colors[s.ID]
		switch {
		case ok && (chosen(s) || provider[color.Value][s.Provider] == 0):
			take(color.Value, s)
		case ok || s.Identified:
			open = append(open, s)
		}
	}
	next := f.shared.clone()
	if next.Colors == nil {
		next.Colors = map[string]stamped[int]{}
	}
	changed := false
	for _, s := range open {
		best := 0
		for i := range colors {
			if a, b := provider[i][s.Provider], provider[best][s.Provider]; a < b || a == b && total[i] < total[best] {
				best = i
			}
		}
		old, ok := next.Colors[s.ID]
		switch {
		case !ok:
			next.Colors[s.ID] = stamped[int]{Value: best}
		case provider[best][s.Provider] == 0:
			next.Colors[s.ID] = after(old, best, time.Time{})
		default: // every color is taken
			take(old.Value, s)
			continue
		}
		take(best, s)
		changed = true
	}
	if changed && f.save("shared", next) == nil {
		f.shared = next
	}
}

// share applies a change to the shared settings, or none of it.
func (f *Fleet) share(change func(s *shared)) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	next := f.shared.clone()
	if next.Colors == nil {
		next.Colors = map[string]stamped[int]{}
	}
	if next.SameAs == nil {
		next.SameAs = map[string]stamped[string]{}
	}
	change(&next)
	if err := f.save("shared", next); err != nil {
		return err
	}
	f.shared = next
	f.changed()
	return nil
}

func (f *Fleet) SetPins(ids []string) error {
	state := f.Snapshot()
	pins := []string{}
	for _, id := range ids {
		s, err := find(state, id)
		if err != nil {
			return err
		}
		if !slices.Contains(pins, s.ID) {
			pins = append(pins, s.ID)
		}
	}
	return f.share(func(s *shared) { s.Pins = after(s.Pins, pins, f.cfg.Now()) })
}

func (f *Fleet) Update(id string, change api.SubscriptionUpdate) error {
	state := f.Snapshot()
	target, err := find(state, id)
	if err != nil {
		return err
	}
	if c := change.Color; c != nil && (*c < 0 || *c >= colors) {
		return &api.Fault{Code: "invalid_request", Message: "color must be 0 to 5."}
	}
	var same api.Subscription
	if change.SameAs != nil && *change.SameAs != "" {
		if same, err = find(state, *change.SameAs); err != nil {
			return err
		}
		if same.Provider != target.Provider || same.Kind != target.Kind {
			return &api.Fault{Code: "invalid_request", Message: "Only accounts of the same provider and kind can be the same account."}
		}
	}
	return f.share(func(s *shared) {
		now := f.cfg.Now()
		if change.Color != nil {
			s.Colors[target.ID] = after(s.Colors[target.ID], *change.Color, now)
		}
		if change.SameAs == nil || same.ID == target.ID {
			return
		}
		if same.ID != "" {
			s.SameAs[target.ID] = after(s.SameAs[target.ID], same.ID, now)
			return
		}
		// Separating the ID clients see separates everything marked as it.
		for _, m := range append(target.Merged, api.Merged{ID: target.ID}) {
			other := m.ID
			if (id == target.ID || id == other) && s.SameAs[other].Value != "" {
				s.SameAs[other] = after(s.SameAs[other], "", now)
			}
		}
	})
}
