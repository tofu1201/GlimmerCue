#!/bin/zsh
set -euo pipefail
cd -- "${0:A:h}"

signer="${GLIMMERCUE_SIGN_IDENTITY:?請以 GLIMMERCUE_SIGN_IDENTITY 指定發行簽署憑證}"
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Info.plist)
output="${1:-$HOME/Downloads/GlimmerCue-$version}"
mkdir -p "$output"
output="${output:A}"
work=$(mktemp -d "${TMPDIR:-/tmp/}GlimmerCue-release.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT

for cpu in arm64 x86_64; do
    GLIMMERCUE_ARCH="$cpu" GLIMMERCUE_SIGN_IDENTITY="$signer" ./build.command "$work/$cpu"
done
mkdir -p "$work/package"
app="$work/package/GlimmerCue.app"
ditto "$work/arm64/GlimmerCue.app" "$app"
for executable in MacHelper GlimmerCueUpdater; do
    lipo -create "$work/arm64/GlimmerCue.app/Contents/MacOS/$executable" \
        "$work/x86_64/GlimmerCue.app/Contents/MacOS/$executable" -output "$app/Contents/MacOS/$executable"
    lipo "$app/Contents/MacOS/$executable" -verify_arch arm64 x86_64
done
codesign --force --sign "$signer" --timestamp=none --identifier local.tofu.GlimmerCueUpdater "$app/Contents/MacOS/GlimmerCueUpdater"
codesign --force --sign "$signer" --timestamp=none "$app"
codesign --verify --deep --strict "$app"
/usr/bin/ditto -c -k --keepParent --norsrc --noextattr "$app" "$work/GlimmerCue-macOS-universal.zip"
ln -s /Applications "$work/package/Applications"
hdiutil create -quiet -format UDZO -volname GlimmerCue -srcfolder "$work/package" "$work/GlimmerCue-macOS.dmg"
for artifact in GlimmerCue-macOS-universal.zip GlimmerCue-macOS.dmg; do
    mv -f "$work/$artifact" "$output/$artifact"
done
(
    cd "$output"
    shasum -a 256 GlimmerCue-macOS-universal.zip GlimmerCue-macOS.dmg > SHA256SUMS.txt
)
print "已建立 GlimmerCue $version 發行檔案：$output"
