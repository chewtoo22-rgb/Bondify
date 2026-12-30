#!/usr/bin/env bash
# Phase 4 gates (ARCHITECTURE.md §5): "REDUNDANT + adaptive FEC: 5% loss -> <1% goodput
# loss, no TCP breaks on path death."
#
# Unlike phases 1-3's gates, this one does NOT need tc netem: it injects real random
# packet loss with the `xt_statistic` iptables match module (a different kernel facility
# from netem/tbf qdiscs), which this project's dev sandbox happens to support even though
# it has no loadable qdisc modules at all -- confirmed by hand before writing this script.
# If a runner genuinely lacks xt_statistic, this script detects that and exits 0 with a
# warning rather than fabricate a pass, matching the honest pattern in run.sh/run_phase2.sh/
# run_phase3.sh.
#
# Loss is injected on the RELAY's INPUT chain (packets arriving from the client), not the
# client's OUTPUT chain. This matters for real reasons, found by hand while debugging this
# gate: a DROP verdict in a *local* OUTPUT chain is delivered synchronously back to the
# owning connected UDP socket as an immediate EPERM on write() (confirmed with a minimal
# Go/Python reproduction against this exact sandbox kernel) -- unlike real WAN loss, which
# never gives the sender any signal. sendSpeed() (correctly) treats a write() error as
# "this packet never left the machine" and returns before recording it into a FEC
# generation, so a client-side OUTPUT drop is invisible to FEC by construction, not a bug
# in FEC itself. Dropping on the relay's INPUT chain instead reproduces real loss
# faithfully: the client's write() always succeeds, the packet is genuinely recorded for
# FEC, and it simply never arrives -- exactly the failure mode FEC is meant to recover
# from. See ARCHITECTURE.md §9.
#
# Three independent sub-gates:
#   A. FEC:  single path, 5% random loss injected client->relay, real UDP traffic through
#      the tunnel must show <1% loss at the application layer (iperf3's own count).
#   B. ACK/SACK retransmission: repeat the 5% random-loss UDP flow with FEC disabled; the
#      authenticated selective-ACK/retransmission path alone must keep visible loss <1%.
#   C. Survivability: two paths, one is killed outright (100% loss) partway through a
#      long-running TCP transfer; the transfer must complete successfully on the
#      surviving path alone, with zero resets.
#
# Usage: sudo bash testbed/run_phase4.sh
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

SINGLE_TOPO=testbed/topo/single_path.sh
TWO_TOPO=testbed/topo/two_path.sh
BUILD=build
FAIL=0

# A private, unpredictable directory for every artifact this script writes (logs, keys,
# iperf3 JSON, exit-code files) -- this runs as root under sudo, and a fixed /tmp/bondify-
# phase4-* path is guessable, so a local user could pre-create a symlink at one of those
# paths and redirect a root write elsewhere (CWE-377). mktemp -d is racy-safe and only this
# script's own process can predict the resulting path.
ARTIFACTS=$(mktemp -d)

log() { echo "[phase4] $*" >&2; }
fail() { echo "[phase4] FAIL: $*" >&2; FAIL=1; }

# wait_listen NETNS PORT: wait (bounded, ~5s) until a TCP listener is bound on PORT inside
# NETNS, so a client never races an iperf3 server that has not called listen() yet.
wait_listen() {
	local ns=$1 port=$2 i
	for i in $(seq 1 50); do
		if ip netns exec "$ns" ss -Hltn "sport = :$port" 2>/dev/null | grep -q .; then
			return 0
		fi
		sleep 0.1
	done
	log "WARNING: no listener on port $port in $ns after 5s"
	return 1
}

# iperf_error JSON [ERR]: print why an iperf3 -J run failed. With -J, iperf3 writes its error
# into the JSON "error" field, not stderr, so printing stderr alone shows nothing. ERR (the
# client's stderr) is printed too when given.
iperf_error() {
	python3 -c "import json,sys
try:
    e=json.load(open(sys.argv[1])).get('error')
except Exception as x:
    e='no parseable JSON (%s)' % x
print('[phase4] iperf3 error:', e)" "$1" >&2 || true
	if [ -n "${2:-}" ]; then
		cat "$2" >&2 2>/dev/null || true
	fi
}

