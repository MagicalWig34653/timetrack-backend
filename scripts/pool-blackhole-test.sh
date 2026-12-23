#!/usr/bin/env bash
# Runs the two black-hole pool tests of Tests/TimetrackKitTests/PoolStressTests.swift for real (handoff POOL-FIX):
#   testReadinessReportsBlackholedPoolConnections, testKeepAliveReplacesBlackholedIdleConnections.
# Setup: own MariaDB 12.3 container (tmpfs, throwaway password), Linux test container swift:6.3-noble with socat on
# 127.0.0.1:3307 -> MariaDB, POOL_PROXY=1 and scripts/pool-blackhole-freeze.sh mounted as /work/freeze.sh. The freeze
# script stops socat child processes with SIGSTOP: the TCP connection stays open without RST/FIN, like a flow that a
# firewall/NAT/IPVS drops silently.
# Own names only: containers timetrack-blackhole-db/-swift, network timetrack-blackhole, build volume timetrack-blackhole-build
# (removed at the end unless KEEP_BUILD_VOLUME=1; a cold build takes several minutes).
# Exit 0 only if both tests ran and passed; a skipped test counts as a failure.
# Usage: scripts/pool-blackhole-test.sh
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NAME=timetrack-blackhole
DB_IMAGE=mariadb:12.3
SWIFT_IMAGE=swift:6.3-noble
TESTS=(testReadinessReportsBlackholedPoolConnections testKeepAliveReplacesBlackholedIdleConnections)
PASSWORD="$(openssl rand -hex 16)"
LOG="$(mktemp -t timetrack-blackhole.XXXXXX)"

log() { printf '[pool-blackhole] %s\n' "$*" >&2; }
cleanup() {
  docker rm -fv "$NAME-swift" "$NAME-db" >/dev/null 2>&1 || true
  docker network rm "$NAME" >/dev/null 2>&1 || true
  if [ "${KEEP_BUILD_VOLUME:-0}" != 1 ]; then docker volume rm "$NAME-build" >/dev/null 2>&1 || true; fi
  rm -f "$LOG"
}
trap cleanup EXIT

docker rm -fv "$NAME-swift" "$NAME-db" >/dev/null 2>&1 || true
docker network rm "$NAME" >/dev/null 2>&1 || true
docker network create "$NAME" >/dev/null
log "MariaDB container $NAME-db ($DB_IMAGE)"
docker run -d --name "$NAME-db" --network "$NAME" --network-alias db --tmpfs /var/lib/mysql \
  -e MARIADB_ROOT_PASSWORD="$PASSWORD" -e MARIADB_DATABASE=timetrack_test "$DB_IMAGE" >/dev/null
for _ in $(seq 1 60); do
  docker exec "$NAME-db" healthcheck.sh --connect --innodb_initialized >/dev/null 2>&1 && break
  sleep 2
done
docker exec "$NAME-db" healthcheck.sh --connect --innodb_initialized >/dev/null || { log "MariaDB did not become ready"; exit 1; }

FILTER="$(IFS='|'; echo "${TESTS[*]}")"
log "test container $NAME-swift ($SWIFT_IMAGE), filter: $FILTER"
set +e
# shellcheck disable=SC2016  # the script runs inside the container
docker run --rm --name "$NAME-swift" --network "$NAME" \
  -v "$ROOT:/src:ro" -v "$NAME-build:/build" -v "$ROOT/scripts/pool-blackhole-freeze.sh:/work/freeze.sh:ro" -w /src \
  -e POOL_PROXY=1 -e MARIADB_TEST_HOST=db -e MARIADB_TEST_PORT=3306 -e MARIADB_TEST_USER=root \
  -e MARIADB_TEST_PASSWORD="$PASSWORD" -e MARIADB_TEST_DB=timetrack_test -e FILTER="$FILTER" \
  "$SWIFT_IMAGE" bash -c '
    set -euo pipefail
    apt-get update -qq >/dev/null && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq socat >/dev/null
    socat TCP-LISTEN:3307,bind=127.0.0.1,reuseaddr,fork TCP:db:3306 &
    echo $! > /tmp/socat-listener.pid
    swift test --build-system native --scratch-path /build --jobs 1 -Xswiftc -disable-batch-mode --filter "$FILTER"   # one job, one file per frontend: Colima has 4 GiB shared with other containers, batch compiles were OOM-killed
  ' 2>&1 | tee "$LOG"
set -e

failed=0
for test in "${TESTS[@]}"; do
  if grep -Eq "Test Case '[^']*${test}\]?' passed" "$LOG"; then log "PASS $test"
  else log "FAIL $test (not run, skipped or failed)"; failed=1; fi
done
grep '^POOLSTRESS' "$LOG" >&2 || true
exit "$failed"
