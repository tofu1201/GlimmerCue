#!/bin/zsh
set -euo pipefail
cd -- "${0:A:h}"

install_dir="${1:-$HOME/Applications}"
mkdir -p "$install_dir"
stage=$(mktemp -d "$install_dir/.GlimmerCue.XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT
app="$stage/GlimmerCue.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
arch="${GLIMMERCUE_ARCH:-$(uname -m)}"
xcrun swiftc -swift-version 5 -O -parse-as-library -target "$arch-apple-macos14.0" \
    MacHelperApp.swift PadPane.swift PadServer.swift PadPairing.swift PairingPasscode.swift DesktopDeck.swift DesktopPet.swift PetPlay.swift TextLyrics.swift LyricsProviders.swift LyricsMatch.swift OBSControls.swift OBSLevels.swift OBSAccessibility.swift OBSSettings.swift LyricsSource.swift DiscordMic.swift MemoryPane.swift DownloadsPane.swift AwakePane.swift LaunchFavorites.swift ShortcutTool.swift UpdateSupport.swift AppUpdater.swift PermissionsPane.swift \
    -o "$app/Contents/MacOS/MacHelper"
xcrun swiftc -swift-version 5 -O -parse-as-library -target "$arch-apple-macos14.0" \
    UpdateSupport.swift UpdateInstaller.swift -o "$app/Contents/MacOS/GlimmerCueUpdater"
cp Info.plist "$app/Contents/Info.plist"
cp MacHelper.icns MenuMarkTemplate.pdf TouchIcon.png Pad.html NightStreet.js UpdateSigning.cer "$app/Contents/Resources/"

target="$install_dir/GlimmerCue.app"
/usr/bin/swift - "$target" "$app" <<'SWIFT'
import Darwin
import Foundation
import Security
import CryptoKit

let target = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
let staged = URL(fileURLWithPath: CommandLine.arguments[2]).standardizedFileURL
let parent = target.deletingLastPathComponent()
let legacy = parent.appendingPathComponent("Mac 小幫手.app")
let bundleID = "local.tofu.MacHelper"

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

func executablePath(_ app: URL) -> String {
    app.resolvingSymlinksInPath().appendingPathComponent("Contents/MacOS/MacHelper").path
}

func matches(_ pid: pid_t, _ paths: Set<String>) -> Bool {
    var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
    return proc_pidpath(pid, &path, UInt32(path.count)) > 0 && paths.contains(String(cString: path))
}

func processes(at paths: Set<String>) -> [pid_t] {
    var ids = [pid_t](repeating: 0, count: Int(proc_listallpids(nil, 0)) + 128)
    let count = proc_listallpids(&ids, Int32(ids.count * MemoryLayout<pid_t>.stride))
    guard count > 0 else { fail("無法檢查 GlimmerCue 的執行狀態。") }
    return ids.prefix(Int(count)).filter { matches($0, paths) }
}

func wasServingIPad(_ ids: [pid_t]) -> Bool {
    guard !ids.isEmpty else { return false }
    let check = Process()
    check.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
    check.arguments = ["-nP", "-a", "-p", ids.map(String.init).joined(separator: ","),
                       "-iTCP", "-sTCP:LISTEN", "-t"]
    check.standardOutput = FileHandle.nullDevice
    do { try check.run() } catch { fail("無法檢查 iPad 控制板狀態。") }
    check.waitUntilExit()
    return check.terminationStatus == 0
}

func reopen(_ app: URL, pairIPad: Bool) {
    let paths: Set<String> = [executablePath(app)]
    if !processes(at: paths).isEmpty { return }
    let command = Process()
    command.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    command.arguments = ["-n", "-g", app.path, "--args", "--background"] + (pairIPad ? ["--pair-ipad"] : [])
    do { try command.run() } catch { fail("無法重新開啟：\(target.path)") }
    command.waitUntilExit()
    guard command.terminationStatus == 0 else { fail("無法重新開啟：\(target.path)") }
    let deadline = ProcessInfo.processInfo.systemUptime + 5
    while processes(at: paths).isEmpty {
        guard ProcessInfo.processInfo.systemUptime < deadline else { fail("未能確認 GlimmerCue 已重新開啟。") }
        Thread.sleep(forTimeInterval: 0.08)
    }
}

// Serialize changes to this installation. The directory lock leaves no extra files.
let lock = open(parent.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
guard lock >= 0, flock(lock, LOCK_EX) == 0 else { fail("無法鎖定安裝目錄。") }
defer { close(lock) }

// Read and sign inside the lock so concurrent installers inherit the same identity.
func installedApp(_ url: URL) -> Bool {
    var info = stat()
    guard lstat(url.path, &info) == 0 else {
        if errno == ENOENT { return false }
        fail("無法讀取安裝位置：\(url.path)")
    }
    let ours = info.st_mode & S_IFMT == S_IFDIR && Bundle(url: url)?.bundleIdentifier == bundleID
        && Bundle(url: url)?.executableURL?.lastPathComponent == "MacHelper"
    if !ours && url == target { fail("安裝位置已有其他項目：\(url.path)") }
    return ours
}

func inheritedSigner(_ bundle: URL) -> String {
    var code: SecStaticCode?
    var info: CFDictionary?
    guard SecStaticCodeCreateWithPath(bundle as CFURL, [], &code) == errSecSuccess, let code,
          SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
          let details = info as? [String: Any] else {
        fail("無法讀取既有簽章。可用 GLIMMERCUE_SIGN_IDENTITY 指定簽署身分。")
    }
    if let certificate = (details[kSecCodeInfoCertificates as String] as? [SecCertificate])?.first {
        let digest = Insecure.SHA1.hash(data: SecCertificateCopyData(certificate) as Data)
        return digest.map { String(format: "%02X", $0) }.joined()
    }
    guard let flags = details[kSecCodeInfoFlags as String] as? NSNumber,
          flags.uint32Value & SecCodeSignatureFlags.adhoc.rawValue != 0 else {
        fail("既有版本未提供可沿用的簽章。可用 GLIMMERCUE_SIGN_IDENTITY 指定簽署身分。")
    }
    return "-"
}

func codesign(_ arguments: [String]) {
    let command = Process()
    command.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
    command.arguments = arguments
    do { try command.run() } catch { fail("無法執行 codesign。") }
    command.waitUntilExit()
    guard command.terminationStatus == 0 else { fail("簽章失敗，已保留原本的安裝。") }
}

let hasTarget = installedApp(target)
let hasLegacy = installedApp(legacy)
let existing = hasTarget ? target : hasLegacy ? legacy : nil
let override = ProcessInfo.processInfo.environment["GLIMMERCUE_SIGN_IDENTITY"] ?? ""
let signer = override.isEmpty ? (existing.map(inheritedSigner) ?? "-") : override
codesign(["--force", "--sign", signer, "--timestamp=none", "--identifier", "local.tofu.GlimmerCueUpdater", staged.appendingPathComponent("Contents/MacOS/GlimmerCueUpdater").path])
codesign(["--force", "--sign", signer, "--timestamp=none", staged.path])
codesign(["--verify", "--deep", "--strict", "-R=identifier \"\(bundleID)\"", staged.path])

let paths = Set(([hasTarget ? target : nil, hasLegacy ? legacy : nil] as [URL?]).compactMap { $0 }.map(executablePath))
let previous = paths.isEmpty ? [] : processes(at: paths)
let pairIPad = wasServingIPad(previous)
for pid in previous where matches(pid, paths) {
    if kill(pid, SIGTERM) != 0 && errno != ESRCH { fail("無法關閉舊版。") }
}
if !previous.isEmpty {
    let deadline = ProcessInfo.processInfo.systemUptime + 5
    while !processes(at: paths).isEmpty {
        guard ProcessInfo.processInfo.systemUptime < deadline else { fail("舊版仍在執行，更新已中止。") }
        Thread.sleep(forTimeInterval: 0.08)
    }
}

// Move the old name first. An interrupted migration still leaves one launchable app.
var destinationExists = hasTarget
if hasLegacy && !hasTarget {
    guard renamex_np(legacy.path, target.path, UInt32(RENAME_EXCL)) == 0 else {
        if !previous.isEmpty { reopen(legacy, pairIPad: pairIPad) }
        fail("無法將舊版移至 \(target.path)。")
    }
    destinationExists = true
}
let operation = destinationExists ? RENAME_SWAP : RENAME_EXCL
guard renamex_np(staged.path, target.path, UInt32(operation)) == 0 else {
    var recovery = target
    if hasLegacy && !hasTarget && renamex_np(target.path, legacy.path, UInt32(RENAME_EXCL)) == 0 { recovery = legacy }
    if !previous.isEmpty { reopen(recovery, pairIPad: pairIPad) }
    fail("無法安裝 GlimmerCue，既有程式仍可使用。")
}
if hasLegacy && hasTarget {
    let retired = staged.deletingLastPathComponent().appendingPathComponent("retired.app")
    guard renamex_np(legacy.path, retired.path, UInt32(RENAME_EXCL)) == 0 else {
        if !previous.isEmpty { reopen(target, pairIPad: pairIPad) }
        fail("GlimmerCue 已安裝，但無法移除舊版名稱。")
    }
}
if !previous.isEmpty { reopen(target, pairIPad: pairIPad) }
SWIFT
print "已安裝 $target"