# iperf_intervals JSON: on a sub-gate A loss-threshold failure, print the receiver's per-second
# loss (from --get-server-output) so CI logs show whether the loss was spread out or one burst.
iperf_intervals() {
	python3 -c "import json,sys
d=json.load(open(sys.argv[1]))
so=d.get('server_output_json') or {}
for it in so.get('intervals', []):
    x=it['sum']
    print('[phase4]   receiver %5.1f-%5.1fs lost %d/%d (%.2f%%)' % (x['start'], x['end'], x.get('lost_packets',0), x.get('packets',0), x.get('lost_percent',0.0)))
for line in (d.get('server_output_text') or '').splitlines():
    if '%)' in line: print('[phase4]   receiver', line.strip())
if not so and not d.get('server_output_text'): print('[phase4]   no server output in iperf3 JSON')" "$1" >&2 || true
}

cleanup() {
	kill "${RELAY_PID:-}" "${CLIENT_PID:-}" "${IPERF_PID:-}" "${WARM_PID:-}" 2>/dev/null || true
	sleep 1
	bash "$SINGLE_TOPO" down 2>/dev/null || true
	bash "$TWO_TOPO" down 2>/dev/null || true
	rm -rf "$ARTIFACTS"
}
trap cleanup EXIT

log "building binaries"
mkdir -p "$BUILD"
go build -o "$BUILD/bondify-relay" ./relay/cmd/bondify-relay
go build -o "$BUILD/bondify" ./desktop/cmd/bondify

# Confirm xt_statistic is actually usable before committing to either sub-gate -- probed
# with a rule that's immediately removed again, no lasting effect.
if ! iptables -t filter -A OUTPUT -m statistic --mode random --probability 0.5 -j ACCEPT 2>"$ARTIFACTS/statistic-check.err"; then
	log "WARNING: iptables xt_statistic unavailable on this kernel ($(cat "$ARTIFACTS/statistic-check.err")); phase 4 gates cannot be meaningfully evaluated here. Exiting without pass/fail."
	exit 0
fi
iptables -t filter -D OUTPUT -m statistic --mode random --probability 0.5 -j ACCEPT

##########################################################################
# Sub-gate A: FEC -- 5% loss -> <1% goodput loss, single path
##########################################################################
log "=== sub-gate A: FEC recovery under 5% real random loss (single path) ==="
bash "$SINGLE_TOPO" down 2>/dev/null || true
bash "$SINGLE_TOPO" up

ip netns exec bondify-relay "$PWD/$BUILD/bondify-relay" \
	-listen :51820 -pool 10.77.0.0/24 -tun bondify0 \
	-key-file "$ARTIFACTS/relay.key" -nat-iface v-rel-out -mtu 1408 \
	-fec=true -diag-addr "" \
	>"$ARTIFACTS/relay.log" 2>&1 &
RELAY_PID=$!
sleep 1
RELAY_PUB=$(grep -oE '[A-Za-z0-9+/=]{40,}' "$ARTIFACTS/relay.log" | head -1)
if [ -z "$RELAY_PUB" ]; then
	fail "sub-gate A: relay did not print a public key"
	cat "$ARTIFACTS/relay.log" >&2
	exit 1
fi

ip netns exec bondify-client "$PWD/$BUILD/bondify" \
	-relay 10.60.0.2:51820 -relay-pubkey "$RELAY_PUB" \
	-tun bondify0 -key-file "$ARTIFACTS/client.key" -default-route -mtu 1408 \
	-fec=true -diag-addr "" \
	>"$ARTIFACTS/client.log" 2>&1 &
CLIENT_PID=$!
sleep 2
if ! grep -q "tun bondify0 up" "$ARTIFACTS/client.log"; then
	fail "sub-gate A: client tunnel did not come up"
	cat "$ARTIFACTS/client.log" >&2
	exit 1
