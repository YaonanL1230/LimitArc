import Foundation

final class LoginBridge {
    var process: Process?
    var input: FileHandle?
    var output: FileHandle?
    var buffer = Data()
    var nextID = 0
    var pending: [Int: (Int32, String) -> Void] = [:]
    private var timeouts: [Int: DispatchWorkItem] = [:]

    func start(root: String, python: String) {
        guard process?.isRunning != true else { return }
        let child = Process()
        let incoming = Pipe()
        let outgoing = Pipe()
        child.executableURL = URL(fileURLWithPath: python)
        child.arguments = ["-B", root + "/src/session_bridge.py"]
        child.standardInput = incoming
        child.standardOutput = outgoing
        child.standardError = FileHandle.nullDevice
        process = child
        input = incoming.fileHandleForWriting
        output = outgoing.fileHandleForReading
        buffer = Data()
        outgoing.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; return }
            DispatchQueue.main.async {
                guard let self = self, self.process === child else { return }
                self.buffer.append(data)
                self.drainBuffer()
            }
        }
        child.terminationHandler = { [weak self] child in
            let tail = outgoing.fileHandleForReading.availableData
            DispatchQueue.main.async {
                guard let self = self, self.process === child else { return }
                if !tail.isEmpty { self.buffer.append(tail) }
                self.drainBuffer()
                self.stop()
            }
        }
        do { try child.run() } catch { stop() }
    }

    private func drainBuffer() {
        while let end = buffer.firstIndex(of: 10) {
            let line = buffer.prefix(upTo: end)
            buffer.removeSubrange(...end)
            guard let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let id = message["id"] as? Int else { continue }
            timeouts.removeValue(forKey: id)?.cancel()
            guard let callback = pending.removeValue(forKey: id) else { continue }
            if let result = message["result"],
               let encoded = try? JSONSerialization.data(withJSONObject: result),
               let text = String(data: encoded, encoding: .utf8) {
                callback(0, text)
            } else {
                callback(1, message["error"] as? String ?? "账户切换未完成。")
            }
        }
    }

    func select(_ account: String, root: String, python: String, reapply: Bool, confirmed: Bool,
                timeout: TimeInterval = 25, completion: @escaping (Int32, String) -> Void) {
        start(root: root, python: python)
        guard process?.isRunning == true, let input = input else {
            completion(1, "无法连接账户切换服务，请重新打开应用。")
            return
        }
        nextID += 1
        let id = nextID
        pending[id] = completion
        let watchdog = DispatchWorkItem { [weak self] in
            guard let self, let callback = self.pending.removeValue(forKey: id) else { return }
            self.timeouts.removeValue(forKey: id)
            self.stop()
            callback(1, "账户切换响应超时，请重试。")
        }
        timeouts[id] = watchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: watchdog)
        do {
            var data = try JSONSerialization.data(withJSONObject: ["id": id, "account": account,
                                                                   "reapply": reapply, "confirmed": confirmed])
            data.append(10)
            try input.write(contentsOf: data)
        } catch {
            timeouts.removeValue(forKey: id)?.cancel()
            pending.removeValue(forKey: id)?(1, "账户连接已断开，请重试。")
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
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(500)) {
                if running.isRunning { running.terminate() }
            }
        }
        let callbacks = pending.values
        pending.removeAll()
        for callback in callbacks { callback(1, "账户连接已断开，请重试。") }
    }
}
