import IOKit.pwr_mgt
import SwiftUI

@MainActor
final class AwakeSession: ObservableObject {
    @Published private(set) var endDate: Date?
    @Published private(set) var errorMessage: String?

    private var assertion: IOPMAssertionID?
    private var expiryTask: Task<Void, Never>?

    var isActive: Bool { endDate != nil }

    func start(for seconds: TimeInterval) {
        guard seconds.isFinite, seconds > 0, assertion == nil else { return }

        let name = "Mac Helper - Timed Keep Awake" as CFString
        var newAssertion: IOPMAssertionID = 0
        let result = IOPMAssertionCreateWithDescription(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            name, nil, "定時讓 Mac 保持喚醒" as CFString, nil,
            seconds, kIOPMAssertionTimeoutActionRelease as CFString, &newAssertion
        )
        guard result == kIOReturnSuccess else {
            errorMessage = "無法開始保持喚醒。請再試一次。"
            return
        }

        assertion = newAssertion
        errorMessage = nil
        endDate = Date().addingTimeInterval(seconds)
        expiryTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(seconds))
            } catch {
                return
            }
            // The OS releases the assertion at the deadline, independently of the UI.
            self?.stop()
        }
    }

    func stop() {
        expiryTask?.cancel()
        expiryTask = nil
        if let assertion {
            IOPMAssertionRelease(assertion)
            self.assertion = nil
        }
        endDate = nil
    }

    deinit {
        expiryTask?.cancel()
        if let assertion {
            IOPMAssertionRelease(assertion)
        }
    }
}

struct AwakePane: View {
    @ObservedObject var session: AwakeSession
    @State private var minutes = 30

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("保持喚醒")
                .font(.title.bold())
            Text("下載或執行長時間工作時，讓 Mac 暫緩閒置睡眠。關閉視窗後會繼續計時，從選單列結束 GlimmerCue就會提早停止。")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            GroupBox {
                VStack(alignment: .leading, spacing: 14) {
                    if let endDate = session.endDate {
                        Label("Mac 正保持喚醒", systemImage: "sun.max.fill")
                            .font(.headline)
                        LabeledContent("預計結束", value: endDate.formatted(date: .omitted, time: .shortened))
                        Button("提早結束") { session.stop() }
                    } else {
                        Picker("持續時間", selection: $minutes) {
                            Text("15 分鐘").tag(15)
                            Text("30 分鐘").tag(30)
                            Text("1 小時").tag(60)
                            Text("2 小時").tag(120)
                        }
                        .pickerStyle(.segmented)
                        Button("開始保持喚醒") {
                            session.start(for: TimeInterval(minutes * 60))
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    if let error = session.errorMessage {
                        Text(error).foregroundStyle(.red)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