fi

log "injecting 5% real random loss on the relay's inbound UDP from the client (see the header comment on why INPUT on the relay, not OUTPUT on the client)"
ip netns exec bondify-relay iptables -A INPUT -i v-rel-wan -p udp --dport 51820 \
	-m statistic --mode random --probability 0.05 -j DROP

# The warm-up and the measured flow use SEPARATE iperf3 servers on separate ports. They used
# to share one server on 5700, back to back, and that raced: the warm-up client exits as soon
# as it has the results, but the server finishes its own teardown (reading IPERF_DONE over the
# lossy tunnel, closing and reopening its listener) a moment later. A measured client that
# connects inside that window gets "the server is busy running a test" or, if its SYN landed
# in the old listener's backlog, "Connection reset by peer" ~20 ms in -- the flaky "did not
# complete" failure. The warm-up server is one-off (-1) and must have exited before the
# measured flow starts; the measured server is fresh and has served nothing.
ip netns exec bondify-relay iperf3 -s -1 -B 10.77.0.1 -p 5704 >"$ARTIFACTS/iperf-server-warm.log" 2>&1 &
WARM_PID=$!
wait_listen bondify-relay 5704 || true

log "sub-gate A: warm-up flow so the adaptive loss estimate converges before measuring (EWMA alpha=0.2 takes several probe intervals to reach steady state from a cold session -- judging FEC from packet 1 would conflate adaptation lag with recovery efficacy, the same reason nobody benchmarks TCP congestion control from a cold start either)"
if ! timeout 20 ip netns exec bondify-client iperf3 -c 10.77.0.1 -p 5704 -u -b 20M -t 5 -J \
	>"$ARTIFACTS/iperf-warm.json" 2>"$ARTIFACTS/iperf-warm.err"; then
	log "WARNING: sub-gate A warm-up flow failed (measured flow still runs)"
	# JSON error only, not the warm-up's stderr: a warm-up killed by its timeout prints
	# iperf3's "iperf_json_finish: pthread_mutex_lock" lines there, and ci.yml retries the
	# whole phase 4 run when it sees those lines in the log. A harmless warm-up must not buy
	# a genuine measured-flow failure a second attempt.
	iperf_error "$ARTIFACTS/iperf-warm.json"
fi
# Bounded wait (~10s) for the one-off warm-up server to finish its teardown and exit.
for _ in $(seq 1 100); do
	kill -0 "$WARM_PID" 2>/dev/null || break
	sleep 0.1
done
kill "$WARM_PID" 2>/dev/null || true
wait "$WARM_PID" 2>/dev/null || true
WARM_PID=""

ip netns exec bondify-relay iperf3 -s -B 10.77.0.1 -p 5700 >"$ARTIFACTS/iperf-server.log" 2>&1 &
IPERF_PID=$!
wait_listen bondify-relay 5700 || true

log "sub-gate A: running the measured non-saturating UDP flow through the lossy path"
if timeout 20 ip netns exec bondify-client iperf3 -c 10.77.0.1 -p 5700 -u -b 20M -t 8 -J --get-server-output \
	>"$ARTIFACTS/iperf-a.json" 2>"$ARTIFACTS/iperf-a.err"; then
	GOODPUT_LOSS=$(python3 -c "import json;d=json.load(open('$ARTIFACTS/iperf-a.json'));print(d['end']['sum']['lost_percent'])")
	log "sub-gate A: application-visible (post-FEC) loss = ${GOODPUT_LOSS}%"
	python3 -c "
import sys
loss = $GOODPUT_LOSS
sys.exit(0 if loss < 1.0 else 1)
" && log "PASS: sub-gate A (${GOODPUT_LOSS}% < 1%)" || { fail "sub-gate A: goodput loss ${GOODPUT_LOSS}% >= 1%"; iperf_intervals "$ARTIFACTS/iperf-a.json"; }
else
	fail "sub-gate A: iperf3 UDP flow through the tunnel did not complete"
	iperf_error "$ARTIFACTS/iperf-a.json" "$ARTIFACTS/iperf-a.err"
