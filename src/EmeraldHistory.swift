import Foundation
import SQLite3

struct EmeraldBin {
    var successCount = 0
    var count = 0
    var observedSeconds: Double = 0
    var unknownStarts = 0
    var recoveredCount = 0
    var totalDuration: Double = 0
    var affectedWeeks = Set<Date>()
    var observedWeeks = Set<Date>()

    var totalChecks: Int { successCount + count }
    var availability: Double? { totalChecks > 0 ? Double(successCount) / Double(totalChecks) : nil }
    var rate: Double { observedSeconds > 0 ? Double(count) * 360_000 / observedSeconds : 0 }
    mutating func merge(_ other: Self) {
        successCount += other.successCount
        count += other.count
        observedSeconds += other.observedSeconds
        unknownStarts += other.unknownStarts
        recoveredCount += other.recoveredCount
        totalDuration += other.totalDuration
        affectedWeeks.formUnion(other.affectedWeeks)
        observedWeeks.formUnion(other.observedWeeks)
    }
}

struct EmeraldReport {
    var cells = Array(repeating: EmeraldBin(), count: 7 * 24)
    static let defaultZone = TimeZone(secondsFromGMT: 8 * 3600)!
    static func calendar(_ zone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = zone
        return calendar
    }
    static func weekStart(_ date: Date, _ calendar: Calendar) -> Date {
        calendar.dateInterval(of: .weekOfYear, for: date)!.start
    }
    func bars(hourly: Bool) -> [EmeraldBin] {
        var bars = Array(repeating: EmeraldBin(), count: hourly ? 24 : 7)
        for (i, cell) in cells.enumerated() { bars[hourly ? i % 24 : i / 24].merge(cell) }
        return bars
    }
}

// UTC Unix seconds throughout. Only the reporting layer applies a civil time zone.
final class EmeraldHistory {
    private var db: OpaquePointer?
    private(set) var unavailable = false
    private enum Value { case text(String), number(Double), null }
    private enum StoreError: Error { case transientBusy, fatal }

    init(url: URL? = nil) {
        do {
            if let url {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
            }
            guard sqlite3_open(url?.path ?? ":memory:", &db) == SQLITE_OK else { throw StoreError.fatal }
            sqlite3_busy_timeout(db, 3000)
            _ = sqlite3_exec(db, "PRAGMA journal_mode=WAL;", nil, nil, nil)
            let schema = """
                CREATE TABLE IF NOT EXISTS probes(route TEXT, at_utc REAL, source TEXT, outcome TEXT, http_status INTEGER);
                CREATE TABLE IF NOT EXISTS incidents(route TEXT, first_seen_utc REAL, start_utc REAL, recovered_utc REAL, error_category TEXT, interrupted INTEGER DEFAULT 0);
                CREATE INDEX IF NOT EXISTS incident_start ON incidents(route,start_utc);
                CREATE UNIQUE INDEX IF NOT EXISTS open_incident ON incidents(route) WHERE recovered_utc IS NULL AND interrupted=0;
                CREATE TABLE IF NOT EXISTS disconnections(route TEXT, at_utc REAL, error_category TEXT);
                CREATE INDEX IF NOT EXISTS disconnection_at ON disconnections(route,at_utc);
                CREATE TABLE IF NOT EXISTS coverage(route TEXT, start_utc REAL, end_utc REAL, closed INTEGER DEFAULT 0);
                CREATE UNIQUE INDEX IF NOT EXISTS active_coverage ON coverage(route) WHERE closed=0;
                CREATE TABLE IF NOT EXISTS gaps(route TEXT, start_utc REAL, end_utc REAL, reason TEXT);
                CREATE UNIQUE INDEX IF NOT EXISTS open_gap ON gaps(route) WHERE end_utc IS NULL;
                """
            guard sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK else { throw StoreError.fatal }
            try migrateDisconnections()
        } catch { unavailable = true }
    }
    deinit { sqlite3_close(db) }

