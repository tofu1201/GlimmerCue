import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class LaunchFavorites: ObservableObject {
    enum Kind: String, Codable { case app, folder }
    struct Item: Identifiable, Codable {
        let id: UUID
        var name: String
        let kind: Kind
        fileprivate let inode: UInt64
        fileprivate let volume: String?
        fileprivate var bookmark: Data
    }
    @Published private(set) var items: [Item]
    private(set) var revision = UUID().uuidString
    private let defaults: UserDefaults
    private static let key = "PadLaunchFavorites"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        items = defaults.data(forKey: Self.key).flatMap { try? PropertyListDecoder().decode([Item].self, from: $0) } ?? []
    }

    private func save(changed: Bool = true) {
        if changed { revision = UUID().uuidString }
        if let data = try? PropertyListEncoder().encode(items) { defaults.set(data, forKey: Self.key) }
    }

    private func metadata(_ url: URL) -> (kind: Kind, inode: UInt64, volume: String?)? {
        guard url.isFileURL, !url.pathComponents.contains(".Trash"), !url.pathComponents.contains(".Trashes"),
              let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey, .isApplicationKey, .volumeUUIDStringKey]),
              values.isDirectory == true else { return nil }
        let kind: Kind
        if values.isApplication == true && url.pathExtension.lowercased() == "app" { kind = .app }
        else if values.isPackage == false { kind = .folder }
        else { return nil }
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        return (kind, UInt64(info.st_ino), values.volumeUUIDString)
    }

    func add(_ selection: URL) throws {
        let url = selection.standardizedFileURL.resolvingSymlinksInPath()
        guard let meta = metadata(url) else { throw CocoaError(.fileReadUnsupportedScheme) }
        if items.contains(where: { $0.inode == meta.inode && $0.volume == meta.volume && resolve($0)?.path == url.path }) { return }
        let data = try url.bookmarkData()
        items.append(Item(id: UUID(), name: FileManager.default.displayName(atPath: url.path), kind: meta.kind,
                          inode: meta.inode, volume: meta.volume, bookmark: data))
        save()
    }

    private func resolve(_ item: Item) -> URL? {
        var stale = false
        guard let bookmarked = try? URL(resolvingBookmarkData: item.bookmark, options: [.withoutUI, .withoutMounting],
                                        relativeTo: nil, bookmarkDataIsStale: &stale) else { return nil }
        let url = bookmarked.standardizedFileURL.resolvingSymlinksInPath()
        guard let current = metadata(url), current.kind == item.kind, current.inode == item.inode,
              current.volume == item.volume else { return nil }
        if stale, let renewed = try? url.bookmarkData(), let index = items.firstIndex(where: { $0.id == item.id }) {
            items[index].bookmark = renewed
            save(changed: false)
        }
        return url
    }

    func rename(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = items.firstIndex(where: { $0.id == id }), items[index].name != trimmed else { return }
        items[index].name = trimmed
        save()
    }

    func move(_ id: UUID, by distance: Int) {
        guard distance == -1 || distance == 1, let index = items.firstIndex(where: { $0.id == id }) else { return }
        let target = index + distance
        guard items.indices.contains(target) else { return }
        items.swapAt(index, target)
        save()
    }

    func remove(_ id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items.remove(at: index)
        save()
    }

    func snapshot() -> [[String: Any]] {
        items.map { item in
            ["id": item.id.uuidString, "name": item.name, "kind": item.kind.rawValue, "available": resolve(item) != nil]
        }
    }

    func open(_ id: UUID) async -> Bool {
        guard let item = items.first(where: { $0.id == id }), let url = resolve(item) else { return false }
        do {
            let configuration = NSWorkspace.OpenConfiguration()
            if item.kind == .app {
                _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
            } else {
                guard let finder = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.finder") else { return false }
                _ = try await NSWorkspace.shared.open([url], withApplicationAt: finder, configuration: configuration)
            }
            return true
        } catch { return false }
    }
}

struct LaunchFavoritesSettings: View {
    @ObservedObject var favorites: LaunchFavorites
    @State private var renaming: LaunchFavorites.Item?
    @State private var name = ""
    @State private var feedback = ""

    var body: some View {
        DisclosureGroup("常用啟動項目") {
            VStack(alignment: .leading, spacing: 8) {
                Text("加入的 App 和資料夾會出現在已配對 iPad 的快捷頁。").font(.callout).foregroundStyle(.secondary)
                ForEach(favorites.items) { item in
                    HStack {
                        Label(item.name, systemImage: item.kind == .app ? "app" : "folder")
                        Spacer()
                        Button { favorites.move(item.id, by: -1) } label: { Image(systemName: "arrow.up") }
                            .disabled(item.id == favorites.items.first?.id).accessibilityLabel("上移" + item.name)
                        Button { favorites.move(item.id, by: 1) } label: { Image(systemName: "arrow.down") }
                            .disabled(item.id == favorites.items.last?.id).accessibilityLabel("下移" + item.name)
                        Button("改名") { name = item.name; renaming = item }
                        Button("移除") { favorites.remove(item.id) }
                    }
                }
                Button("加入 App 或資料夾…") { choose() }
                if !feedback.isEmpty { Text(feedback).font(.caption) }
            }.padding(.top, 5)
        }
        .alert("更改收藏名稱", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("顯示名稱", text: $name)
            Button("取消", role: .cancel) {}
            Button("儲存") { if let renaming { favorites.rename(renaming.id, to: name) } }
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.applicationBundle, .folder]
        panel.prompt = "加入"
        guard panel.runModal() == .OK else { return }
        let failed = panel.urls.filter { url in
            do { try favorites.add(url); return false } catch { return true }
        }
        feedback = failed.isEmpty ? "" : "無法加入" + failed.map { "「" + $0.lastPathComponent + "」" }.joined(separator: "、") + "。"
    }
}