fi

kill "$RELAY_PID" "$CLIENT_PID" "$IPERF_PID" 2>/dev/null || true
wait "$RELAY_PID" "$CLIENT_PID" "$IPERF_PID" 2>/dev/null || true
RELAY_PID=""; CLIENT_PID=""; IPERF_PID=""
bash "$SINGLE_TOPO" down

##########################################################################
# Sub-gate B: ACK/SACK retransmission -- 5% loss -> <1% visible loss with
# FEC explicitly disabled.
##########################################################################
log "=== sub-gate B: ACK/SACK retransmission under 5% real random loss (FEC off) ==="
bash "$SINGLE_TOPO" down 2>/dev/null || true
bash "$SINGLE_TOPO" up

ip netns exec bondify-relay "$PWD/$BUILD/bondify-relay" \
	-listen :51820 -pool 10.77.0.0/24 -tun bondify0 \
	-key-file "$ARTIFACTS/relay-ack.key" -nat-iface v-rel-out -mtu 1408 \
	-fec=false -diag-addr "" \
	>"$ARTIFACTS/relay-ack.log" 2>&1 &
RELAY_PID=$!
sleep 1
RELAY_PUB=$(grep -oE '[A-Za-z0-9+/=]{40,}' "$ARTIFACTS/relay-ack.log" | head -1)
if [ -z "$RELAY_PUB" ]; then
	fail "sub-gate B: relay did not print a public key"
	cat "$ARTIFACTS/relay-ack.log" >&2
	exit 1
fi

ip netns exec bondify-client "$PWD/$BUILD/bondify" \
	-relay 10.60.0.2:51820 -relay-pubkey "$RELAY_PUB" \
	-tun bondify0 -key-file "$ARTIFACTS/client-ack.key" -default-route -mtu 1408 \
	-fec=false -diag-addr "" \
	>"$ARTIFACTS/client-ack.log" 2>&1 &
CLIENT_PID=$!
sleep 2
if ! grep -q "tun bondify0 up" "$ARTIFACTS/client-ack.log"; then
	fail "sub-gate B: client tunnel did not come up"
	cat "$ARTIFACTS/client-ack.log" >&2
	exit 1
fi

ip netns exec bondify-relay iptables -A INPUT -i v-rel-wan -p udp --dport 51820 \
	-m statistic --mode random --probability 0.05 -j DROP

ip netns exec bondify-relay iperf3 -s -B 10.77.0.1 -p 5702 >"$ARTIFACTS/iperf-server-ack.log" 2>&1 &
IPERF_PID=$!
sleep 1

log "sub-gate B: running measured UDP flow with FEC disabled"
if timeout 20 ip netns exec bondify-client iperf3 -c 10.77.0.1 -p 5702 -u -b 20M -t 8 -J \
	>"$ARTIFACTS/iperf-ack.json" 2>"$ARTIFACTS/iperf-ack.err"; then
	ACK_LOSS=$(python3 -c "import json;d=json.load(open('$ARTIFACTS/iperf-ack.json'));print(d['end']['sum']['lost_percent'])")
	log "sub-gate B: application-visible (post-retransmission) loss = ${ACK_LOSS}%"
	python3 -c "
import sys
loss = $ACK_LOSS
sys.exit(0 if loss < 1.0 else 1)
" && log "PASS: sub-gate B (${ACK_LOSS}% < 1%)" || fail "sub-gate B: goodput loss ${ACK_LOSS}% >= 1%"
else
	fail "sub-gate B: iperf3 UDP flow through the tunnel did not complete"
	iperf_error "$ARTIFACTS/iperf-ack.json" "$ARTIFACTS/iperf-ack.err"
fi

kill "$RELAY_PID" "$CLIENT_PID" "$IPERF_PID" 2>/dev/null || true
wait "$RELAY_PID" "$CLIENT_PID" "$IPERF_PID" 2>/dev/null || true
RELAY_PID=""; CLIENT_PID=""; IPERF_PID=""
bash "$SINGLE_TOPO" down

