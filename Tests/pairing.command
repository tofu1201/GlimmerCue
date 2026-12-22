#!/bin/zsh
# Runs without a signing certificate and does not touch the installed app.
set -euo pipefail
cd -- "${0:A:h:h}"
work=$(mktemp -d "${TMPDIR:-/tmp/}GlimmerCue-pairing.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
xcrun swiftc -swift-version 5 -target "$(uname -m)-apple-macos14.0" -parse-as-library \
    Tests/PairingTests.swift PadServer.swift PadPairing.swift PairingPasscode.swift ShortcutTool.swift -o "$work/pairing"
cp Pad.html NightStreet.js TouchIcon.png "$work/"
"$work/pairing" "$@"
node Tests/pad-controls.cjs
