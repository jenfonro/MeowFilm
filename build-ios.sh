#!/usr/bin/env bash
# The iOS product build entry: build and verify in tmp/, then replace build/ios/.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$root"
if [ "$(uname -s)" != Darwin ]; then
  echo "iOS builds require macOS." >&2
  exit 2
fi

tmp="$(python3 -I -B scripts/ios/ios_prepare_common.py tmp)"
build="$(python3 -I -B scripts/ios/ios_prepare_common.py build)"
mkdir -p "$tmp"
exec 9>>"$tmp/build-ios.lock"
python3 -I -c 'import fcntl; fcntl.flock(9, fcntl.LOCK_EX)'
results="$tmp/build-ios"
mkdir -p "$results"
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
staging="$tmp/build-ios-$$"
previous=""
cleanup() {
  rm -rf "$staging"
  if [ -n "$previous" ]; then rm -rf "$previous"; fi
}
trap cleanup EXIT
mkdir "$staging"

logged audio-kernel python3 -I -B scripts/ios/prepare-ios-audio-kernel.py --target ios-arm64
logged video-kernel python3 -I -B scripts/ios/prepare-ios-video-kernel.py --target ios-arm64
logged aether-kernel python3 -I -B scripts/ios/prepare-ios-aether-kernel.py --target ios-arm64
logged runtime-inputs python3 -I -B scripts/ios/prepare-ios-runtime.py --sdk iphoneos --arch arm64

settings=(
  -project apps/ios/Meowfilm.xcodeproj
  -scheme Meowfilm
  -configuration Release
  -sdk iphoneos
  -destination 'generic/platform=iOS'
  ARCHS=arm64 ONLY_ACTIVE_ARCH=NO
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO
  CODE_SIGN_IDENTITY= DEVELOPMENT_TEAM=
)
xcodebuild -version > "$staging/toolchain.txt"
logged app-build xcodebuild "${settings[@]}" build
app="$(xcodebuild "${settings[@]}" -showBuildSettings |
  awk -F' = ' '/^[[:space:]]+TARGET_BUILD_DIR = /{directory=$2}
    /^[[:space:]]+FULL_PRODUCT_NAME = /{name=$2}
    END {if (directory != "" && name != "") print directory "/" name}')"
if [ -z "$app" ]; then
  echo "Unable to locate the built app." >&2
  exit 4
fi
logged aether-linkage python3 -I -B scripts/ios/prepare-ios-aether-kernel.py --target ios-arm64 --verify-app "$app"
logged package python3 -I -B scripts/ios/package-beta-ios.py "$app" "$staging"

mkdir -p "$(dirname "$build")"
if [ -e "$build" ]; then
  previous="$tmp/build-ios-previous-$$"
  mv "$build" "$previous"
fi
if ! mv "$staging/build" "$build"; then
  if [ -n "$previous" ]; then mv "$previous" "$build"; previous=""; fi
  exit 5
fi
printf 'BUILD=%s\n' "$build"
