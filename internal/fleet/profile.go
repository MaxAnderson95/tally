package fleet

import (
	"slices"
	"strings"
	"unicode"
	"unicode/utf8"

	"github.com/MaxAnderson95/tally/api"
)

const maxMachineName = 64

// dress gives this machine the name and icon a person chose for it. The caller
// holds f.mu.
func (f *Fleet) dress(m *api.Machine) {
	if f.profile.Name != "" {
		m.Name = f.profile.Name
	}
	if f.profile.Icon != "" {
		m.Icon = f.profile.Icon
	}
}

// complete fills in what a machine did not say about its looks: one that has
// not reported yet, or whose Tally version knows other icons.
func complete(m *api.Machine) {
	if m.DefaultName == "" {
		m.DefaultName = m.Name
	}
	if !slices.Contains(api.MachineIcons, m.Icon) {
		m.Icon = api.IconServer
		if m.OS == "darwin" {
			m.Icon = api.IconLaptop
		}
	}
}

// Name is what this machine is called now.
func (f *Fleet) Name() string {
	f.mu.Lock()
	defer f.mu.Unlock()
	m := f.cfg.Machine
	f.dress(&m)
	return m.Name
}

// SetProfile changes this machine's name and icon everywhere. Its own defaults
// are not saved, so they keep following the machine.
func (f *Fleet) SetProfile(p api.MachineProfile) error {
	p.Name = strings.TrimSpace(p.Name)
	if utf8.RuneCountInString(p.Name) > maxMachineName || strings.ContainsFunc(p.Name, unicode.IsControl) {
		return &api.Fault{Code: "invalid_request", Message: "A machine's name can have up to 64 characters on one line."}
	}
	if !slices.Contains(api.MachineIcons, p.Icon) {
		return &api.Fault{Code: "invalid_request", Message: "There is no such machine icon."}
	}
	defaults := f.cfg.Machine
	complete(&defaults)
	if p.Name == defaults.Name {
		p.Name = ""
	}
	if p.Icon == defaults.Icon {
		p.Icon = ""
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	if err := f.save("profile", p); err != nil {
		return err
	}
	f.profile = p
	f.changed()
	return nil
}
