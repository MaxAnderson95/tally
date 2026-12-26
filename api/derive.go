package api

import (
	"slices"
	"time"
)

const staleAfter = 5 * time.Minute

// Derive fills the fields that depend on the current time. Every server calls
// it on each answer, including for readings that came from another machine.
func (s *Subscription) Derive(now time.Time) {
	if s.Kind == KindAPIKey {
		return
	}
	observed := s.Reading.ObservedAt
	s.Reading.Stale = observed == nil || s.Reading.Error != nil || now.Sub(*observed) >= staleAfter
	if s.Usage == nil || observed == nil {
		return
	}
	usage := *s.Usage
	usage.Windows = slices.Clone(usage.Windows)
	for i := range usage.Windows {
		w := &usage.Windows[i]
		if w.ObservedAt == nil {
			w.ObservedAt = observed
		}
		w.derive(*w.ObservedAt, now)
	}
	s.Usage = &usage
}

func (w *Window) derive(observed, now time.Time) {
	w.RemainingPercent, w.RunsOutAt = nil, nil
	if w.UsedPercent != nil {
		remaining := min(100, max(0, 100-*w.UsedPercent))
		w.RemainingPercent = &remaining
	}
	w.ResetPassed = w.ResetsAt != nil && !w.ResetsAt.After(now)
	if w.ResetPassed || w.ResetsAt == nil || w.DurationSeconds == nil || w.UsedPercent == nil || *w.UsedPercent <= 0 || *w.UsedPercent >= 100 {
		return
	}
	duration := time.Duration(*w.DurationSeconds * float64(time.Second))
	start := w.ResetsAt.Add(-duration)
	// Usage was measured when it was read, so the pace is measured to then.
	elapsed := observed.Sub(start)
	// A window's first moments say too little about pace.
	if elapsed < max(time.Minute, duration/100) || elapsed >= duration {
		return
	}
	if runsOut := start.Add(time.Duration(float64(elapsed) * 100 / *w.UsedPercent)); runsOut.Before(*w.ResetsAt) {
		w.RunsOutAt = &runsOut
	}
}