    private func migrateDisconnections() throws {
        var version = 0
        try query("PRAGMA user_version") { version = Int(sqlite3_column_int64($0, 0)) }
        guard version < 1 else { return }
        var existing = 0
        try query("SELECT COUNT(*) FROM disconnections") { existing = Int(sqlite3_column_int64($0, 0)) }
        try query("BEGIN IMMEDIATE")
        do {
            if existing == 0 {
                var currentKey: (String, Int64)?
                var inOutage = false
                var pending: (Double, String)?
                var inserts: [(String, Double, String)] = []
                let sql = """
                    SELECT p.route, MIN(c.rowid), p.at_utc, p.source, p.outcome
                    FROM probes p
                    JOIN coverage c ON c.route = p.route AND p.at_utc BETWEEN c.start_utc AND c.end_utc
                    GROUP BY p.rowid
                    ORDER BY p.route, MIN(c.rowid), p.at_utc, p.rowid
                    """
                try query(sql) { row in
                    let route = String(cString: sqlite3_column_text(row, 0))
                    let coverageID = sqlite3_column_int64(row, 1)
                    let atUTC = sqlite3_column_double(row, 2)
                    let source = String(cString: sqlite3_column_text(row, 3))
                    let outcome = String(cString: sqlite3_column_text(row, 4))
                    if currentKey.map({ $0.0 != route || $0.1 != coverageID }) ?? true {
                        currentKey = (route, coverageID)
                        inOutage = false
                        pending = nil
                    }
                    let transport = ["timeout", "connection", "dns", "tls", "stream", "gatewayTimeout", "upstreamError"].contains(outcome)
                    if outcome == "completed" {
                        pending = nil
                        inOutage = false
                    } else if transport {
                        if inOutage {
                            if source == "automatic" { inserts.append((route, atUTC, outcome)) }
                        } else if source == "confirmation", let first = pending {
                            inserts.append((route, first.0, first.1))
                            inOutage = true
                            pending = nil
                        } else if source != "confirmation" {
                            pending = (atUTC, outcome)
                        }
                    } else {
                        pending = nil
                    }
                }
                for item in inserts {
                    try query("INSERT INTO disconnections(route,at_utc,error_category) VALUES(?,?,?)",
                              [.text(item.0), .number(item.1), .text(item.2)])
                }
            }
            try query("PRAGMA user_version = 1")
            try query("COMMIT")
        } catch {
            try? query("ROLLBACK")
            throw error
        }
    }

    private func currentStoreError() -> StoreError {
        guard let db else { return .fatal }
        let code = sqlite3_errcode(db)
        return (code == SQLITE_BUSY || code == SQLITE_LOCKED) ? .transientBusy : .fatal
    }

