import Foundation

// Runs the user's own shortcuts through macOS's command line tool. Only shortcuts
// chosen on the Mac are ever passed in; a paired device sends a favorite's ID.
struct ShortcutTool {
    struct Entry: Identifiable, Equatable {
        let id: String
        let name: String
    }

    var executable = URL(fileURLWithPath: "/usr/bin/shortcuts")
    var patience: TimeInterval = 4

    // Each line is "Name (UUID)". Names may contain parentheses themselves.
    static func parse(_ output: String) -> [Entry] {
        output.split(whereSeparator: \.isNewline).compactMap { line in
            guard line.hasSuffix(")"), let open = line.lastIndex(of: "(") else { return nil }
            let id = String(line[line.index(after: open)...].dropLast())
            let name = line[..<open].trimmingCharacters(in: .whitespaces)
            guard UUID(uuidString: id) != nil, !name.isEmpty else { return nil }
            return Entry(id: id, name: name)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func list() async -> [Entry]? {
        let tool = executable
        return await Task.detached(priority: .userInitiated) { () -> [Entry]? in
            let process = Process(), pipe = Pipe()
            process.executableURL = tool
            process.arguments = ["list", "--show-identifiers"]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return nil }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            return Self.parse(String(decoding: data, as: UTF8.self))
        }.value
    }

    // A shortcut may legitimately run for minutes, so one that has not failed by
    // the end of the wait counts as started and is left running.
    func run(_ id: String) async -> Bool {
        guard UUID(uuidString: id) != nil else { return false }
        let process = Process()
        process.executableURL = executable
        process.arguments = ["run", id]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let queue = DispatchQueue(label: "local.tofu.MacHelper.shortcut")
        return await withCheckedContinuation { continuation in
            var waiting = true
            func finish(_ success: Bool) {
                guard waiting else { return }
                waiting = false
                continuation.resume(returning: success)
            }
            process.terminationHandler = { ended in queue.async { finish(ended.terminationStatus == 0) } }
            queue.async {
                do { try process.run() } catch { process.terminationHandler = nil; finish(false); return }
                queue.asyncAfter(deadline: .now() + patience) { finish(true) }
            }
        }
    }
}
