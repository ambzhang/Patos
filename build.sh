#!/bin/bash
set -euo pipefail

source_directory="$(cd "$(dirname "$0")" && pwd)"
build_directory="${PATOS_BUILD_DIR:-$source_directory/build}"
app="$build_directory/Patos.app"
sdk="${PATOS_SDK_PATH:-$(xcrun --sdk macosx --show-sdk-path)}"
compiler="${PATOS_SWIFTC_PATH:-$(xcrun --find swiftc)}"
developer="$(xcode-select -p)"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$source_directory/LICENSE" "$app/Contents/Resources/"
cp "$source_directory/Resources/Info.plist" "$app/Contents/Info.plist"
cp "$source_directory/Resources/Patos.icns" "$source_directory/Resources/DuckPointer.png" \
  "$source_directory/Resources/RelayHelp.md" "$app/Contents/Resources/"
mkdir -p "$app/Contents/Resources/Relay"
cp "$source_directory/Relay/relay_delivery.py" "$source_directory/Relay/relay_files.py" "$source_directory/Relay/lan_relay.py" "$source_directory/Relay/host_connector.py" "$source_directory/Relay/deepseek_host.mjs" "$source_directory/Relay/desktop_setup.py" "$source_directory/Relay/desktop_bridge.py" "$source_directory/Relay/portable_mailbox.py" "$source_directory/Relay/portable_relay.py" \
  "$app/Contents/Resources/Relay/"
install -m 755 "$source_directory/Relay/patos" "$app/Contents/Resources/Relay/patos"

clang_options=()
if [[ -z "${PATOS_SWIFTC_PATH:-}" && "$developer" == */CommandLineTools ]]; then
  legacy_map="$developer/usr/include/swift/module.modulemap"
  explicit_map="$developer/usr/include/swift/bridging.modulemap"
  if grep -q 'module SwiftBridging' "$legacy_map" 2>/dev/null && grep -q 'module SwiftBridging' "$explicit_map" 2>/dev/null; then
    # Mask the obsolete implicit map in the compiler's virtual filesystem.
    python3 - "$build_directory" "$legacy_map" <<'PYTHON'
import json
from pathlib import Path
import sys
build = Path(sys.argv[1]).resolve()
legacy = Path(sys.argv[2])
empty = build / 'empty-swift-bridging.modulemap'
empty.write_text('// SwiftBridging is provided by bridging.modulemap.\n')
entry = {'type': 'file', 'name': legacy.name, 'external-contents': str(empty)}
overlay = {'version': 0, 'use-external-names': False,
           'roots': [{'type': 'directory', 'name': str(legacy.parent), 'contents': [entry]}]}
(build / 'sdk-overlay.json').write_text(json.dumps(overlay))
PYTHON
    overlay="$build_directory/sdk-overlay.json"
    clang_options=(-vfsoverlay "$overlay" -Xcc -ivfsoverlay -Xcc "$overlay")
  fi
fi

if [[ "${1:-}" == "--check-performance" ]]; then
  "$compiler" -sdk "$sdk" -module-cache-path "$build_directory/ModuleCache/performance" ${clang_options[@]+"${clang_options[@]}"} \
    -swift-version 5 -parse-as-library -O -D PATOS_PERFORMANCE_CHECK "$source_directory"/Sources/*.swift \
    "$source_directory/Checks/PatosPerformanceCheck.swift" -o "$build_directory/PatosPerformanceCheck"
  "$build_directory/PatosPerformanceCheck" "$source_directory/Checks/stream-fixture.py"
  exit 0
fi

if [[ "${1:-}" == "--check" ]]; then
  "$compiler" -sdk "$sdk" -module-cache-path "$build_directory/ModuleCache/check" ${clang_options[@]+"${clang_options[@]}"} \
    -swift-version 5 -parse-as-library "$source_directory/Sources/Domain.swift" \
    "$source_directory/Sources/AgentCLI.swift" "$source_directory/Sources/AgentProtocol.swift" \
    "$source_directory/Sources/DirectAPI.swift" "$source_directory/Sources/DesktopCommand.swift" \
    "$source_directory/Sources/ProjectArtifacts.swift" "$source_directory/Sources/TaskUpdates.swift" "$source_directory/Checks/PatosCheck.swift" \
    -o "$build_directory/PatosCheck"
  shift
  "$build_directory/PatosCheck" "$@"
  exit 0
fi

build_slice() {
  local architecture=$1
  "$compiler" -sdk "$sdk" -target "${architecture}-apple-macos13.0" \
    -module-cache-path "$build_directory/ModuleCache/$architecture" ${clang_options[@]+"${clang_options[@]}"} \
    -swift-version 5 -parse-as-library -O "$source_directory"/Sources/*.swift \
    -o "$build_directory/Patos-$architecture"
}

build_slice x86_64 &
intel_job=$!
build_slice arm64 &
apple_job=$!
intel_status=0
apple_status=0
wait "$intel_job" || intel_status=$?
wait "$apple_job" || apple_status=$?
if (( intel_status != 0 || apple_status != 0 )); then
  exit 1
fi

xcrun lipo -create "$build_directory/Patos-x86_64" "$build_directory/Patos-arm64" \
  -output "$app/Contents/MacOS/Patos"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
xcrun lipo -archs "$app/Contents/MacOS/Patos"
printf '%s\n' "$app"
