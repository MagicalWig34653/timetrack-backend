#!/usr/bin/env bash
# Silences N proxied database connections for the black-hole pool tests (PoolStressTests.swift, handoff POOL-FIX).
# socat (started by scripts/pool-blackhole-test.sh with fork, PID in /tmp/socat-listener.pid) runs one child per
# accepted connection. SIGSTOP on a child keeps its TCP connections open without RST/FIN, so queries on that pooled
# connection never return, like a flow that a firewall/NAT/IPVS drops silently. Freezes the N oldest children that are not stopped yet.
# Runs inside the test container as /work/freeze.sh; uses /proc only (no procps in swift:6.3-noble).
# Usage: freeze.sh N
set -euo pipefail
count="${1:?usage: freeze.sh N}"
listener="$(cat /tmp/socat-listener.pid)"
children=()
for stat in /proc/[0-9]*/stat; do
  # Fields: pid (comm) state ppid ...; comm is "(socat)" without spaces. Children already stopped (state T, left over from
  # an earlier test in the same run) are skipped, otherwise a later test would freeze the old connections instead of its own.
  read -r pid _ state ppid _ <"$stat" 2>/dev/null || continue
  if [ "$ppid" = "$listener" ] && [ "$state" != T ]; then children+=("$pid"); fi
done
if [ "${#children[@]}" -lt "$count" ]; then
  echo "freeze.sh: only ${#children[@]} proxied connections open, $count requested" >&2
  exit 1
fi
mapfile -t oldest < <(printf '%s\n' "${children[@]}" | sort -n | head -n "$count")
kill -STOP "${oldest[@]}"
echo "freeze.sh: stopped socat children ${oldest[*]} of ${#children[@]}" >&2