    private func query(_ sql: String, _ args: [Value] = [], row: (OpaquePointer) -> Void = { _ in }) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw currentStoreError() }
        defer { sqlite3_finalize(statement) }
        for (index, arg) in args.enumerated() {
            let i = Int32(index + 1)
            let rc: Int32
            switch arg {
            case .text(let s): rc = sqlite3_bind_text(statement, i, s, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            case .number(let n): rc = sqlite3_bind_double(statement, i, n)
            case .null: rc = sqlite3_bind_null(statement, i)
            }
            guard rc == SQLITE_OK else { throw currentStoreError() }
        }
        var rc = sqlite3_step(statement)
        while rc == SQLITE_ROW { row(statement); rc = sqlite3_step(statement) }
        guard rc == SQLITE_DONE else { throw currentStoreError() }
    }

    private func transaction(_ body: () throws -> Void) {
        guard !unavailable else { return }
        do {
            try query("BEGIN IMMEDIATE")
            try body()
            try query("COMMIT")
        } catch StoreError.transientBusy {
            try? query("ROLLBACK")
        } catch {
            try? query("ROLLBACK")
            unavailable = true // Never display a partial write as a successful observation.
        }
    }

    // Handles orderly breaks and unfinished sessions left by a crash. A recovery
    // across a gap cannot establish the duration or the start of a new outage.
    func interrupt(_ route: String, at date: Date, reason: String, fromLastSample: Bool = false) {
        let r = Value.text(route), t = Value.number(date.timeIntervalSince1970)
        transaction {
            try query("INSERT OR IGNORE INTO gaps SELECT route, CASE WHEN ? THEN end_utc ELSE MAX(end_utc,?) END, NULL, ? FROM coverage WHERE route=? AND closed=0",
                      [.number(fromLastSample ? 1 : 0), t, .text(reason), r])
            try query("UPDATE coverage SET closed=1 WHERE route=? AND closed=0", [r])
            try query("UPDATE incidents SET interrupted=1 WHERE route=? AND recovered_utc IS NULL AND interrupted=0", [r])
        }
    }

    struct Onset { let first: Date; let known: Bool; let category: String }
    func sample(_ route: String, at date: Date, result: EmeraldHealthMonitor.Result, source: String,
                monitored: Bool, onset: Onset?, disconnectionAt: Date? = nil, disconnectionCategory: String? = nil) {
        let r = Value.text(route), t = Value.number(date.timeIntervalSince1970)
        transaction {
            try query("INSERT INTO probes VALUES(?,?,?,?,?)", [r,t,.text(source),.text(result.outcome.rawValue),result.httpStatus.map { .number(Double($0)) } ?? .null])
            guard monitored else { return }
            try query("UPDATE gaps SET end_utc=MAX(start_utc,?) WHERE route=? AND end_utc IS NULL", [t,r])
            try query("INSERT OR IGNORE INTO coverage(route,start_utc,end_utc) VALUES(?,?,?)", [r,t,t])
            try query("UPDATE coverage SET end_utc=MAX(end_utc,?) WHERE route=? AND closed=0", [t,r])
            if let onset {
                let first = Value.number(onset.first.timeIntervalSince1970)
                try query("INSERT INTO incidents(route,first_seen_utc,start_utc,error_category) VALUES(?,?,?,?)", [r,first,onset.known ? first : .null,.text(onset.category)])
            } else if result.outcome == .completed {
                try query("UPDATE incidents SET recovered_utc=? WHERE route=? AND recovered_utc IS NULL AND interrupted=0", [t,r])
            }
            if let disconnectDate = disconnectionAt ?? onset?.first {
                let category = disconnectionCategory ?? onset?.category ?? result.outcome.rawValue
                try query("INSERT INTO disconnections(route,at_utc,error_category) VALUES(?,?,?)",
                          [r, .number(disconnectDate.timeIntervalSince1970), .text(category)])
            }
        }
    }

    func weekCount(_ route: String, at now: Date, zone: TimeZone) -> Int? {
        guard !unavailable else { return nil }
        var count = 0
        let start = EmeraldReport.weekStart(now, EmeraldReport.calendar(zone))
        do {
            try query("SELECT COUNT(*) FROM disconnections WHERE route=? AND at_utc BETWEEN ? AND ?", [.text(route),.number(start.timeIntervalSince1970),.number(now.timeIntervalSince1970)]) { count = Int(sqlite3_column_int64($0,0)) }
            return count
        } catch { return nil }
    }

    func report(_ route: String, at now: Date, weeks: Int, zone: TimeZone) -> EmeraldReport? {
        guard !unavailable else { return nil }
        let cal = EmeraldReport.calendar(zone), week = EmeraldReport.weekStart(now, cal)
        let lower = weeks > 0 ? cal.date(byAdding: .weekOfYear, value: 1-weeks, to: week)! : Date.distantPast
        let args: [Value] = [.text(route), .number(lower.timeIntervalSince1970), .number(now.timeIntervalSince1970)]
        var report = EmeraldReport()
        func index(_ d: Date) -> Int { ((cal.component(.weekday, from: d)+5)%7)*24 + cal.component(.hour, from: d) }
        do {
            try query("SELECT start_utc,end_utc FROM coverage WHERE route=? AND end_utc>=? AND start_utc<=?",args) { s in
                var cursor = max(lower,Date(timeIntervalSince1970: sqlite3_column_double(s,0)))
                let end = min(now,Date(timeIntervalSince1970: sqlite3_column_double(s,1)))
                while cursor < end {
                    let next = min(end,cal.dateInterval(of: .hour, for: cursor)!.end)
                    guard next > cursor else { break }
                    let i = index(cursor)
                    report.cells[i].observedSeconds += next.timeIntervalSince(cursor)
                    report.cells[i].observedWeeks.insert(EmeraldReport.weekStart(cursor,cal))
                    cursor = next
                }
            }
            try query("""
                SELECT p.at_utc FROM probes p
                WHERE p.route=? AND p.outcome='completed' AND p.at_utc BETWEEN ? AND ?
                  AND EXISTS (SELECT 1 FROM coverage c WHERE c.route=p.route AND p.at_utc BETWEEN c.start_utc AND c.end_utc)
                """, args) { s in
                let d = Date(timeIntervalSince1970: sqlite3_column_double(s,0)), i = index(d)
                report.cells[i].successCount += 1
                report.cells[i].observedWeeks.insert(EmeraldReport.weekStart(d, cal))
            }
            try query("SELECT at_utc FROM disconnections WHERE route=? AND at_utc BETWEEN ? AND ?",args) { s in
                let d = Date(timeIntervalSince1970: sqlite3_column_double(s,0)), i = index(d)
                report.cells[i].count += 1
                let weekStart = EmeraldReport.weekStart(d, cal)
                report.cells[i].affectedWeeks.insert(weekStart)
                report.cells[i].observedWeeks.insert(weekStart)
            }
            try query("SELECT start_utc,recovered_utc FROM incidents WHERE route=? AND start_utc BETWEEN ? AND ?",args) { s in
                let d = Date(timeIntervalSince1970: sqlite3_column_double(s,0)), i = index(d)
                if sqlite3_column_type(s,1) != SQLITE_NULL {
                    report.cells[i].recoveredCount += 1
                    report.cells[i].totalDuration += max(0,sqlite3_column_double(s,1)-d.timeIntervalSince1970)
                }
            }
            try query("SELECT first_seen_utc FROM incidents WHERE route=? AND start_utc IS NULL AND first_seen_utc BETWEEN ? AND ?", args) { row in
                let firstSeen = Date(timeIntervalSince1970: sqlite3_column_double(row, 0))
                report.cells[index(firstSeen)].unknownStarts += 1
            }
            return report
        } catch { return nil }
    }
}
