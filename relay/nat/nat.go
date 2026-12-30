// Package nat configures the relay host's kernel to forward and masquerade traffic from
// the tunnel subnet out through a chosen egress interface. PROTOCOL.md/ARCHITECTURE.md
// call for nftables where available, falling back to userspace NAT; phase 1 uses iptables
// (present on effectively every target distribution, including inside containers/CI where
// nftables' nf_tables kernel module may not be loaded) — nftables is tracked as a phase 9
// polish item, not a phase 1 blocker.
package nat

import (
	"fmt"
	"net"
	"os"
	"os/exec"
	"regexp"
)

// Linux interface names are at most 15 bytes (IFNAMSIZ-1). The first character may not be
// '-', so a name can never be read as an iptables option.
var validInterfaceName = regexp.MustCompile(`^[A-Za-z0-9_.][A-Za-z0-9_.-]{0,14}$`)

func validateInputs(tunnelCIDR, egressIface string) error {
	_, network, err := net.ParseCIDR(tunnelCIDR)
	if err != nil {
		return fmt.Errorf("nat: invalid tunnel CIDR: %w", err)
	}
	// Masquerade drives iptables (IPv4 only) and EnableForwarding sets only the IPv4
	// sysctl, so an IPv6 CIDR (including the ::ffff:a.b.c.d/n mapped form) is refused here
	// rather than failing inside iptables.
	if _, bits := network.Mask.Size(); bits != 32 || network.IP.To4() == nil {
		return fmt.Errorf("nat: tunnel CIDR %q is not IPv4", tunnelCIDR)
	}
	if !validInterfaceName.MatchString(egressIface) || egressIface == "." || egressIface == ".." {
		return fmt.Errorf("nat: invalid egress interface %q", egressIface)
	}
	return nil
}

// EnableForwarding sets net.ipv4.ip_forward=1, required for the relay to route decrypted
// tunnel packets out to the internet and back.
func EnableForwarding() error {
	return os.WriteFile("/proc/sys/net/ipv4/ip_forward", []byte("1\n"), 0644)
}

// Masquerade adds an iptables MASQUERADE rule so packets from tunnelCIDR egressing via
// egressIface get the relay's public source address, and returns a func that removes the
// same rule (best-effort cleanup on shutdown).
func Masquerade(tunnelCIDR, egressIface string) (cleanup func(), err error) {
	if err := validateInputs(tunnelCIDR, egressIface); err != nil {
		return nil, err
	}
	add := []string{"-t", "nat", "-A", "POSTROUTING", "-s", tunnelCIDR, "-o", egressIface, "-j", "MASQUERADE"}
	del := []string{"-t", "nat", "-D", "POSTROUTING", "-s", tunnelCIDR, "-o", egressIface, "-j", "MASQUERADE"}
	if out, err := exec.Command("iptables", add...).CombinedOutput(); err != nil {
		return nil, fmt.Errorf("nat: iptables masquerade: %w: %s", err, out)
	}
	return func() { _ = exec.Command("iptables", del...).Run() }, nil
}
