import AppKit
import Darwin
import SwiftUI

struct DownloadFile: Identifiable, Sendable {
    let url: URL
    let relativePath: String
    let allocatedBytes: Int64
    var id: URL { url }

    func comesBefore(_ other: DownloadFile) -> Bool {
        if allocatedBytes != other.allocatedBytes { return allocatedBytes > other.allocatedBytes }
        return relativePath.utf8.lexicographicallyPrecedes(other.relativePath.utf8)
    }
}

struct DownloadScan: Sendable {
    var largest: [DownloadFile] = []
    var regularFileCount = 0
    var unreadableCount = 0
}

enum DownloadScanner {
    enum Failure: LocalizedError {
        case unavailable, unsupported

        var errorDescription: String? {
            switch self {
            case .unavailable: return "無法讀取這個資料夾。請用「選擇資料夾」重新選取。"
            case .unsupported: return "請選擇本機磁碟上已下載的一般資料夾。"
            }
        }
    }

    static func scan(_ root: URL, limit: Int = 20) throws -> DownloadScan {
        try Task.checkCancellation()
        let root = root.standardizedFileURL
        var rootStatus = stat()
        guard lstat(root.path, &rootStatus) == 0 else { throw Failure.unavailable }
        guard rootStatus.st_mode & S_IFMT == S_IFDIR, rootStatus.st_flags & UInt32(SF_DATALESS) == 0,
              !root.lastPathComponent.hasSuffix(".icloud") else { throw Failure.unsupported }
        let rootValues = try root.resourceValues(forKeys: [.isPackageKey, .volumeIsLocalKey])
        guard rootValues.isPackage != true, rootValues.volumeIsLocal == true else {
            throw Failure.unsupported
        }

        let manager = FileManager.default
        var result = DownloadScan()
        var pending = [(url: root, relativePath: "")]
        while let directory = pending.popLast() {
            try Task.checkCancellation()
            var directoryStatus = stat()
            guard lstat(directory.url.path, &directoryStatus) == 0,
                  directoryStatus.st_mode & S_IFMT == S_IFDIR,
                  directoryStatus.st_dev == rootStatus.st_dev,
                  directoryStatus.st_flags & UInt32(SF_DATALESS) == 0 else {
                if directory.relativePath.isEmpty { throw Failure.unavailable }
                result.unreadableCount += 1
                continue
            }
            let children: [URL]
            do {
                children = try manager.contentsOfDirectory(at: directory.url, includingPropertiesForKeys: nil)
            } catch {
                if directory.relativePath.isEmpty { throw Failure.unavailable }
                result.unreadableCount += 1
                continue
            }
            for url in children {
                try Task.checkCancellation()
                var status = stat()
                guard lstat(url.path, &status) == 0 else {
                    result.unreadableCount += 1
                    continue
                }
                let name = url.lastPathComponent
                guard status.st_dev == rootStatus.st_dev, status.st_flags & UInt32(SF_DATALESS) == 0,
                      !name.hasSuffix(".icloud") else { continue }
                let relativePath = directory.relativePath.isEmpty ? name : directory.relativePath + "/" + name
                switch status.st_mode & S_IFMT {
                case S_IFDIR:
                    do {
                        if try url.resourceValues(forKeys: [.isPackageKey]).isPackage != true {
                            pending.append((url, relativePath))
                        }
                    } catch {
                        result.unreadableCount += 1
                    }
                case S_IFREG:
                    result.regularFileCount += 1
                    guard limit > 0 else { continue }
                    let file = DownloadFile(url: url, relativePath: relativePath,
                                            allocatedBytes: Int64(status.st_blocks) * 512)
                    if result.largest.count == limit, let last = result.largest.last,
                       !file.comesBefore(last) { continue }
                    let index = result.largest.firstIndex { file.comesBefore($0) } ?? result.largest.endIndex
                    result.largest.insert(file, at: index)
                    if result.largest.count > limit { result.largest.removeLast() }
                default:
                    continue
                }
            }
        }
        try Task.checkCancellation()
        return result
    }
}

struct DownloadsPane: View {
    private struct Request: Identifiable {
        let id = UUID()
        let folder: URL
    }

    @State private var request: Request?
    @State private var result: DownloadScan?
    @State private var message: String?
    @State private var folderName = ""
    @State private var scanning = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button("掃描下載項目") {
                    if let folder = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first {
                        begin(folder)
                    }
                }
                .buttonStyle(.borderedProminent)
                Button("選擇資料夾…", action: chooseFolder)
                if scanning {
                    ProgressView().controlSize(.small)
                    Button("取消") {
                        request = nil
                        scanning = false
                        message = "已取消掃描。"
                    }
                }
            }
            if scanning {
                Text("正在掃描「\(folderName)」…").foregroundStyle(.secondary)
            } else if let message {
                Text(message).foregroundStyle(.secondary)
            } else if let result {
                Text("「\(folderName)」共 \(result.regularFileCount) 個檔案")
                    .font(.headline).lineLimit(1).truncationMode(.middle)
                if result.unreadableCount > 0 {
                    Text("有 \(result.unreadableCount) 個項目無法讀取，以下為部分結果。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if result.largest.isEmpty {
                    Text("沒有可列出的本機檔案。").foregroundStyle(.secondary)
                } else {
                    Text("依磁碟占用排序，最多顯示 20 個檔案。").font(.caption).foregroundStyle(.secondary)
                    List(result.largest) { file in
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: file.url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                                if let separator = file.relativePath.lastIndex(of: "/") {
                                    Text(verbatim: String(file.relativePath[..<separator]))
                                        .font(.caption).foregroundStyle(.secondary)
                                        .lineLimit(1).truncationMode(.middle)
                                }
                            }
                            Spacer(minLength: 4)
                            Text(ByteCountFormatter.string(fromByteCount: file.allocatedBytes, countStyle: .file))
                                .font(.callout).monospacedDigit()
                            Button {
                                NSWorkspace.shared.activateFileViewerSelecting([file.url])
                            } label: {
                                Image(systemName: "magnifyingglass")
                            }
                            .buttonStyle(.borderless)
                            .help("在 Finder 中顯示")
                            .accessibilityLabel("在 Finder 中顯示 \(file.url.lastPathComponent)")
                        }
                    }
                    .listStyle(.inset)
                }
            } else {
                Text("選擇資料夾，查看哪些檔案最占空間。").foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: request?.id) {
            guard let current = request else { return }
            let access = current.folder.startAccessingSecurityScopedResource()
            defer { if access { current.folder.stopAccessingSecurityScopedResource() } }
            do {
                let output = try await withThrowingTaskGroup(of: DownloadScan.self) { tasks in
                    tasks.addTask(priority: .utility) { try DownloadScanner.scan(current.folder) }
                    guard let first = try await tasks.next() else { throw CancellationError() }
                    return first
                }
                guard !Task.isCancelled, request?.id == current.id else { return }
                result = output
            } catch {
                guard !Task.isCancelled, request?.id == current.id else { return }
                message = (error as? DownloadScanner.Failure)?.errorDescription ??
                    "無法讀取這個資料夾。請用「選擇資料夾」重新選取。"
            }
            scanning = false
        }
        .onDisappear {
            request = nil
            if scanning { message = "已取消掃描。" }
            scanning = false
        }
    }

    private func begin(_ folder: URL) {
        folderName = folder.lastPathComponent.isEmpty ? "/" : folder.lastPathComponent
        result = nil
        message = nil
        scanning = true
        request = Request(folder: folder)
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "掃描"
        if panel.runModal() == .OK, let folder = panel.url { begin(folder) }
    }
}
