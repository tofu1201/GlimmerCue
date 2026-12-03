import Foundation
import Darwin

@main struct UpdateInstaller {
    static func main() {
        guard CommandLine.arguments.count == 2 else { exit(2) }
        var status: Int32 = 0
        do {
            let job = try JSONDecoder().decode(UpdateJob.self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
            defer { cleanDownload(job) }
            do { try install(job) }
            catch {
                UpdateFiles.writeResult(.init(success: false, version: job.version, message: error.localizedDescription), to: URL(fileURLWithPath: job.resultFile))
                let original = URL(fileURLWithPath: job.previousExecutable).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                let deadline = ProcessInfo.processInfo.systemUptime + 15
                while executablePath(job.previousPID) == canonicalPath(job.previousExecutable) && ProcessInfo.processInfo.systemUptime < deadline {
                    Thread.sleep(forTimeInterval: 0.1)
                }
                _ = try? UpdateFiles.run("/usr/bin/open", ["-g", original.path, "--args", "--show-updates"])
                status = 1
            }
        } catch { status = 2 }
        exit(status)
    }

    static func executablePath(_ pid: pid_t) -> String? {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return nil }
        return canonicalPath(String(cString: path))
    }

    static func canonicalPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    static func install(_ job: UpdateJob) throws {
        let source = URL(fileURLWithPath: job.source), target = URL(fileURLWithPath: job.target)
        let parent = target.deletingLastPathComponent()
        guard target.lastPathComponent == "GlimmerCue.app", parent.isFileURL else {
            throw UpdateFailure(message: "更新安裝位置無效。")
        }
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let lock = open(parent.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard lock >= 0, flock(lock, LOCK_EX) == 0 else { throw UpdateFailure(message: "無法鎖定安裝目錄。") }
        defer { close(lock) }
        try UpdateFiles.validateApp(source, version: job.version, certificateHash: job.certificateHash)
        var existing = stat()
        let hasExisting = lstat(target.path, &existing) == 0
        if hasExisting {
            guard existing.st_mode & S_IFMT == S_IFDIR, existing.st_uid == getuid(),
                  Bundle(url: target)?.bundleIdentifier == UpdateFiles.bundleID else {
                throw UpdateFailure(message: "安裝位置已有其他項目，更新已停止。")
            }
        } else if errno != ENOENT { throw UpdateFailure(message: "無法讀取安裝位置。") }
        let deadline = ProcessInfo.processInfo.systemUptime + 15
        while executablePath(job.previousPID) == canonicalPath(job.previousExecutable) {
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw UpdateFailure(message: "GlimmerCue 尚未關閉，請稍後再更新。") }
            Thread.sleep(forTimeInterval: 0.1)
        }
        let stage = parent.appendingPathComponent(".GlimmerCue-update-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
        var keepRecovery = false
        defer { if !keepRecovery { try? FileManager.default.removeItem(at: stage) } }
        let prepared = stage.appendingPathComponent("GlimmerCue.app")
        try FileManager.default.copyItem(at: source, to: prepared)
        try UpdateFiles.validateApp(prepared, version: job.version, certificateHash: job.certificateHash)
        let operation = hasExisting ? RENAME_SWAP : RENAME_EXCL
        guard renamex_np(prepared.path, target.path, UInt32(operation)) == 0 else {
            throw UpdateFailure(message: "無法替換 App，原本版本已保留。")
        }
        UpdateFiles.writeResult(.init(success: true, version: job.version, message: "已更新至 GlimmerCue \(job.version)。"), to: URL(fileURLWithPath: job.resultFile))
        do {
            _ = try UpdateFiles.run("/usr/bin/open", ["-n", "-g", target.path, "--args", "--show-updates"])
            let executable = target.resolvingSymlinksInPath().appendingPathComponent("Contents/MacOS/MacHelper").path
            let launchDeadline = ProcessInfo.processInfo.systemUptime + 10
            var runningSince: Double?
            while true {
                let now = ProcessInfo.processInfo.systemUptime
                if isRunning(executable) {
                    if runningSince == nil { runningSince = now }
                    if now - runningSince! >= 1 { break }
                } else { runningSince = nil }
                guard ProcessInfo.processInfo.systemUptime < launchDeadline else { throw UpdateFailure(message: "新版未能啟動，已還原原本版本。") }
                Thread.sleep(forTimeInterval: 0.08)
            }
        } catch {
            if hasExisting, renamex_np(prepared.path, target.path, UInt32(RENAME_SWAP)) != 0 {
                keepRecovery = true
                throw UpdateFailure(message: "新版無法啟動，請從 \(prepared.path) 取回原本版本。")
            }
            if !hasExisting, !isRunning(target.appendingPathComponent("Contents/MacOS/MacHelper").path) {
                try? FileManager.default.removeItem(at: target)
            }
            throw error
        }
    }

    static func cleanDownload(_ job: UpdateJob) {
        let work = URL(fileURLWithPath: job.source).deletingLastPathComponent().deletingLastPathComponent()
        if work.lastPathComponent.hasPrefix("GlimmerCue-update-"),
           work.deletingLastPathComponent().resolvingSymlinksInPath() == FileManager.default.temporaryDirectory.resolvingSymlinksInPath() {
            try? FileManager.default.removeItem(at: work)
        }
    }

    static func isRunning(_ executable: String) -> Bool {
        var pids = [pid_t](repeating: 0, count: Int(proc_listallpids(nil, 0)) + 128)
        let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        guard count > 0 else { return false }
        let expected = canonicalPath(executable)
        return pids.prefix(Int(count)).contains { executablePath($0) == expected }
    }
}
