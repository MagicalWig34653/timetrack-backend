#!/usr/bin/env bash
# Prints checksum and name of every PWA file in an image (/srv/pwa). CI compares the lists of both architectures: replicas
# on different architectures must ship identical files, otherwise the page of one asks the other for a missing script.
# Usage: scripts/pwa-file-list.sh IMAGE (local tag or name@sha256:...). Nothing from the image is executed.
set -euo pipefail
[ $# -eq 1 ] || { echo "usage: $0 IMAGE" >&2; exit 64; }
dir="$(mktemp -d)"
container="$(docker create "$1")"
trap 'docker rm -fv "$container" >/dev/null; rm -rf "$dir"' EXIT
docker cp -q "$container:/srv/pwa/." "$dir"
[ -f "$dir/index.html" ] || { echo "pwa-file-list: no index.html in $1" >&2; exit 1; }
cd "$dir"
find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum
