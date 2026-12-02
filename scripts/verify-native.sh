#!/bin/bash
# Native Apple boundary, build, linkage, and Simulator signing verification.
set -euo pipefail
cd "$(dirname "$0")/.."
if [ "$#" -ne 0 ]; then
  echo "Usage: $0" >&2
  exit 2
fi
if [ "$(uname -s)" != Darwin ]; then
  echo "Native Apple checks require macOS." >&2
  exit 2
fi
results="$(python3 -I -B scripts/ios/ios_prepare_common.py tmp)/verify-native"
mkdir -p "$results"
exec 9>>"$(dirname "$results")/verify-native.lock"
python3 -I -c 'import fcntl; fcntl.flock(9, fcntl.LOCK_EX)'
status=0
logged() {
  local name="$1"; shift
  local log="$results/$name.log" result
  if "$@" >"$log" 2>&1; then
    printf '[%s] ok\n' "$name"
  else
    result=$?
    printf '[%s] failed (exit %s) %s\n' "$name" "$result" "$log" >&2
    awk 'tolower($0) ~ /error|fatal|failed/ {print; if (++count == 20) exit}' "$log" >&2
    return "$result"
  fi
}
arch="$(uname -m)"
settings=(-configuration Debug -sdk iphonesimulator -destination 'generic/platform=iOS Simulator'
  ARCHS="$arch" ONLY_ACTIVE_ARCH=YES
  CODE_SIGNING_ALLOWED=YES CODE_SIGNING_REQUIRED=YES CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM=)
logged source-scope python3 -I -B scripts/ios/check-source-scope.py || status=4
logged storage-schema python3 -I -B scripts/storage/generate-schema.py --check || status=4
logged sqlite-kernel python3 -I -B scripts/ios/prepare-ios-sqlite.py --target macos || exit 4
logged audio-kernel python3 -I -B scripts/ios/prepare-ios-audio-kernel.py --target "macos-$arch" --target "ios-simulator-$arch" || exit 4
logged video-kernel python3 -I -B scripts/ios/prepare-ios-video-kernel.py --target "macos-$arch" --target "ios-simulator-$arch" || exit 4
logged aether-kernel python3 -I -B scripts/ios/prepare-ios-aether-kernel.py --target "macos-$arch" --target "ios-simulator-$arch" || exit 4
logged sqlite-simulator python3 -I -B scripts/ios/prepare-ios-sqlite.py --target ios-simulator || exit 4
logged swift-build swift build --package-path native/MeowKit || status=4
# The App target cannot build against absent or stale runtime inputs.
logged runtime-inputs python3 -I -B scripts/ios/prepare-ios-runtime.py --sdk iphonesimulator --arch "$arch" || exit 4
logged app-build xcodebuild -project apps/ios/Meowfilm.xcodeproj -scheme Meowfilm "${settings[@]}" build || status=4
app="$(xcodebuild -project apps/ios/Meowfilm.xcodeproj -scheme Meowfilm "${settings[@]}" -showBuildSettings |
  awk -F' = ' '/^[[:space:]]+TARGET_BUILD_DIR = /{directory=$2}
    /^[[:space:]]+FULL_PRODUCT_NAME = /{name=$2}
    END {if (directory != "" && name != "") print directory "/" name}')"
if [ -z "$app" ]; then status=4
else
  logged aether-linkage python3 -I -B scripts/ios/prepare-ios-aether-kernel.py --target "ios-simulator-$arch" --verify-app "$app" || status=4
  logged simulator-signing python3 -I -B scripts/ios/check-simulator-signing.py "$app" || status=4
fi
if [ "$status" -eq 0 ]; then
  git_head="$(git rev-parse HEAD)"
  python3 -I -B - "$app" "$arch" "$git_head" <<'PY'
import importlib.util, json, plistlib, sys
from datetime import datetime, timezone
from pathlib import Path
root = Path.cwd()
spec = importlib.util.spec_from_file_location("ios_prepare_common", root / "scripts/ios/ios_prepare_common.py")
common = importlib.util.module_from_spec(spec); spec.loader.exec_module(common)
app = Path(sys.argv[1]).resolve(strict=True)
with (app / "Info.plist").open("rb") as stream: info = plistlib.load(stream)
executable = info["CFBundleExecutable"]
value = {"schemaVersion": 1, "app": str(app), "bundleId": info["CFBundleIdentifier"],
         "executableName": executable, "binarySha256": common.sha256(app / executable),
         "arch": sys.argv[2], "configuration": "Debug", "sdk": "iphonesimulator",
         "gitHead": sys.argv[3], "builtAt": datetime.now(timezone.utc).isoformat()}
common.write_json(common.output_path("tmp") / "verify-native/simulator-build.json", value)
PY
fi
exit "$status"
