#!/bin/bash
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
baseline="${1:-4d4a71271cd32430111fcd89929a3b25ce594fa4}"
out="${BENCH_OUTPUT:-$(mktemp -d "${TMPDIR:-/tmp}/zap-perf.XXXXXX")}"
mkdir -p "$out"
out="$(cd "$out" && pwd)"
mkdir "$out/before"
git -C "$repo" archive "$baseline" | tar -x -C "$out/before"
cp "$repo/ZapTests/PerformanceBaselineTests.swift" "$out/before/ZapTests/"

options=(-scheme Zap -configuration Release -destination 'platform=macOS'
    -parallel-testing-enabled NO ENABLE_TESTABILITY=YES CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH=YES)
if [[ -n "${BENCH_PACKAGES:-}" ]]; then
    options+=(-clonedSourcePackagesDirPath "$BENCH_PACKAGES" -disableAutomaticPackageResolution)
fi

printf 'Baseline %s\nLogs and xcresult bundles %s\n' "$(git -C "$repo" rev-parse "$baseline")" "$out"
sw_vers
xcodebuild -version

build() {
    local group="$1" source="$2"
    if ! xcodebuild build-for-testing -project "$source/Zap.xcodeproj" "${options[@]}" \
        -derivedDataPath "$out/$group-build" >"$out/$group-build.log" 2>&1; then
        tail -50 "$out/$group-build.log"
        return 1
    fi
}

run() {
    local group="$1" source="$2" pass="$3"
    local log="$out/$group-$pass.log"
    if ! xcodebuild test-without-building -project "$source/Zap.xcodeproj" "${options[@]}" \
        -derivedDataPath "$out/$group-build" -only-testing:ZapTests/PerformanceBaselineTests \
        -resultBundlePath "$out/$group-$pass.xcresult" >"$log" 2>&1; then
        tail -50 "$log"
        return 1
    fi
    printf '\n%s %s\n' "$group" "$pass"
    rg 'ZAP_BENCH|skipped' "$log"
}

build before "$out/before"
build after "$repo"
run before "$out/before" 1
run after "$repo" 1
run after "$repo" 2
run before "$out/before" 2
