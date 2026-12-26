package config

import (
	"context"
	"os"
	"os/exec"
	"runtime"
	"strings"
	"time"

	"github.com/MaxAnderson95/tally/api"
)

// MachineIcon guesses what kind of computer this is, or returns "" when it
// cannot tell.
func MachineIcon() string {
	if runtime.GOOS == "darwin" {
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		defer cancel()
		// hw.model does not name the product on Apple silicon; IOKit does.
		product, _ := exec.CommandContext(ctx, "/usr/sbin/ioreg", "-rd1", "-n", "product").Output()
		if icon := macIcon(string(product)); icon != "" {
			return icon
		}
		model, _ := exec.CommandContext(ctx, "/usr/sbin/sysctl", "-n", "hw.model").Output()
		return macIcon(string(model))
	}
	chassis, _ := os.ReadFile("/sys/class/dmi/id/chassis_type")
	return chassisIcon(strings.TrimSpace(string(chassis)))
}

func macIcon(product string) string {
	product = strings.ToLower(strings.ReplaceAll(product, " ", ""))
	for _, known := range []struct{ name, icon string }{
		{"macbook", api.IconLaptop}, {"macmini", api.IconMini}, {"macstudio", api.IconWorkstation},
		{"macpro", api.IconWorkstation}, {"imac", api.IconDesktop},
	} {
		if strings.Contains(product, known.name) {
			return known.icon
		}
	}
	return ""
}

// chassisIcon reads an SMBIOS enclosure type. Virtual machines mostly report
// "other", which is no answer.
func chassisIcon(chassis string) string {
	switch chassis {
	case "8", "9", "10", "14", "31", "32":
		return api.IconLaptop
	case "3", "4", "5", "6", "7", "13", "15", "16":
		return api.IconDesktop
	case "35":
		return api.IconMini
	}
	return ""
}
