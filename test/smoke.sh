#!/usr/bin/env bash
# Dry run of the image against test/fixture, checks tags and component counts.
# Usage: test/smoke.sh <image>
set -euo pipefail

IMAGE="$1"
FIXTURE="$(mktemp -d)"
trap 'rm -rf "$FIXTURE"' EXIT
# The script scans `git archive HEAD`, so the fixture needs its own repository
cp -r "$(dirname "$0")/fixture/." "$FIXTURE"
git -C "$FIXTURE" init -q
git -C "$FIXTURE" add .
git -C "$FIXTURE" -c user.name=smoke -c user.email=smoke@example.invalid commit -qm fixture

OUTPUT="$(docker run --rm -v "$FIXTURE:/repo:ro" -w /repo \
  -e DT_DRY_RUN=1 -e DT_CUSTOMER=Smoke -e DT_MAINTENANCE=1 -e DT_TAGS=node:24 \
  -e NXI_DEPLOYER_HOSTNAME=ssh.fixture.project.host \
  "$IMAGE" fixture production)"
echo "$OUTPUT"

expect() {
  grep -qF -- "$1" <<< "$OUTPUT" || { echo "smoke test failed: missing '$1'" >&2; exit 1; }
}
expect "project: fixture / prod (parent Smoke)"
expect "tags: kunde:smoke env:prod hoster:mittwald wartung:ja framework:symfony symfony:8.1 php:8.4 server:fixture node:24"
# Dev packages stay out, importmap packages come in, local importmap entries do not
expect '"pkg:composer":1'
expect '"pkg:npm":1'
echo "smoke test passed"
