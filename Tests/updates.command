#!/bin/zsh
set -euo pipefail
cd -- "${0:A:h:h}"
signer="${GLIMMERCUE_SIGN_IDENTITY:?請指定與 UpdateSigning.cer 相同的測試簽署憑證}"
work=$(mktemp -d "${TMPDIR:-/tmp/}GlimmerCue-tests.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
arch=$(uname -m)
xcrun swiftc -swift-version 5 -target "$arch-apple-macos14.0" -parse-as-library DiscordMic.swift PetPlay.swift Tests/ControlsTests.swift -o "$work/controls"
"$work/controls"
node Tests/pad-controls.cjs
xcrun swiftc -swift-version 5 -target "$arch-apple-macos14.0" -parse-as-library Tests/UpdateTests.swift \
    PadPane.swift PadServer.swift PadPairing.swift PairingPasscode.swift DesktopDeck.swift DesktopPet.swift PetPlay.swift TextLyrics.swift \
    LyricsProviders.swift LyricsMatch.swift OBSControls.swift OBSLevels.swift OBSAccessibility.swift \
    OBSSettings.swift LyricsSource.swift DiscordMic.swift AwakePane.swift LaunchFavorites.swift ShortcutTool.swift \
    UpdateSupport.swift AppUpdater.swift PermissionsPane.swift -o "$work/tests"
xcrun swiftc -swift-version 5 -target "$arch-apple-macos14.0" -parse-as-library UpdateSupport.swift UpdateInstaller.swift -o "$work/helper"
"$work/tests" unit
python3 Tests/update_fixtures.py "$work/tests" "$work/helper" "$signer" "$@"
