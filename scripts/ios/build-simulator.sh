#!/bin/bash
# Incremental iOS Simulator build and artifact metadata.
set -euo pipefail
cd "$(dirname "$0")/../.."
if [ "$#" -ne 0 ]; then echo "Usage: $0" >&2; exit 2; fi
if [ "$(uname -s)" != Darwin ]; then echo "iOS Simulator build requires macOS." >&2; exit 2; fi
results="$(python3 -I -B scripts/ios/ios_prepare_common.py tmp)/verify-native"
mkdir -p "$results"
exec 9>>"$(dirname "$results")/verify-native.lock"
python3 -I -c 'import fcntl; fcntl.flock(9, fcntl.LOCK_EX)'
arch="$(uname -m)"
settings=(-configuration Debug -sdk iphonesimulator -destination 'generic/platform=iOS Simulator' ARCHS="$arch" ONLY_ACTIVE_ARCH=YES CODE_SIGNING_ALLOWED=YES CODE_SIGNING_REQUIRED=YES CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM=)
python3 -I -B scripts/ios/check-source-scope.py
python3 -I -B scripts/storage/generate-schema.py --check
python3 -I -B scripts/ios/prepare-ios-audio-kernel.py --target "ios-simulator-$arch"
python3 -I -B scripts/ios/prepare-ios-video-kernel.py --target "ios-simulator-$arch"
python3 -I -B scripts/ios/prepare-ios-aether-kernel.py --target "ios-simulator-$arch"
python3 -I -B scripts/ios/prepare-ios-sqlite.py --target ios-simulator
python3 -I -B scripts/ios/prepare-ios-runtime.py --sdk iphonesimulator --arch "$arch"
xcodebuild -project apps/ios/Meowfilm.xcodeproj -scheme Meowfilm "${settings[@]}" build
app="$(xcodebuild -project apps/ios/Meowfilm.xcodeproj -scheme Meowfilm "${settings[@]}" -showBuildSettings | awk -F' = ' '/^[[:space:]]+TARGET_BUILD_DIR = /{directory=$2} /^[[:space:]]+FULL_PRODUCT_NAME = /{name=$2} END {if (directory && name) print directory "/" name}')"
[ -n "$app" ] || { echo 'Unable to locate Simulator app.' >&2; exit 4; }
python3 -I -B scripts/ios/prepare-ios-aether-kernel.py --target "ios-simulator-$arch" --verify-app "$app"
python3 -I -B scripts/ios/check-simulator-signing.py "$app"
git_head="$(git rev-parse HEAD)"
python3 -I -B - "$app" "$arch" "$git_head" <<'PY'
import importlib.util, plistlib, sys
from datetime import datetime, timezone
from pathlib import Path
root=Path.cwd(); spec=importlib.util.spec_from_file_location("ios_prepare_common", root/"scripts/ios/ios_prepare_common.py"); common=importlib.util.module_from_spec(spec); spec.loader.exec_module(common)
app=Path(sys.argv[1]).resolve(strict=True)
with (app/"Info.plist").open("rb") as stream: info=plistlib.load(stream)
exe=info["CFBundleExecutable"]
value={"schemaVersion":1,"app":str(app),"bundleId":info["CFBundleIdentifier"],"executableName":exe,"binarySha256":common.sha256(app/exe),"arch":sys.argv[2],"configuration":"Debug","sdk":"iphonesimulator","gitHead":sys.argv[3],"builtAt":datetime.now(timezone.utc).isoformat()}
common.write_json(common.output_path("tmp")/"verify-native/simulator-build.json", value)
print(f"APP={app}"); print(f"BINARY_SHA256={value['binarySha256']}"); print("METADATA=tmp/verify-native/simulator-build.json")
PY