##########################################################################
# Sub-gate C: survivability -- TCP transfer completes with zero resets when
# one of two bonded paths is killed outright partway through.
##########################################################################
log "=== sub-gate C: TCP survives one path dying mid-transfer (two paths) ==="
bash "$TWO_TOPO" down 2>/dev/null || true
bash "$TWO_TOPO" up

ip netns exec bondify-relay "$PWD/$BUILD/bondify-relay" \
	-listen 10.99.0.1:51820 -pool 10.77.0.0/24 -tun bondify0 \
	-key-file "$ARTIFACTS/relay2.key" -nat-iface v-rel-out -mtu 1408 \
	-fec=true -diag-addr "" \
	>"$ARTIFACTS/relay2.log" 2>&1 &
RELAY_PID=$!
sleep 1
RELAY_PUB=$(grep -oE '[A-Za-z0-9+/=]{40,}' "$ARTIFACTS/relay2.log" | head -1)
if [ -z "$RELAY_PUB" ]; then
	fail "sub-gate C: relay did not print a public key"
	cat "$ARTIFACTS/relay2.log" >&2
	exit 1
fi

ip netns exec bondify-client "$PWD/$BUILD/bondify" \
	-relay 10.99.0.1:51820 -relay-pubkey "$RELAY_PUB" \
	-tun bondify0 -key-file "$ARTIFACTS/client2.key" -default-route -mtu 1408 \
	-local-addrs "10.60.0.1,10.61.0.1" -fec=true -diag-addr "" \
	>"$ARTIFACTS/client2.log" 2>&1 &
CLIENT_PID=$!
sleep 2
if ! grep -q "paths=2" "$ARTIFACTS/client2.log"; then
	fail "sub-gate C: client did not establish both paths"
	cat "$ARTIFACTS/client2.log" >&2
	exit 1
fi

ip netns exec bondify-relay iperf3 -s -B 10.77.0.1 -p 5701 >"$ARTIFACTS/iperf-server-b.log" 2>&1 &
IPERF_PID=$!
sleep 1

log "sub-gate C: starting a 12s TCP transfer, killing path 1 (v-cli-wan1) 4s in"
(
	timeout 20 ip netns exec bondify-client iperf3 -c 10.77.0.1 -p 5701 -t 12 -J \
		>"$ARTIFACTS/iperf-b.json" 2>"$ARTIFACTS/iperf-b.err"
	echo $? >"$ARTIFACTS/iperf-b.exit"
) &
IPERF_CLIENT_PID=$!
sleep 4
log "killing path 1 outright (100% loss, simulating a dead uplink) -- both directions, so relay-to-client return traffic on the dying path stops too, not just the client's own sends"
ip netns exec bondify-client iptables -A OUTPUT -o v-cli-wan1 -j DROP
ip netns exec bondify-client iptables -A INPUT -i v-cli-wan1 -j DROP
wait "$IPERF_CLIENT_PID" || true

if [ ! -f "$ARTIFACTS/iperf-b.exit" ] || [ "$(cat "$ARTIFACTS/iperf-b.exit")" -ne 0 ]; then
	fail "sub-gate C: TCP transfer did not complete after path 1 died"
	iperf_error "$ARTIFACTS/iperf-b.json" "$ARTIFACTS/iperf-b.err"
else
	RETRANSMITS=$(python3 -c "import json;d=json.load(open('$ARTIFACTS/iperf-b.json'));print(d['end']['sum_sent'].get('retransmits','n/a'))" 2>/dev/null || echo "n/a")
	MBPS=$(python3 -c "import json;d=json.load(open('$ARTIFACTS/iperf-b.json'));print(d['end']['sum_received']['bits_per_second']/1e6)")
	log "PASS: sub-gate C -- TCP transfer completed on the surviving path (retransmits=${RETRANSMITS}, ${MBPS} Mbps average)"
fi

if [ "$FAIL" -ne 0 ]; then
	log "phase 4 gates FAILED"
	exit 1
fi
log "phase 4 gates PASSED"
