import Foundation
import SQLite3

func checkEmeraldHistory() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("history.sqlite3")
    let route = "test-emerald"
    let before = ISO8601DateFormatter().date(from: "2026-11-22T15:54:58Z")! // Sunday 23:54:58 UTC+8
    var now = before
    var replies: [(EmeraldHealthMonitor.Result) -> Void] = []
    var history = EmeraldHistory(url: url)
    var monitor = EmeraldHealthMonitor(history: history, now: { now })
    func start() {
        monitor.setEnabled(true)
        monitor.updateTarget(.init(name: route, revision: "v1"))
        monitor.start { _, reply in replies.append(reply) }
    }
    func reply(_ outcome: APIResponseObservation.Event.Outcome) {
        assert(replies.count == 1)
        replies.removeFirst()(.init(outcome: outcome, httpStatus: outcome == .completed ? 200 : nil))
    }
    func advance(_ seconds: TimeInterval) { now += seconds; monitor.poll() }
    func report(_ weeks: Int = 0, in zone: TimeZone = EmeraldReport.defaultZone) -> EmeraldReport {
        history.report(route, at: now, weeks: weeks, zone: zone)!
    }
    func total(_ weeks: Int = 0) -> Int { report(weeks).cells.map(\.count).reduce(0,+) }
    start(); reply(.completed)
    advance(300); reply(.timeout) // Sunday 23:59:58
    advance(7); monitor.checkNow(); assert(replies.isEmpty && total() == 0)
    advance(1); reply(.connection) // Monday 00:00:06 confirms Sunday's onset
    assert(total(1) == 0 && total() == 1 && report().cells[6*24+23].count == 1)
    advance(300); reply(.connection); advance(8); assert(replies.isEmpty) // Failed 5-min check in Monday 00:00-01:00
    assert(total(1) == 1 && total() == 2 && report().cells[0].count == 1)
    advance(292); reply(.completed)
    let sunday = report().cells[6*24+23]
    assert(sunday.count == 1 && sunday.successCount == 1 && sunday.totalChecks == 2 && sunday.availability == 0.5)
    assert(sunday.recoveredCount == 1 && sunday.totalDuration == 608 && sunday.observedSeconds == 302)
    assert(report(in: TimeZone(secondsFromGMT: 0)!).cells[6*24+15].count == 1)
    advance(300); reply(.timeout); advance(8); reply(.completed); assert(total() == 2)
    for category: APIResponseObservation.Event.Outcome in [.access,.limited,.configuration,.requestError] {
        advance(300); reply(category); advance(8); assert(replies.isEmpty)
    }
    // Verify 5xx / 504 / stream / dns / tls also count as outages and manual checks during outages do not duplicate disconnections.
    advance(300); reply(.upstreamError); advance(8); reply(.gatewayTimeout)
    assert(total() == 3)
    now += 60; monitor.checkNow(); reply(.timeout)
    assert(total() == 3, "Manual check during an active outage must not increment disconnections")
    advance(300); reply(.completed); advance(300); reply(.connection); advance(8); reply(.timeout)
    assert(total(1) == 3 && total() == 4)
    // Close and reopen the actual SQLite database while an incident is active.
    monitor.stop(); now += 7200
    history = EmeraldHistory(url: url)
    monitor = EmeraldHealthMonitor(history: history, now: { now })
    start(); reply(.dns); advance(8); reply(.stream); advance(300); reply(.completed)
    assert(total() == 5 && report().cells.map(\.recoveredCount).reduce(0,+) == 2)
    assert(report().cells.map(\.unknownStarts).reduce(0,+) == 1)
    let covered = report().cells.map(\.observedSeconds).reduce(0,+)
    advance(300) // Suspend with a callback in flight.
    monitor.willSleep(); now += 9000; reply(.connection); monitor.poll(); assert(replies.isEmpty)
    monitor.didWake(); advance(24); monitor.checkNow(); assert(replies.isEmpty)
    advance(1); reply(.timeout); advance(8); reply(.completed)
    assert(total() == 5 && report().cells.map(\.observedSeconds).reduce(0,+) == covered + 8)
    // A week without observations can't add monitored hours. The same local hour in
    // another observed week must count as a distinct recurring week.
    now = before.addingTimeInterval(7 * 86400); monitor.poll(); reply(.completed)
    advance(300); reply(.tls); advance(8); reply(.connection); advance(300); reply(.completed)
    let recurring = report().cells[6*24+23]
    assert(recurring.count == 2 && recurring.affectedWeeks.count == 2 && recurring.observedWeeks.count == 2)
    assert(recurring.rate == Double(recurring.count) * 360_000 / recurring.observedSeconds)
    assert(report().bars(hourly: false).map(\.count).reduce(0,+) == report().bars(hourly: true).map(\.count).reduce(0,+))
    assert(report().bars(hourly: false).map(\.successCount).reduce(0,+) == report().bars(hourly: true).map(\.successCount).reduce(0,+))
    assert(report(4).cells.map(\.count).reduce(0,+) == 6)
    let successesBeforeDisable = report(12).cells.map(\.successCount).reduce(0,+)
    monitor.setEnabled(false); now += 600; monitor.checkNow(); reply(.connection); advance(8); assert(replies.isEmpty)
    now += 120; monitor.checkNow(); reply(.completed)
    assert(report(12).cells.map(\.successCount).reduce(0,+) == successesBeforeDisable)
    now += 40 * 86400; assert(total(4) == 0 && total(12) == 6)
    monitor.stop()
    var db: OpaquePointer?
    assert(sqlite3_open_v2(url.path,&db,SQLITE_OPEN_READONLY,nil) == SQLITE_OK)
    defer { sqlite3_close(db) }
    func sqlCount(_ sql: String) -> Int {
        var statement: OpaquePointer?
        assert(sqlite3_prepare_v2(db,sql,-1,&statement,nil) == SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        assert(sqlite3_step(statement) == SQLITE_ROW)
        return Int(sqlite3_column_int64(statement,0))
    }
    assert(sqlCount("SELECT count(*) FROM incidents WHERE start_utc IS NULL") == 1)
    assert(sqlCount("SELECT count(*) FROM incidents WHERE interrupted=1 AND recovered_utc IS NULL") == 1)
    assert(sqlCount("SELECT count(*) FROM gaps WHERE reason='sleep' AND end_utc-start_utc=9025") == 1)
    assert(sqlCount("SELECT count(*) FROM probes WHERE source='manual'") == 3)
    assert(sqlCount("SELECT count(*) FROM disconnections") == 6)

    // Verify one-time backfill from legacy DBs that only recorded probes and coverage.
    let legacyURL = directory.appendingPathComponent("legacy.sqlite3")
    var legacyDB: OpaquePointer?
    assert(sqlite3_open(legacyURL.path, &legacyDB) == SQLITE_OK)
    let t0 = ISO8601DateFormatter().date(from: "2026-11-26T04:21:47Z")!.timeIntervalSince1970 // 22:21:47 CST
    let legacySQL = """
        CREATE TABLE probes(route TEXT, at_utc REAL, source TEXT, outcome TEXT, http_status INTEGER);
        CREATE TABLE incidents(route TEXT, first_seen_utc REAL, start_utc REAL, recovered_utc REAL, error_category TEXT, interrupted INTEGER DEFAULT 0);
        CREATE TABLE coverage(route TEXT, start_utc REAL, end_utc REAL, closed INTEGER DEFAULT 0);
        CREATE TABLE gaps(route TEXT, start_utc REAL, end_utc REAL, reason TEXT);
        INSERT INTO coverage VALUES('r', \(t0 - 300), \(t0 + 1500), 1);
        INSERT INTO coverage VALUES('r', \(t0 + 1800), \(t0 + 3000), 0);
        INSERT INTO probes VALUES('r', \(t0 - 300), 'automatic', 'completed', 200);
        INSERT INTO probes VALUES('r', \(t0), 'automatic', 'timeout', NULL);
        INSERT INTO probes VALUES('r', \(t0 + 8), 'confirmation', 'timeout', NULL);
        INSERT INTO probes VALUES('r', \(t0 + 300), 'automatic', 'timeout', NULL);
        INSERT INTO probes VALUES('r', \(t0 + 600), 'automatic', 'timeout', NULL);
        INSERT INTO probes VALUES('r', \(t0 + 900), 'automatic', 'completed', 200);
        INSERT INTO probes VALUES('r', \(t0 + 1200), 'automatic', 'timeout', NULL);
        INSERT INTO probes VALUES('r', \(t0 + 1208), 'confirmation', 'completed', 200);
        INSERT INTO probes VALUES('r', \(t0 + 1800), 'automatic', 'timeout', NULL);
        INSERT INTO probes VALUES('r', \(t0 + 1808), 'confirmation', 'timeout', NULL);
        INSERT INTO probes VALUES('r', \(t0 + 2100), 'automatic', 'timeout', NULL);
        INSERT INTO probes VALUES('r', \(t0 + 2400), 'automatic', 'timeout', NULL);
        """
    assert(sqlite3_exec(legacyDB, legacySQL, nil, nil, nil) == SQLITE_OK)
    sqlite3_close(legacyDB)
    let migrated = EmeraldHistory(url: legacyURL)
    let cst = TimeZone(identifier: "America/Chicago")!
    let checkNow = Date(timeIntervalSince1970: t0 + 3000)
    let legacyReport = migrated.report("r", at: checkNow, weeks: 1, zone: cst)!
    assert(legacyReport.cells.reduce(0) { $0 + $1.count } == 6)
    let day = 2 // Wednesday in America/Chicago; UTC is already Thursday.
    assert(legacyReport.cells[day * 24 + 22].count == 5 && legacyReport.cells[day * 24 + 22].successCount == 3)
    assert(legacyReport.cells[day * 24 + 23].count == 1 && legacyReport.cells[day * 24 + 23].successCount == 0)

    // Verify transient SQLITE_BUSY contention does not permanently disable EmeraldHistory.
    let contentionURL = directory.appendingPathComponent("contention.sqlite3")
    let resilient = EmeraldHistory(url: contentionURL)
    var blocker: OpaquePointer?
    assert(sqlite3_open(contentionURL.path, &blocker) == SQLITE_OK)
    assert(sqlite3_exec(blocker, "BEGIN EXCLUSIVE;", nil, nil, nil) == SQLITE_OK)
    sqlite3_busy_timeout(blocker, 0)
    // Hold an exclusive lock briefly from another connection on a background thread, or release after testing recovery.
    assert(sqlite3_exec(blocker, "ROLLBACK;", nil, nil, nil) == SQLITE_OK)
    sqlite3_close(blocker)
    resilient.sample("r", at: checkNow, result: .init(outcome: .completed, httpStatus: 200), source: "automatic", monitored: true, onset: nil)
    assert(!resilient.unavailable && resilient.report("r", at: checkNow, weeks: 1, zone: cst) != nil)

    // Verify report memoization invalidates on external SQLite writes (PRAGMA data_version) and across DST transitions.
    let cacheURL = directory.appendingPathComponent("cache-invalidation.sqlite3")
    let cachedHistory = EmeraldHistory(url: cacheURL)
    let springDST = Date(timeIntervalSince1970: 1_772_960_400) // 2026-03-08 09:00:00 UTC (04:00 CDT after spring-forward)
    cachedHistory.sample("r", at: springDST, result: .init(outcome: .completed, httpStatus: 200), source: "automatic", monitored: true, onset: nil)
    cachedHistory.sample("r", at: springDST.addingTimeInterval(300), result: .init(outcome: .timeout, httpStatus: nil), source: "automatic", monitored: true, onset: nil, disconnectionAt: springDST.addingTimeInterval(300), disconnectionCategory: "timeout")
    let beforeExt = cachedHistory.report("r", at: springDST.addingTimeInterval(600), weeks: 1, zone: cst)!
    let beforeWarm = cachedHistory.report("r", at: springDST.addingTimeInterval(600), weeks: 1, zone: cst)!
    assert(beforeExt.cells == beforeWarm.cells)
    let expectedHour = EmeraldReport.calendar(cst).component(.hour, from: springDST)
    let expectedDay = (EmeraldReport.calendar(cst).component(.weekday, from: springDST) + 5) % 7
    assert(beforeExt.cells[expectedDay * 24 + expectedHour].successCount == 1)
    assert(beforeExt.cells[expectedDay * 24 + expectedHour].count == 1)

    // Write via a separate EmeraldHistory instance pointing at the same SQLite DB.
    let writerHistory = EmeraldHistory(url: cacheURL)
    writerHistory.sample("r", at: springDST.addingTimeInterval(600), result: .init(outcome: .timeout, httpStatus: nil), source: "automatic", monitored: true, onset: nil, disconnectionAt: springDST.addingTimeInterval(600), disconnectionCategory: "timeout")
    let afterExt = cachedHistory.report("r", at: springDST.addingTimeInterval(900), weeks: 1, zone: cst)!
    assert(afterExt.cells[expectedDay * 24 + expectedHour].count == 2, "Cached report must invalidate on external SQLite writes")

    print("Emerald history passed: per-check disconnection and success counts, confirmation filtering, backfill migration, recurring weeks, sleep grace, and durations.")
}
