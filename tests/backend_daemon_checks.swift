import Foundation

func runBackendDaemonChecks() {
    // 1. Policy checks (strictly read-only actions in daemon)
    assert(BackendDaemon.canHandle(action: "status", input: nil))
    assert(BackendDaemon.canHandle(action: "quota-refresh", input: nil))
    assert(BackendDaemon.canHandle(action: "api-response-health", input: nil))
    assert(!BackendDaemon.canHandle(action: "account-on", input: nil),
           "Mutating actions must remain on isolated short-lived process path")
    assert(!BackendDaemon.canHandle(action: "agy-wake-toggle", input: nil))
    assert(!BackendDaemon.canHandle(action: "status", input: Data("x".utf8)),
           "Requests with stdin payload must stay on short-lived process path")
    assert(!BackendDaemon.canHandle(action: "add", input: nil),
           "Interactive long-running actions must not enter daemon")
    assert(!BackendDaemon.canHandle(action: "wake-execute", input: nil),
           "Wake execution must remain isolated in short-lived process")
    assert(!BackendDaemon.canHandle(action: "banked-reset", input: nil))

    // 2. Fallback safety: only read-only actions fallback after disconnect
    assert(BackendDaemon.canFallbackAfterDisconnect(action: "status"))
    assert(BackendDaemon.canFallbackAfterDisconnect(action: "quota-current"))
    assert(!BackendDaemon.canFallbackAfterDisconnect(action: "account-on"),
           "Mutating actions must not auto-retry after dispatch")
    assert(!BackendDaemon.canFallbackAfterDisconnect(action: "agy-wake-toggle"))

    // 3. Unavailable root gracefully triggers fallback
    let daemon = BackendDaemon()
    var fallbackTriggered = false
    daemon.execute("status", arguments: [], root: "/nonexistent/limitarc/root", python: "/usr/bin/python3", timeout: 2) { _, _, shouldFallback in
        fallbackTriggered = shouldFallback
    }
    assert(fallbackTriggered, "Missing backend script must request transparent fallback")

    // 4. End-to-end synthetic daemon round-trip & error isolation
    let temp = FileManager.default.temporaryDirectory.appendingPathComponent("limitarc-daemon-\(UUID().uuidString)", isDirectory: true)
    let srcDir = temp.appendingPathComponent("src", isDirectory: true)
    try! FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: temp) }

    let stub = """
    import json, sys
    assert sys.argv[1] == 'daemon'
    for line in sys.stdin:
        req = json.loads(line)
        if req['action'] == 'status':
            resp = {'id': req['id'], 'code': 0, 'output': 'ok:' + ','.join(req['arguments'])}
        else:
            resp = {'id': req['id'], 'code': 1, 'output': 'Error: synthetic'}
        sys.stdout.write(json.dumps(resp) + '\\n')
        sys.stdout.flush()
    """
    try! stub.write(to: srcDir.appendingPathComponent("menu_backend.py"), atomically: true, encoding: .utf8)

    var firstResult: (Int32, String, Bool)?
    var secondResult: (Int32, String, Bool)?
    daemon.execute("status", arguments: ["--force"], root: temp.path, python: "/usr/bin/python3", timeout: 5) { code, out, fb in
        firstResult = (code, out, fb)
    }
    daemon.execute("wake-records", arguments: [], root: temp.path, python: "/usr/bin/python3", timeout: 5) { code, out, fb in
        secondResult = (code, out, fb)
    }
    let deadline = Date(timeIntervalSinceNow: 5)
    while (firstResult == nil || secondResult == nil) && Date() < deadline {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
    }
    daemon.stop()
    assert(firstResult?.0 == 0 && firstResult?.1 == "ok:--force" && firstResult?.2 == false)
    assert(secondResult?.0 == 1 && secondResult?.1 == "Error: synthetic" && secondResult?.2 == false)

    print("Backend daemon checks passed: allowlist, write-retry safety, fallback, and persistent round-trip.")
}

@main enum BackendDaemonCheckRunner {
    static func main() {
        runBackendDaemonChecks()
    }
}
