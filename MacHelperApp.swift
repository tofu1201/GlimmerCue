import AppKit
import SwiftUI

private enum ToolPage: String, CaseIterable, Identifiable {
    case pad = "iPad 控制板"
    case memory = "記憶體"
    case downloads = "大檔案"
    case awake = "保持喚醒"
    case permissions = "權限設定"
    case updates = "軟體更新"

    var id: Self { self }

    var symbol: String {
        switch self {
        case .pad: return "ipad.landscape"
        case .memory: return "memorychip"
        case .downloads: return "folder"
        case .awake: return "cup.and.saucer"
        case .permissions: return "hand.raised"
        case .updates: return "arrow.triangle.2.circlepath"
        }
    }
}

@MainActor
private final class ApplicationDelegate: NSObject, NSApplicationDelegate, ObservableObject {
    let pet = DesktopPet()
    lazy var pad = PadSession(pet: pet, awake: awake)
    let awake = AwakeSession()
    let updater = AppUpdater()
    private var backgroundLaunch = ProcessInfo.processInfo.arguments.contains("--background")

    private func checkLaunchEvent() {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventID == kAEOpenApplication else { return }
        backgroundLaunch = backgroundLaunch || event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem ||
            event.paramDescriptor(forKeyword: AEKeyword(keyAELaunchedAsLogInItem)) != nil
    }

    func applicationWillFinishLaunching(_ notification: Notification) { checkLaunchEvent() }

    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool {
        checkLaunchEvent()
        if FirstRun.needsSetup() || ProcessInfo.processInfo.arguments.contains("--show-updates") { backgroundLaunch = false }
        return !backgroundLaunch
    }

    func userOpenedSettings() { backgroundLaunch = false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        userOpenedSettings()
        return true
    }

    func settingsDidAppear() {
        // SwiftUI can restore its last window independently of the AppKit
        // untitled-window request. At login the menu bar owns the first UI.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.backgroundLaunch else { return }
            for window in NSApp.windows where window.title == "GlimmerCue" { window.orderOut(nil) }
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        checkLaunchEvent()
        if FirstRun.needsSetup() || ProcessInfo.processInfo.arguments.contains("--show-updates") { backgroundLaunch = false }
        settingsDidAppear()
        pet.restoreIfEnabled()
        if !pad.restore(), ProcessInfo.processInfo.arguments.contains("--pair-ipad"),
           let link = PadAddress.localLinks().first {
            Task { await pad.beginSetup(on: link) }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        pet.stop()
        awake.stop()
        pad.shutdown()
    }
}

// MenuBarExtra(_:image:) can leave an empty slot for a PDF outside an asset catalog,
// so load it here. The template flag lets it follow the menu bar's appearance.
private enum MenuMark {
    static let image: NSImage = {
        let mark = Bundle.main.url(forResource: "MenuMarkTemplate", withExtension: "pdf").flatMap(NSImage.init(contentsOf:))
            ?? NSImage(systemSymbolName: "ipad.landscape", accessibilityDescription: "GlimmerCue") ?? NSImage()
        mark.size = NSSize(width: 18, height: 18)
        mark.isTemplate = true
        return mark
    }()
}

@main
struct MacHelperApp: App {
    @NSApplicationDelegateAdaptor(ApplicationDelegate.self) private var delegate
    @State private var page: ToolPage = ProcessInfo.processInfo.arguments.contains("--show-updates") ? .updates : FirstRun.needsSetup() ? .permissions : .pad

    var body: some Scene {
        Window("GlimmerCue", id: "main") {
            HelperWindow(pad: delegate.pad, awake: delegate.awake, updater: delegate.updater, page: $page)
                .onAppear { delegate.settingsDidAppear() }
        }
        .defaultSize(width: 920, height: 590)
        .windowResizability(.contentMinSize)
        .commands {
            CommandMenu("工具") {
                ForEach(Array(ToolPage.allCases.enumerated()), id: \.element) { index, tool in
                    Button(tool.rawValue) { page = tool }
                        .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .command)
                }
            }
        }

