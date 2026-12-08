#!/bin/bash
# Runs the activation Settings fixture on the OpenGlasses Mini lane.
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT=$(pwd -P)
SOURCE=$(git rev-parse HEAD)
if [ "$SOURCE" != "${FORIT_SOURCE_COMMIT:-}" ] || [ -n "$(git status --porcelain)" ]; then
  echo "Visual proof requires the Apple launcher's exact clean source commit" >&2
  exit 2
fi

OUT="$ROOT/build/bernard-visual-proof"
LOCK="OpenGlasses.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
EXPORTER="$ROOT/Scripts/prepare-shared-bridges.py"
LANE_SIM=(/Users/Shared/ci-sim/ci-sim-lane.sh --lane OpenGlasses)
COMMON_TEMP=$(mktemp -d "${TMPDIR:-/tmp}/openglasses-visual-common.XXXXXXXX")
SIM_BOOTED=false

cleanup() {
  local status=$?
  trap - EXIT
  if "$SIM_BOOTED"; then
    if ! "${LANE_SIM[@]}" shutdown iPhone >> "$OUT/sim-cleanup.log" 2>&1; then
      if [ "$status" -eq 0 ]; then status=1; fi
    fi
  fi
  rm -rf -- "$COMMON_TEMP"
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

mkdir -p "$OUT/attachments"
COMMON_TEMP=$(cd "$COMMON_TEMP" && pwd -P)
export FORIT_COMMON_ROOT="$COMMON_TEMP/for-iCommon"
COMMON_REVISION=$(python3 -I -B -c 'import runpy,sys; print(runpy.run_path(sys.argv[1])["REVISION"])' "$EXPORTER")
GIT_TERMINAL_PROMPT=0 git clone -q --no-checkout https://github.com/ForITLLC/for-iCommon.git "$FORIT_COMMON_ROOT"
git -C "$FORIT_COMMON_ROOT" checkout -q --detach "$COMMON_REVISION"

for target in DoloresWatch GlassesActivityWidget; do
  python3 -I -B "$EXPORTER" --source "$FORIT_COMMON_ROOT" \
    --output "$ROOT/.build/forit-bridges/$target"
done

git show "HEAD:$LOCK" > "$OUT/Package.resolved.log"
xcodegen generate > "$OUT/xcodegen.log" 2>&1
cmp "$LOCK" "$OUT/Package.resolved.log"
xcodebuild -resolvePackageDependencies -jobs 2 -project OpenGlasses.xcodeproj \
  -scheme OpenGlasses-VisualProof -clonedSourcePackagesDirPath "$ROOT/build/spm" \
  -scmProvider system -onlyUsePackageVersionsFromResolvedFile \
  FORIT_COMMON_ROOT="$FORIT_COMMON_ROOT" > "$OUT/resolve-packages.log" 2>&1
cmp "$LOCK" "$OUT/Package.resolved.log"

"${LANE_SIM[@]}" boot iPhone > "$OUT/sim.log" 2>&1
SIM_BOOTED=true
SIM_UDID=$(tail -1 "$OUT/sim.log")
if ! [[ "$SIM_UDID" =~ ^[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}$ ]]; then
  echo "The lane boot did not return an iPhone simulator UDID" >&2
  exit 1
fi

"${LANE_SIM[@]}" xcodebuild test -jobs 2 -project OpenGlasses.xcodeproj \
  -scheme OpenGlasses-VisualProof -configuration Debug -destination "id=$SIM_UDID" \
  -only-testing:OpenGlassesUITests/OpenGlassesVisualProofTests/testStartBernardSettingsAtStandardAndAX5 \
  -parallel-testing-enabled NO -maximum-concurrent-test-simulator-destinations 1 \
  -derivedDataPath "$ROOT/build/dd-bernard-visual-proof" -resultBundlePath "$OUT/VisualProof.xcresult" \
  -clonedSourcePackagesDirPath "$ROOT/build/spm" -scmProvider system \
  -onlyUsePackageVersionsFromResolvedFile -disableAutomaticPackageResolution \
  FORIT_COMMON_ROOT="$FORIT_COMMON_ROOT" CODE_SIGNING_ALLOWED=NO > "$OUT/tests.log" 2>&1
cmp "$LOCK" "$OUT/Package.resolved.log"

xcrun xcresulttool export attachments --path "$OUT/VisualProof.xcresult" \
  --output-path "$OUT/attachments" > "$OUT/attachments.log" 2>&1

python3 -I -B - "$OUT" "$SOURCE" "$COMMON_REVISION" "$SIM_UDID" <<'PY'
import hashlib
import json
import sys
from pathlib import Path

output = Path(sys.argv[1])
images = sorted((output / "attachments").glob("*.png"))
if len(images) != 2:
    raise SystemExit(f"Expected two fixture screenshots, got {len(images)}")
receipt = {
    "source": sys.argv[2],
    "common_revision": sys.argv[3],
    "simulator_udid": sys.argv[4],
    "package_lock_sha256": hashlib.sha256((output / "Package.resolved.log").read_bytes()).hexdigest(),
    "screenshots": [
        {"path": str(image.relative_to(output)), "sha256": hashlib.sha256(image.read_bytes()).hexdigest()}
        for image in images
    ],
}
(output / "visual-proof.json").write_text(json.dumps(receipt, indent=2) + "\n")
PY
