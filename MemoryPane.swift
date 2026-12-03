import AppKit
import Darwin
import SwiftUI

private struct MemoryApp: Identifiable, Sendable {
    let id: String
    let name: String
    var bytes: UInt64 = 0
    var processes = 0
}

private struct MemoryAppCatalog: Sendable {
    var namesByPath: [String: String] = [:]
    var pathsByPID: [pid_t: String] = [:]

    @MainActor static func current() -> Self {
        var catalog = Self()
        for app in NSWorkspace.shared.runningApplications {
            guard let url = app.bundleURL, url.pathExtension.lowercased() == "app" else { continue }
            let path = url.resolvingSymlinksInPath().path
            let isUserAccessory = app.activationPolicy == .accessory && !path.contains("/System/Library/")
            guard app.activationPolicy == .regular || isUserAccessory else { continue }
            guard let root = outerBundle(path + "/"), root == path else { continue }
            catalog.pathsByPID[app.processIdentifier] = root
            catalog.namesByPath[root] = app.localizedName ?? url.deletingPathExtension().lastPathComponent
        }
        return catalog
    }

    static func outerBundle(_ path: String) -> String? {
        guard let range = path.range(of: ".app/", options: .caseInsensitive) else { return nil }
        return String(path[..<path.index(before: range.upperBound)])
    }
}

private enum MemoryPressure: Int32 {
    case normal = 1, warning = 2, critical = 4

    var text: String {
        switch self {
        case .normal: return "正常"
        case .warning: return "偏高"
        case .critical: return "嚴重"
        }
    }

    var color: Color {
        switch self {
        case .normal: return .green
        case .warning: return .orange
        case .critical: return .red
        }
    }
}

private struct MemoryReading: Sendable {
    let time: Date
    let pressure: MemoryPressure?
    let swapUsed: UInt64?
    let apps: [MemoryApp]
    let processListAvailable: Bool

    static func take(_ catalog: MemoryAppCatalog) -> Self {
        var level: Int32 = 0
        var levelSize = MemoryLayout.size(ofValue: level)
        let pressureResult = sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &levelSize, nil, 0)
        var swap = xsw_usage()
        var swapSize = MemoryLayout.size(ofValue: swap)
        let swapResult = sysctlbyname("vm.swapusage", &swap, &swapSize, nil, 0)
        let pids = userPIDs()
        var totals: [String: MemoryApp] = [:]
        var buffer = [CChar](repeating: 0, count: 4096)

        for pid in pids ?? [] {
            var root = catalog.pathsByPID[pid]
            if root == nil {
                let count = proc_pidpath(pid, &buffer, UInt32(buffer.count))
                guard count > 0 else { continue }
                root = MemoryAppCatalog.outerBundle(String(cString: buffer))
            }
            guard let root, let name = catalog.namesByPath[root] else { continue }
            var usage = rusage_info_v2()
            let status = withUnsafeMutablePointer(to: &usage) { info in
                info.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(pid, RUSAGE_INFO_V2, $0)
                }
            }
            guard status == 0 else { continue }
            var app = totals[root] ?? MemoryApp(id: root, name: name)
            app.bytes += usage.ri_phys_footprint
            app.processes += 1
            totals[root] = app
        }
        let sorted = totals.values.sorted { lhs, rhs in
            if lhs.bytes == rhs.bytes { return lhs.id < rhs.id }
            return lhs.bytes > rhs.bytes
        }
        return Self(time: Date(), pressure: pressureResult == 0 ? MemoryPressure(rawValue: level) : nil,
                    swapUsed: swapResult == 0 ? swap.xsu_used : nil, apps: sorted,
                    processListAvailable: pids != nil)
    }

    private static func userPIDs() -> [pid_t]? {
        let filter = UInt32(PROC_UID_ONLY)
        let uid = getuid()
        let estimate = proc_listpids(filter, uid, nil, 0)
        guard estimate > 0 else { return nil }
        let stride = MemoryLayout<pid_t>.stride
        var capacity = Int(estimate) / stride + 64
        // New processes can appear between the size query and the actual read.
        for _ in 0..<3 {
            var list = [pid_t](repeating: 0, count: capacity)
            let count = list.withUnsafeMutableBytes { buf in
                proc_listpids(filter, uid, buf.baseAddress, Int32(buf.count))
            }
            guard count > 0 else { return nil }
            if Int(count) < capacity * stride {
                return list.prefix(Int(count) / stride).filter { $0 > 0 }
            }
            capacity *= 2
        }
        return nil
    }
}

struct MemoryPane: View {
    @State private var reading: MemoryReading?
    @State private var refreshing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("記憶體壓力").font(.subheadline).foregroundStyle(.secondary)
                    HStack(spacing: 7) {
                        Circle().fill(reading?.pressure?.color ?? .secondary).frame(width: 9, height: 9)
                        Text(reading?.pressure?.text ?? (reading == nil ? "讀取中" : "無法讀取"))
                            .font(.title2.weight(.semibold))
                    }
                }
                Divider().frame(height: 32)
                VStack(alignment: .leading, spacing: 5) {
                    Text("已用交換空間").font(.subheadline).foregroundStyle(.secondary)
                    Text(reading?.swapUsed.map(formattedBytes) ?? (reading == nil ? "—" : "無法讀取"))
                        .font(.title2.weight(.semibold)).monospacedDigit()
                }
                Spacer()
                Button {
                    Task { await refresh() }
                } label: {
                    Label("重新整理", systemImage: "arrow.clockwise")
                }
                .disabled(refreshing)
            }
            HStack {
                Text("App 記憶體用量").font(.headline)
                Spacer()
                if let reading {
                    Text("更新於 \(reading.time.formatted(date: .omitted, time: .standard))")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let reading, !reading.apps.isEmpty {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(reading.apps) { app in
                            HStack(spacing: 10) {
                                Image(nsImage: NSWorkspace.shared.icon(forFile: app.id))
                                    .resizable().frame(width: 24, height: 24).accessibilityHidden(true)
                                Text(app.name).lineLimit(1)
                                Text("\(app.processes) 個程序").font(.caption).foregroundStyle(.secondary)
                                Spacer()
                                Text(formattedBytes(app.bytes)).monospacedDigit()
                            }
                            .padding(.vertical, 5)
                            .accessibilityElement(children: .combine)
                            if app.id != reading.apps.last?.id { Divider() }
                        }
                    }
                }
            } else if let reading {
                Text(reading.processListAvailable ? "目前沒有可量測的 App。" : "無法讀取程序清單，請再按一次「重新整理」。")
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView("正在讀取記憶體用量…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Text("用量包含可歸屬於各 App 的輔助程序。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .task { if reading == nil { await refresh() } }
    }

    @MainActor private func refresh() async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        let catalog = MemoryAppCatalog.current()
        reading = await Task.detached(priority: .utility) { MemoryReading.take(catalog) }.value
    }

    private func formattedBytes(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
    }
}