        MenuBarExtra {
            HelperMenu(server: delegate.pad.server, pet: delegate.pet, updater: delegate.updater, page: $page, userOpenedSettings: delegate.userOpenedSettings)
        } label: {
            Image(nsImage: MenuMark.image).accessibilityLabel("GlimmerCue")
        }
        .menuBarExtraStyle(.menu)
    }
}

private struct HelperMenu: View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var server: PadServer
    @ObservedObject var pet: DesktopPet
    let updater: AppUpdater
    @Binding var page: ToolPage
    let userOpenedSettings: () -> Void

    var body: some View {
        Button("打開 GlimmerCue") { showWindow() }
        if let url = server.url {
            Button("配對手機或平板…") {
                server.offerPasscode()
                page = .pad
                showWindow()
            }
            Button("複製配對連結") {
                copyLink(url)
            }
            Button("複製快捷頁連結") {
                if var link = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                    link.path = "/deck"
                    if let shortcutURL = link.url { copyLink(shortcutURL) }
                }
            }
        } else {
            Button("iPad 控制板設定…") {
                page = .pad
                showWindow()
            }
        }
        Divider()
        Toggle("顯示桌面小貓", isOn: Binding(get: { pet.isEnabled }, set: { pet.setEnabled($0) }))
        Menu("桌寵設定") {
            Picker("玩法", selection: Binding(get: { pet.style }, set: { pet.setStyle($0) })) {
                ForEach(PetStyle.allCases) { Text($0.name).tag($0) }
            }
            Picker("配色", selection: Binding(get: { pet.theme }, set: { pet.setTheme($0) })) {
                ForEach(PetTheme.allCases) { Text($0.name).tag($0) }
            }.disabled(pet.style == .pixel)
            Picker("大小", selection: Binding(get: { pet.size }, set: { pet.setSize($0) })) {
                ForEach(PetSize.allCases) { Text($0.name).tag($0) }
            }
            Toggle("隨鍵盤與滑鼠互動", isOn: Binding(get: { pet.reactsToInput }, set: { pet.setReactsToInput($0) }))
                .disabled(pet.style == .pixel)
        }
        Divider()
        Button("權限設定…") { page = .permissions; showWindow() }
        Button("檢查更新…") {
            page = .updates
            showWindow()
            Task { await updater.check() }
        }
        Divider()
        Button("結束 GlimmerCue") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }

    private func copyLink(_ url: URL) {
        let board = NSPasteboard.general
        board.clearContents()
        board.setString(url.absoluteString, forType: .string)
    }

    private func showWindow() {
        userOpenedSettings()
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }
}

private struct HelperWindow: View {
    let pad: PadSession
    @ObservedObject var awake: AwakeSession
    let updater: AppUpdater
    @Binding var page: ToolPage

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 5) {
                ForEach(ToolPage.allCases) { tool in
                    Button {
                        page = tool
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: tool.symbol)
                                .frame(width: 21)
                            Text(tool.rawValue)
                            Spacer()
                            if tool == .awake && awake.isActive {
                                Image(systemName: "timer")
                                    .help("保持喚醒計時中")
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background {
                            if page == tool {
                                RoundedRectangle(cornerRadius: 8)
                                    .fill(Color.accentColor.opacity(0.17))
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .font(.body.weight(page == tool ? .semibold : .regular))
                    .accessibilityAddTraits(page == tool ? .isSelected : [])
                }
                Spacer()
            }
            .padding(12)
            .frame(width: 150)
            .frame(maxHeight: .infinity)
            .background(.thinMaterial)
            Divider()
            Group {
                switch page {
                case .pad: PadPane(session: pad)
                case .memory: MemoryPane()
                case .downloads: DownloadsPane()
                case .awake: AwakePane(session: awake)
                case .permissions: PermissionsPane(session: pad) { page = .pad }
                case .updates: UpdatePane(updater: updater)
                }
            }
            .padding(22)
            .frame(minWidth: 530, maxWidth: .infinity, minHeight: 370, maxHeight: .infinity)
        }
    }
}
