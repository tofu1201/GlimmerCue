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
    struct Group: Identifiable, Codable {
        let id: UUID
        var name: String
        var memberIDs: [UUID]
    }
    @Published private(set) var items: [Item]
    @Published private(set) var groups: [Group]
    private(set) var revision = UUID().uuidString
    private var openingGroup = false
    private final class CachedIcon {
        let image: NSImage
        let dataURL: String
        let modified: Date?
        let expires: TimeInterval

        init(image: NSImage, png: Data, modified: Date?) {
            self.image = image
            dataURL = "data:image/png;base64," + png.base64EncodedString()
            self.modified = modified
            expires = ProcessInfo.processInfo.systemUptime + 300
        }
    }
    private let iconCache = NSCache<NSString, CachedIcon>()
    private let defaults: UserDefaults
    private static let key = "PadLaunchFavorites"
    private static let groupsKey = "PadLaunchGroups"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        items = defaults.data(forKey: Self.key).flatMap { try? PropertyListDecoder().decode([Item].self, from: $0) } ?? []
        groups = defaults.data(forKey: Self.groupsKey).flatMap { try? PropertyListDecoder().decode([Group].self, from: $0) } ?? []
        iconCache.countLimit = 128
        iconCache.totalCostLimit = 4 * 1024 * 1024
    }

    private func save(changed: Bool = true) {
        if changed { revision = UUID().uuidString }
        if let data = try? PropertyListEncoder().encode(items) { defaults.set(data, forKey: Self.key) }
        if let data = try? PropertyListEncoder().encode(groups) { defaults.set(data, forKey: Self.groupsKey) }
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
            let url = resolve(item)
            var info: [String: Any] = ["id": item.id.uuidString, "name": item.name,
                                       "kind": item.kind.rawValue, "available": url != nil]
            if let url, let icon = cachedIcon(at: url) { info["icon"] = icon.dataURL }
            return info
        }
    }

    func icon(for id: UUID) -> NSImage? {
        guard let item = items.first(where: { $0.id == id }), let url = resolve(item) else { return nil }
        return cachedIcon(at: url)?.image
    }

    func shortcutIcons() -> [String: String] {
        var result: [String: String] = [:]
        for (action, bundleID) in [("discord", "com.hnc.Discord"), ("obs", "com.obsproject.obs-studio")] {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID),
               let icon = cachedIcon(at: url) { result[action] = icon.dataURL }
        }
        if let url = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first,
           let icon = cachedIcon(at: url) { result["downloads"] = icon.dataURL }
        return result
    }

    private func cachedIcon(at url: URL) -> CachedIcon? {
        let key = url.path as NSString
        let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        if let cached = iconCache.object(forKey: key), cached.modified == modified,
           cached.expires > ProcessInfo.processInfo.systemUptime { return cached }
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 96, pixelsHigh: 96,
                                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        NSWorkspace.shared.icon(forFile: url.path).draw(in: NSRect(x: 0, y: 0, width: 96, height: 96),
                                                      from: .zero, operation: .copy, fraction: 1,
                                                      respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high.rawValue])
        NSGraphicsContext.restoreGraphicsState()
        guard let png = bitmap.representation(using: .png, properties: [:]) else { return nil }
        let image = NSImage(size: NSSize(width: 48, height: 48))
        image.addRepresentation(bitmap)
        let cached = CachedIcon(image: image, png: png, modified: modified)
        iconCache.setObject(cached, forKey: key, cost: bitmap.bytesPerRow * bitmap.pixelsHigh + cached.dataURL.utf8.count)
        return cached
    }

    func saveGroup(id: UUID?, name: String, memberIDs: [UUID]) {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var seen = Set<UUID>()
        let valid = memberIDs.filter { id in seen.insert(id).inserted && items.contains(where: { $0.id == id }) }
        guard !title.isEmpty, !valid.isEmpty else { return }
        if let id {
            guard let index = groups.firstIndex(where: { $0.id == id }) else { return }
            groups[index].name = title
            groups[index].memberIDs = valid
        } else {
            groups.append(Group(id: UUID(), name: title, memberIDs: valid))
        }
        save()
    }

    func removeGroup(_ id: UUID) {
        groups.removeAll { $0.id == id }
        save()
    }

    func groupSnapshot() -> [[String: Any]] {
        let available = Set(items.filter { resolve($0) != nil }.map(\.id))
        return groups.map { group in
            ["id": group.id.uuidString, "name": group.name,
             "memberIDs": group.memberIDs.map(\.uuidString),
             "availableCount": group.memberIDs.filter { available.contains($0) }.count]
        }
    }

    func openGroup(_ id: UUID) async -> (status: Int, data: [String: Any]) {
        guard !openingGroup else { return (409, ["code": "busy"]) }
        guard let group = groups.first(where: { $0.id == id }) else { return (409, ["code": "missingGroup"]) }
        openingGroup = true
        defer { openingGroup = false }
        var opened = 0
        var failed: [String] = []
        for (index, memberID) in group.memberIDs.enumerated() {
            let name = items.first(where: { $0.id == memberID })?.name ?? "已移除的項目"
            if await open(memberID, activates: index == group.memberIDs.count - 1) { opened += 1 }
            else { failed.append(name) }
        }
        return (opened > 0 ? 200 : 409, ["opened": opened, "total": group.memberIDs.count, "failed": failed])
    }

    func open(_ id: UUID, activates: Bool = true) async -> Bool {
        guard let item = items.first(where: { $0.id == id }), let url = resolve(item) else { return false }
        do {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = activates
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
    @State private var editingGroup = false
    @State private var groupID: UUID?
    @State private var groupName = ""
    @State private var selectedItems: Set<UUID> = []

    var body: some View {
        DisclosureGroup("常用啟動項目") {
            VStack(alignment: .leading, spacing: 8) {
                Text("加入的 App 和資料夾會出現在已配對 iPad 的快捷頁。").font(.callout).foregroundStyle(.secondary)
                ForEach(favorites.items) { item in
                    HStack {
                        Label {
                            Text(item.name)
                        } icon: {
                            if let image = favorites.icon(for: item.id) {
                                Image(nsImage: image).resizable().scaledToFit().frame(width: 22, height: 22)
                            } else {
                                Image(systemName: item.kind == .app ? "app" : "folder")
                            }
                        }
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
                Divider().padding(.vertical, 5)
                Text("工作組合").font(.headline)
                Text("選一組 App 和資料夾，在 iPad 點一下就會依序開啟。")
                    .font(.callout).foregroundStyle(.secondary)
                ForEach(favorites.groups) { group in
                    HStack {
                        Label(group.name, systemImage: "square.stack")
                        Spacer()
                        Text("\(group.memberIDs.count) 項").foregroundStyle(.secondary)
                        Button("編輯") { editGroup(group) }
                        Button("移除") { favorites.removeGroup(group.id) }
                    }
                }
                Button("新增工作組合…") { editGroup(nil) }.disabled(favorites.items.isEmpty)
            }.padding(.top, 5)
        }
        .sheet(isPresented: $editingGroup) {
            VStack(alignment: .leading, spacing: 16) {
                Text(groupID == nil ? "新增工作組合" : "編輯工作組合").font(.title2.bold())
                TextField("組合名稱", text: $groupName)
                Text("勾選要一起開啟的項目，依下方清單順序開啟。")
                    .font(.callout).foregroundStyle(.secondary)
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(favorites.items) { item in
                            Toggle(item.name, isOn: Binding(get: { selectedItems.contains(item.id) }, set: { checked in
                                if checked { selectedItems.insert(item.id) } else { selectedItems.remove(item.id) }
                            }))
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack {
                    Spacer()
                    Button("取消") { editingGroup = false }.keyboardShortcut(.cancelAction)
                    Button("儲存") {
                        favorites.saveGroup(id: groupID, name: groupName,
                                            memberIDs: favorites.items.filter { selectedItems.contains($0.id) }.map(\.id))
                        editingGroup = false
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(groupName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || selectedItems.isEmpty)
                }
            }.padding(24).frame(width: 440, height: 390)
        }
        .alert("更改收藏名稱", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("顯示名稱", text: $name)
            Button("取消", role: .cancel) {}
            Button("儲存") { if let renaming { favorites.rename(renaming.id, to: name) } }
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private func editGroup(_ group: LaunchFavorites.Group?) {
        groupID = group?.id
        groupName = group?.name ?? ""
        selectedItems = Set(group?.memberIDs ?? [])
        editingGroup = true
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
