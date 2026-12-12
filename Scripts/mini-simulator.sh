#!/bin/bash
# Operator-only launcher check for the existing working phone.
set -euo pipefail
cd "$(dirname "$0")/.."
test "$(id -u)" = 501
test "$(git rev-parse HEAD)" = "${FORIT_SOURCE_COMMIT:?requires the owning Mini launcher}"

phone=A86BCF14-B009-4600-BB0B-B96341D39170
lane() {
  /Users/Shared/ci-sim/ci-sim-lane.sh --lane OpenGlasses "$@"
}
finish() {
  local status=$?
  trap - EXIT
  lane device iPhone || status=1
  lane list || status=1
  lane simctl shutdown "$phone" || status=1
  lane device iPhone || status=1
  lane list || status=1
  exit "$status"
}

export CI_SIM_LANE_LIMIT_FIRSTBOOT=1200
lane check "$phone"
trap finish EXIT
trap 'exit 130' INT TERM HUP
lane boot "$phone"
