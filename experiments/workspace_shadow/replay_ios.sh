#!/bin/bash
# Run from the repository root. Build and test only in a new disposable simulator.
set -euo pipefail
input="${1:-experiments/workspace_shadow/results/paired.json}"
test -s "$input"
lab=$(mktemp -d "${TMPDIR:-/tmp}/workspace-shadow.XXXXXXXX")
udid=""
cleanup() {
    if [[ -n "$udid" ]]; then
        xcrun simctl shutdown "$udid" >/dev/null 2>&1 || true
        xcrun simctl delete "$udid" >/dev/null || true
    fi
    rm -rf -- "$lab"
}
trap cleanup EXIT
udid=$(xcrun simctl create "Workspace Shadow Lab $$" "${LAB_DEVICE:-com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro}" "${LAB_RUNTIME:-com.apple.CoreSimulator.SimRuntime.iOS-27-0}")
xcrun simctl boot "$udid"
options=(-project ios/Workspace.xcodeproj -scheme Workspace -destination "platform=iOS Simulator,id=$udid" -derivedDataPath "$lab/Derived" -parallel-testing-enabled NO -only-testing:WorkspaceTests/NoticeTests/testWorkspaceShadowReplay CODE_SIGNING_ALLOWED=NO)
xcodebuild "${options[@]}" build-for-testing
xcrun simctl install "$udid" "$lab/Derived/Build/Products/Debug-iphonesimulator/Workspace.app"
container=$(xcrun simctl get_app_container "$udid" app.personalagent.workspace data)
test -n "$container"
mkdir -p "$container/Library/Caches"
cp "$input" "$container/Library/Caches/WorkspaceShadowReplay.json"
xcodebuild "${options[@]}" test-without-building 2>&1 | tee "$lab/tests.log"
grep -E 'testWorkspaceShadowReplay.*passed' "$lab/tests.log" >/dev/null
echo "PASS: Swift NoticeLedger replay with result notices enabled and disabled."
