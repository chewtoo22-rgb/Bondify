package nat

import "testing"

func TestValidateInputs(t *testing.T) {
	valid := []struct {
		cidr  string
		iface string
	}{
		{"100.64.0.0/10", "eth0"},
		{"10.77.0.0/24", "wlan0"},
		{"10.77.0.0/24", "enp0s31f6"},
		{"10.77.0.0/24", "br_lan.100"},
		{"10.77.0.0/24", "123456789012345"},
	}
	for _, tc := range valid {
		if err := validateInputs(tc.cidr, tc.iface); err != nil {
			t.Fatalf("expected valid input %q/%q: %v", tc.cidr, tc.iface, err)
		}
	}

	invalid := []struct {
		name  string
		cidr  string
		iface string
	}{
		{"malformed CIDR", "100.64.0.0", "eth0"},
		{"shell metacharacter", "100.64.0.0/10", "eth0;touch"},
		{"path separator", "100.64.0.0/10", "../eth0"},
		{"overlong interface", "100.64.0.0/10", "1234567890123456"},
		{"empty interface", "100.64.0.0/10", ""},
		{"dot interface", "100.64.0.0/10", "."},
		{"dotdot interface", "100.64.0.0/10", ".."},
		{"leading dash", "100.64.0.0/10", "-j"},
		{"option-like", "100.64.0.0/10", "--help"},
		{"whitespace", "100.64.0.0/10", "eth0 -j"},
		{"slash", "100.64.0.0/10", "eth/0"},
		{"wildcard", "100.64.0.0/10", "eth+"},
		{"negation", "100.64.0.0/10", "!eth0"},
		{"newline", "100.64.0.0/10", "eth0\n"},
		{"non-ascii", "100.64.0.0/10", "ethé"},
		{"empty CIDR", "", "eth0"},
		{"CIDR with option", "-j ACCEPT", "eth0"},
		{"CIDR with space", "10.0.0.0/8 -j", "eth0"},
		{"IPv6 CIDR", "fd00::/64", "eth0"},
		{"IPv4-mapped IPv6 CIDR", "::ffff:10.77.0.0/120", "eth0"},
		{"bad prefix", "10.0.0.0/33", "eth0"},
	}
	for _, tc := range invalid {
		t.Run(tc.name, func(t *testing.T) {
			if err := validateInputs(tc.cidr, tc.iface); err == nil {
				t.Fatalf("expected rejection for %q/%q", tc.cidr, tc.iface)
			}
		})
	}
}
