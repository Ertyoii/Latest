#!/usr/bin/env bash
# Run the production AX code against an isolated, windowless AppKit child.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build/AppStoreProbe
xcrun swiftc -swift-version 6 -parse-as-library \
  -module-cache-path build/AppStoreProbe/ModuleCache \
  Latest/Platform/AppStore/AppStoreUpdateButton.swift \
  script/tests/AppStoreHandoffProbe.swift -o build/AppStoreProbe/Probe
exec build/AppStoreProbe/Probe
