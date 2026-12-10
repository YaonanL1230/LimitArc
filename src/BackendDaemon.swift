import Foundation

final class BackendDaemon {
    static let readOnlyActions: Set<String> = [
        "status", "quota-refresh", "quota-current", "api-response-health",
        "wake-records", "execution-details", "agy-wake-records", "agy-execution-details",
        "usage-stats"
    ]
    static let supportedActions: Set<String> = readOnlyActions

    private struct PendingRequest {
        let action: String
        let completion: (Int32, String, Bool) -> Void
    }

    private var process: Process?
    private var input: FileHandle?
    private var output: FileHandle?
    private var buffer = Data()
    private var nextID = 0
    private var pending: [Int: PendingRequest] = [:]
    private var timeouts: [Int: DispatchWorkItem] = [:]
    private var startedRoot = ""
    private var startedPython = ""
    private var handledAnyReply = false
    private var disabledScripts: Set<String> = []

    static func canHandle(action: String, input: Data?) -> Bool {
        input == nil && supportedActions.contains(action)
    }

    static func canFallbackAfterDisconnect(action: String) -> Bool {
        readOnlyActions.contains(action)
    }

    func start(root: String, python: String) {
        guard !root.isEmpty, !python.isEmpty else { return }
        let script = root + "/src/menu_backend.py"
        guard !disabledScripts.contains(script) else { return }
        if process?.isRunning == true, startedRoot == root, startedPython == python { return }
        stop()
        guard FileManager.default.isReadableFile(atPath: script) else { return }
        let child = Process()
        let incoming = Pipe()
        let outgoing = Pipe()
        child.executableURL = URL(fileURLWithPath: python)
        child.arguments = ["-B", script, "daemon"]
        child.standardInput = incoming
        child.standardOutput = outgoing
        child.standardError = FileHandle.nullDevice
        process = child
        input = incoming.fileHandleForWriting
        output = outgoing.fileHandleForReading
        startedRoot = root
        startedPython = python
        handledAnyReply = false
        buffer = Data()

        outgoing.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; return }
            DispatchQueue.main.async {
                guard let self, self.process === child else { return }
                self.buffer.append(data)
                self.drainBuffer()
            }
        }
        child.terminationHandler = { [weak self] child in
            let tail = outgoing.fileHandleForReading.availableData
            DispatchQueue.main.async {
                guard let self, self.process === child else { return }
                if !tail.isEmpty { self.buffer.append(tail) }
                self.drainBuffer()
                if !self.handledAnyReply {
                    self.disabledScripts.insert(script)
                }
                self.stop()
            }
        }
        do {
            try child.run()
        } catch {
            stop()
        }
    }

    func execute(_ action: String, arguments: [String], root: String, python: String,
                 timeout: TimeInterval,
                 completion: @escaping (Int32, String, Bool) -> Void) {
        guard Self.canHandle(action: action, input: nil) else {
            completion(1, "", true)
            return
        }
        start(root: root, python: python)
        guard process?.isRunning == true, let input else {
            completion(1, "", true)
            return
        }
        nextID += 1
        let id = nextID
        pending[id] = PendingRequest(action: action, completion: completion)
        let watchdog = DispatchWorkItem { [weak self] in
            guard let self, let request = self.pending.removeValue(forKey: id) else { return }
            self.timeouts.removeValue(forKey: id)
            self.stop()
            request.completion(124, "后台操作超时，请稍后重试。", Self.canFallbackAfterDisconnect(action: request.action))
        }
        timeouts[id] = watchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: watchdog)
        do {
            var data = try JSONSerialization.data(withJSONObject: [
                "id": id,
                "action": action,
                "arguments": arguments
            ])
            data.append(10)
            try input.write(contentsOf: data)
        } catch {
            timeouts.removeValue(forKey: id)?.cancel()
            if let request = pending.removeValue(forKey: id) {
                stop()
                request.completion(1, "", true)
            }
        }
    }

    private func drainBuffer() {
        var cursor = buffer.startIndex
        var lines: [Data] = []
        while let end = buffer[cursor...].firstIndex(of: 10) {
            lines.append(Data(buffer[cursor..<end]))
            cursor = buffer.index(after: end)
        }
        guard !lines.isEmpty else { return }
        if cursor == buffer.endIndex {
            buffer.removeAll(keepingCapacity: buffer.count <= 65_536)
        } else {
            buffer.removeSubrange(buffer.startIndex..<cursor)
        }
        for line in lines {
            guard let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let id = message["id"] as? Int else { continue }
            timeouts.removeValue(forKey: id)?.cancel()
            guard let request = pending.removeValue(forKey: id) else { continue }
            handledAnyReply = true
            let code = (message["code"] as? Int).map(Int32.init) ?? 1
            let text = (message["output"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            request.completion(code, text, false)
        }
    }

    func stop() {
        for watchdog in timeouts.values { watchdog.cancel() }
        timeouts.removeAll()
        let running = process
        output?.readabilityHandler = nil
        try? input?.close()
        input = nil
        output = nil
        process = nil
        if let running, running.isRunning {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(300)) {
                if running.isRunning { running.terminate() }
            }
        }
        let leftover = pending.values
        pending.removeAll()
        for request in leftover {
            request.completion(1, "后台服务连接已断开，请重试。", Self.canFallbackAfterDisconnect(action: request.action))
        }
    }
}
