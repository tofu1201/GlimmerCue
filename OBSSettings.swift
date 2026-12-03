import SwiftUI

@MainActor
struct OBSSettings: View {
    let controls: OBSControls
    @State private var expanded = false
    @State private var port = "4455"
    @State private var password = ""
    @State private var status = ""
    @State private var source = OBSControls.Source.automatic
    @State private var testing = false

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 9) {
                Text(source == .local ? "目前使用這台 Mac 的 OBS 設定" : source == .manual ? "目前使用已儲存的手動設定" : "尚未儲存 WebSocket 設定")
                    .font(.callout)
                Button("使用這台 Mac 的 OBS 設定") {
                    change { try controls.useOBSSettings() }
                }.help("記住這個選擇。下次連線時會從 OBS 重新讀取連接埠與密碼。")
                HStack {
                    TextField("連接埠", text: $port).frame(width: 75).accessibilityLabel("OBS 連接埠")
                    SecureField("WebSocket 密碼", text: $password)
                    Button("儲存手動設定") { saveManual() }
                }
                Text("手動輸入的密碼會存入這台 Mac 的鑰匙圈。OBS 已關閉驗證時可留白。")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("測試目前連線") { controls.stop(); test() }
                    if source != .automatic {
                        Button("忘記連線設定") {
                            do {
                                try controls.forget()
                                reload()
                                password = ""
                                status = "已清除儲存的連線設定。"
                            } catch { keychainError() }
                        }
                    }
                }
                if !status.isEmpty { Text(status).font(.callout).fixedSize(horizontal: false, vertical: true) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 5)
            .disabled(testing)
        } label: {
            Label("OBS 連線設定", systemImage: "video").font(.headline)
        }
        .onAppear { reload() }
        .onChange(of: expanded) { _, open in if open { reload() } else { password = "" } }
        .onDisappear { password = "" }
    }

    private func reload() {
        source = controls.source
        port = String(controls.savedPort)
    }

    private func saveManual() {
        guard let number = Int(port.trimmingCharacters(in: .whitespacesAndNewlines)), (1...65535).contains(number) else {
            status = "請輸入 1 到 65535 之間的連接埠。"
            return
        }
        change { try controls.saveManual(port: number, password: password) }
    }

    private func change(_ operation: () throws -> Void) {
        do {
            try operation()
            password = ""
            reload()
            test()
        } catch { keychainError() }
    }

    private func keychainError() {
        status = "無法更新登入鑰匙圈。請解鎖這台 Mac 的登入鑰匙圈，再試一次。"
    }

    private func test() {
        guard !testing else { return }
        testing = true
        status = "正在連線到這台 Mac 的 OBS…"
        Task { @MainActor in
            let result = await controls.snapshot()
            switch (result["websocketStatus"] ?? result["status"]) as? String {
            case "ready": status = "已連線。現在可以從 iPad 開啟 OBS 控制。"
            case "disabled": status = "OBS 的 WebSocket 目前關閉。請在 OBS「工具 → WebSocket 伺服器設定」啟用以使用場景切換。"
            case "permission": status = "無法完成驗證。請確認登入鑰匙圈已解鎖，並檢查 OBS 的 WebSocket 密碼。"
            case "unavailable": status = "此伺服器未提供需要的 OBS WebSocket 5 功能。請確認 OBS 版本和連接埠。"
            default: status = "無法連上 OBS。請在 OBS「工具 → WebSocket 伺服器設定」確認伺服器已啟用，且連接埠相符。"
            }
            if result["transport"] as? String == "accessibility" { status += " 本機輔助使用已可控制錄影。" }
            reload()
            testing = false
        }
    }
}
