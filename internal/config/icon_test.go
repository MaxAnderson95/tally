package config

import "testing"

func TestIconFollowsTheHardware(t *testing.T) {
	for product, want := range map[string]string{
		`"product-name" = <"MacBook Pro (14-inch, 2023)">`: "laptop",
		`"product-name" = <"Mac mini (2024)">`:             "mini",
		"MacPro7,1":                                        "workstation",
		"iMac21,1":                                         "desktop",
		"Mac15,3":                                          "",
	} {
		if got := macIcon(product); got != want {
			t.Errorf("macIcon(%q) = %q, want %q", product, got, want)
		}
	}
	for chassis, want := range map[string]string{"10": "laptop", "3": "desktop", "1": "", "": ""} {
		if got := chassisIcon(chassis); got != want {
			t.Errorf("chassisIcon(%q) = %q, want %q", chassis, got, want)
		}
	}
}
