import Foundation
import SQLite3

struct EmeraldBin: Equatable {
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

struct EmeraldReport: Equatable {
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

private struct CivilTimeBucketer {
    private let zone: TimeZone
    private let fixedOffset: Double?
    private var cal: Calendar?
    private var segStart: Double = .nan
    private var segEnd: Double = .nan
    private var segOffset: Double = 0
    private var cachedWeekStart: Date = .distantPast
    private var cachedWeekStartKey: Int64 = Int64.min

    init(zone: TimeZone, reference: Date) {
        self.zone = zone
        let offsetNow = zone.secondsFromGMT(for: reference)
        let epoch = Date(timeIntervalSince1970: 0)
        if zone.nextDaylightSavingTimeTransition(after: epoch) == nil,
           zone.nextDaylightSavingTimeTransition(after: reference) == nil,
           zone.secondsFromGMT(for: epoch) == offsetNow {
            self.fixedOffset = Double(offsetNow)
            self.cal = nil
        } else {
            self.fixedOffset = nil
            self.cal = nil
        }
    }

    private mutating func calendar() -> Calendar {
        if let cal { return cal }
        let created = EmeraldReport.calendar(zone)
        cal = created
        return created
    }

    @inline(__always)
    private static func floorDiv(_ a: Int64, _ b: Int64) -> Int64 {
        let q = a / b
        let r = a % b
        return (r != 0 && ((r < 0) != (b < 0))) ? q - 1 : q
    }

    private mutating func offsetAndTransition(for utc: Double) -> (offset: Double, transitionEnd: Double) {
        if let fixedOffset { return (fixedOffset, Double.greatestFiniteMagnitude) }
        if utc >= segStart && utc < segEnd {
            return (segOffset, segEnd)
        }
        let date = Date(timeIntervalSince1970: utc)
        let offset = Double(zone.secondsFromGMT(for: date))
        let nextTrans = zone.nextDaylightSavingTimeTransition(after: date)?.timeIntervalSince1970 ?? Double.greatestFiniteMagnitude
        // Validity lower bound: at least `utc` itself (and earlier if same offset, but monotonic sweeps move forward).
        segStart = utc
        segEnd = nextTrans
        segOffset = offset
        return (offset, nextTrans)
    }

    @inline(__always)
    mutating func bucket(for utc: Double) -> (index: Int, weekStart: Date, hourEnd: Double) {
        let (offset, transitionEnd) = offsetAndTransition(for: utc)
        let localInt = Int64(floor(utc + offset))
        let hourNum = Self.floorDiv(localInt, 3600)
        let dayNum = Self.floorDiv(hourNum, 24)
        let hourOfDay = Int(hourNum - dayNum * 24)
        let shifted = dayNum + 3 // 1970-01-01 is Thursday (ISO Monday=0 -> 3)
        let weekday = Int(shifted - Self.floorDiv(shifted, 7) * 7)
        let weekDayNum = dayNum - Int64(weekday)
        if weekDayNum != cachedWeekStartKey {
            cachedWeekStartKey = weekDayNum
            if fixedOffset != nil {
                cachedWeekStart = Date(timeIntervalSince1970: Double(weekDayNum) * 86_400.0 - offset)
            } else {
                cachedWeekStart = EmeraldReport.weekStart(Date(timeIntervalSince1970: utc), calendar())
            }
        }
        let hourEnd = min(transitionEnd, Double((hourNum + 1) * 3600) - offset)
        return (weekday * 24 + hourOfDay, cachedWeekStart, hourEnd)
    }

    mutating func weekStart(for date: Date) -> Date {
        if let offset = fixedOffset {
            let localInt = Int64(floor(date.timeIntervalSince1970 + offset))
            let dayNum = Self.floorDiv(localInt, 86_400)
            let shifted = dayNum + 3
            let weekday = Int(shifted - Self.floorDiv(shifted, 7) * 7)
            let weekDayNum = dayNum - Int64(weekday)
            return Date(timeIntervalSince1970: Double(weekDayNum) * 86_400.0 - offset)
        }
        return EmeraldReport.weekStart(date, calendar())
    }

    mutating func lowerBound(weeks: Int, from weekStart: Date) -> Double {
        guard weeks > 0 else { return Date.distantPast.timeIntervalSince1970 }
        if fixedOffset != nil {
            return weekStart.timeIntervalSince1970 + Double(1 - weeks) * 7.0 * 86_400.0
        }
        return calendar().date(byAdding: .weekOfYear, value: 1 - weeks, to: weekStart)!.timeIntervalSince1970
    }
}

// UTC Unix seconds throughout. Only the reporting layer applies a civil time zone.
final class EmeraldHistory {
    private var db: OpaquePointer?
    private(set) var unavailable = false
    private enum Value { case text(String), number(Double), null }
    private enum StoreError: Error { case transientBusy, fatal }

    private struct ReportCacheKey: Hashable {
        let route: String
        let weeks: Int
        let zoneID: String
        let zoneOffset: Int
    }

    private struct CachedReport {
        let mutationVersion: UInt64
        let dataVersion: Int64
        let weekStartSec: Double
        let cachedNowSec: Double
        let maxTimestampSec: Double
        let report: EmeraldReport
    }

    private var mutationVersion: UInt64 = 0
    private var reportCache: [ReportCacheKey: CachedReport] = [:]
    private var stmtCache: [String: OpaquePointer] = [:]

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
                CREATE INDEX IF NOT EXISTS probes_route_outcome_at ON probes(route,outcome,at_utc);
                CREATE TABLE IF NOT EXISTS incidents(route TEXT, first_seen_utc REAL, start_utc REAL, recovered_utc REAL, error_category TEXT, interrupted INTEGER DEFAULT 0);
                CREATE INDEX IF NOT EXISTS incident_start ON incidents(route,start_utc);
                CREATE UNIQUE INDEX IF NOT EXISTS open_incident ON incidents(route) WHERE recovered_utc IS NULL AND interrupted=0;
                CREATE TABLE IF NOT EXISTS disconnections(route TEXT, at_utc REAL, error_category TEXT);
                CREATE INDEX IF NOT EXISTS disconnection_at ON disconnections(route,at_utc);
                CREATE TABLE IF NOT EXISTS coverage(route TEXT, start_utc REAL, end_utc REAL, closed INTEGER DEFAULT 0);
                CREATE INDEX IF NOT EXISTS coverage_route_range ON coverage(route,start_utc,end_utc);
                CREATE UNIQUE INDEX IF NOT EXISTS active_coverage ON coverage(route) WHERE closed=0;
                CREATE TABLE IF NOT EXISTS gaps(route TEXT, start_utc REAL, end_utc REAL, reason TEXT);
                CREATE UNIQUE INDEX IF NOT EXISTS open_gap ON gaps(route) WHERE end_utc IS NULL;
                """
            guard sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK else { throw StoreError.fatal }
            try migrateDisconnections()
        } catch { unavailable = true }
    }
    deinit {
        for stmt in stmtCache.values { sqlite3_finalize(stmt) }
        stmtCache.removeAll()
        sqlite3_close(db)
    }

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

    private func prepared(_ sql: String) throws -> OpaquePointer {
        if let cached = stmtCache[sql] {
            sqlite3_reset(cached)
            sqlite3_clear_bindings(cached)
            return cached
        }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw currentStoreError() }
        stmtCache[sql] = statement
        return statement
    }

    private func queryCached(_ sql: String, _ args: [Value] = [], row: (OpaquePointer) -> Void = { _ in }) throws {
        let statement = try prepared(sql)
        defer { sqlite3_reset(statement) }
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
            try queryCached("BEGIN IMMEDIATE")
            try body()
            try queryCached("COMMIT")
            mutationVersion &+= 1
            reportCache.removeAll(keepingCapacity: true)
        } catch StoreError.transientBusy {
            try? queryCached("ROLLBACK")
        } catch {
            try? queryCached("ROLLBACK")
            unavailable = true // Never display a partial write as a successful observation.
        }
    }

    // Handles orderly breaks and unfinished sessions left by a crash. A recovery
    // across a gap cannot establish the duration or the start of a new outage.
    func interrupt(_ route: String, at date: Date, reason: String, fromLastSample: Bool = false) {
        let r = Value.text(route), t = Value.number(date.timeIntervalSince1970)
        transaction {
            try queryCached("INSERT OR IGNORE INTO gaps SELECT route, CASE WHEN ? THEN end_utc ELSE MAX(end_utc,?) END, NULL, ? FROM coverage WHERE route=? AND closed=0",
                            [.number(fromLastSample ? 1 : 0), t, .text(reason), r])
            try queryCached("UPDATE coverage SET closed=1 WHERE route=? AND closed=0", [r])
            try queryCached("UPDATE incidents SET interrupted=1 WHERE route=? AND recovered_utc IS NULL AND interrupted=0", [r])
        }
    }

    struct Onset { let first: Date; let known: Bool; let category: String }
    func sample(_ route: String, at date: Date, result: EmeraldHealthMonitor.Result, source: String,
                monitored: Bool, onset: Onset?, disconnectionAt: Date? = nil, disconnectionCategory: String? = nil) {
        let r = Value.text(route), t = Value.number(date.timeIntervalSince1970)
        transaction {
            try queryCached("INSERT INTO probes VALUES(?,?,?,?,?)", [r,t,.text(source),.text(result.outcome.rawValue),result.httpStatus.map { .number(Double($0)) } ?? .null])
            guard monitored else { return }
            try queryCached("UPDATE gaps SET end_utc=MAX(start_utc,?) WHERE route=? AND end_utc IS NULL", [t,r])
            try queryCached("INSERT OR IGNORE INTO coverage(route,start_utc,end_utc) VALUES(?,?,?)", [r,t,t])
            try queryCached("UPDATE coverage SET end_utc=MAX(end_utc,?) WHERE route=? AND closed=0", [t,r])
            if let onset {
                let first = Value.number(onset.first.timeIntervalSince1970)
                try queryCached("INSERT INTO incidents(route,first_seen_utc,start_utc,error_category) VALUES(?,?,?,?)", [r,first,onset.known ? first : .null,.text(onset.category)])
            } else if result.outcome == .completed {
                try queryCached("UPDATE incidents SET recovered_utc=? WHERE route=? AND recovered_utc IS NULL AND interrupted=0", [t,r])
            }
            if let disconnectDate = disconnectionAt ?? onset?.first {
                let category = disconnectionCategory ?? onset?.category ?? result.outcome.rawValue
                try queryCached("INSERT INTO disconnections(route,at_utc,error_category) VALUES(?,?,?)",
                                [r, .number(disconnectDate.timeIntervalSince1970), .text(category)])
            }
        }
    }

    private func currentDataVersion() throws -> Int64 {
        var version: Int64 = 0
        try queryCached("PRAGMA data_version") { version = sqlite3_column_int64($0, 0) }
        return version
    }

    func report(_ route: String, at now: Date, weeks: Int, zone: TimeZone) -> EmeraldReport? {
        guard !unavailable else { return nil }
        var bucketer = CivilTimeBucketer(zone: zone, reference: now)
        let week = bucketer.weekStart(for: now)
        let weekStartSec = week.timeIntervalSince1970
        let nowSec = now.timeIntervalSince1970
        let cacheKey = ReportCacheKey(route: route, weeks: weeks, zoneID: zone.identifier, zoneOffset: zone.secondsFromGMT(for: now))
        do {
            let dataVersion = try currentDataVersion()
            if let cached = reportCache[cacheKey],
               cached.mutationVersion == mutationVersion,
               cached.dataVersion == dataVersion,
               cached.weekStartSec == weekStartSec,
               (nowSec == cached.cachedNowSec || (nowSec >= cached.maxTimestampSec && cached.cachedNowSec >= cached.maxTimestampSec)) {
                return cached.report
            }

            let lowerSec = bucketer.lowerBound(weeks: weeks, from: week)
            let args: [Value] = [.text(route), .number(lowerSec), .number(nowSec)]
            var report = EmeraldReport()
            var maxObservedRowTs = -Double.greatestFiniteMagnitude
            var mergedCoverage: [(Double, Double)] = []
            mergedCoverage.reserveCapacity(64)
            var lastObservedWeek = Array<Date?>(repeating: nil, count: 7 * 24)
            var lastAffectedWeek = Array<Date?>(repeating: nil, count: 7 * 24)

            @inline(__always)
            func markObserved(_ cellIdx: Int, _ weekStart: Date) {
                if lastObservedWeek[cellIdx] != weekStart {
                    lastObservedWeek[cellIdx] = weekStart
                    report.cells[cellIdx].observedWeeks.insert(weekStart)
                }
            }

            try queryCached("SELECT start_utc,end_utc FROM coverage WHERE route=? AND end_utc>=? AND start_utc<=? ORDER BY start_utc,end_utc", args) { s in
                let rawStart = sqlite3_column_double(s, 0)
                let rawEnd = sqlite3_column_double(s, 1)
                if rawEnd > maxObservedRowTs { maxObservedRowTs = rawEnd }
                if rawStart <= rawEnd {
                    if let last = mergedCoverage.last, rawStart <= last.1 {
                        if rawEnd > last.1 { mergedCoverage[mergedCoverage.count - 1].1 = rawEnd }
                    } else {
                        mergedCoverage.append((rawStart, rawEnd))
                    }
                }
                var cursor = max(lowerSec, rawStart)
                let end = min(nowSec, rawEnd)
                while cursor < end {
                    let b = bucketer.bucket(for: cursor)
                    let next = min(end, b.hourEnd)
                    guard next > cursor else { break }
                    report.cells[b.index].observedSeconds += next - cursor
                    markObserved(b.index, b.weekStart)
                    cursor = next
                }
            }

            if !mergedCoverage.isEmpty {
                var covIdx = 0
                let covCount = mergedCoverage.count
                try queryCached(
                    "SELECT at_utc FROM probes WHERE route=? AND outcome='completed' AND at_utc BETWEEN ? AND ? ORDER BY at_utc",
                    args
                ) { s in
                    let t = sqlite3_column_double(s, 0)
                    if t > maxObservedRowTs { maxObservedRowTs = t }
                    while covIdx < covCount && mergedCoverage[covIdx].1 < t {
                        covIdx += 1
                    }
                    if covIdx < covCount && mergedCoverage[covIdx].0 <= t {
                        let b = bucketer.bucket(for: t)
                        report.cells[b.index].successCount += 1
                        markObserved(b.index, b.weekStart)
                    }
                }
            }

            try queryCached("SELECT at_utc FROM disconnections WHERE route=? AND at_utc BETWEEN ? AND ? ORDER BY at_utc", args) { s in
                let t = sqlite3_column_double(s, 0)
                if t > maxObservedRowTs { maxObservedRowTs = t }
                let b = bucketer.bucket(for: t)
                report.cells[b.index].count += 1
                if lastAffectedWeek[b.index] != b.weekStart {
                    lastAffectedWeek[b.index] = b.weekStart
                    report.cells[b.index].affectedWeeks.insert(b.weekStart)
                }
                markObserved(b.index, b.weekStart)
            }

            try queryCached("SELECT start_utc,recovered_utc FROM incidents WHERE route=? AND start_utc BETWEEN ? AND ? ORDER BY start_utc", args) { s in
                let startSec = sqlite3_column_double(s, 0)
                if startSec > maxObservedRowTs { maxObservedRowTs = startSec }
                let b = bucketer.bucket(for: startSec)
                if sqlite3_column_type(s, 1) != SQLITE_NULL {
                    let recovered = sqlite3_column_double(s, 1)
                    if recovered > maxObservedRowTs { maxObservedRowTs = recovered }
                    report.cells[b.index].recoveredCount += 1
                    report.cells[b.index].totalDuration += max(0, recovered - startSec)
                }
            }

            try queryCached("SELECT first_seen_utc FROM incidents WHERE route=? AND start_utc IS NULL AND first_seen_utc BETWEEN ? AND ? ORDER BY first_seen_utc", args) { row in
                let firstSeen = sqlite3_column_double(row, 0)
                if firstSeen > maxObservedRowTs { maxObservedRowTs = firstSeen }
                let b = bucketer.bucket(for: firstSeen)
                report.cells[b.index].unknownStarts += 1
            }

            // Track any rows beyond `now` so a cached report never hides future records if `now` advances.
            var globalMaxTs = maxObservedRowTs
            try queryCached(
                """
                SELECT MAX(t) FROM (
                    SELECT MAX(end_utc) AS t FROM coverage WHERE route=?
                    UNION ALL SELECT MAX(at_utc) FROM probes WHERE route=? AND outcome='completed'
                    UNION ALL SELECT MAX(at_utc) FROM disconnections WHERE route=?
                    UNION ALL SELECT MAX(start_utc) FROM incidents WHERE route=?
                    UNION ALL SELECT MAX(first_seen_utc) FROM incidents WHERE route=? AND start_utc IS NULL
                )
                """,
                [.text(route), .text(route), .text(route), .text(route), .text(route)]
            ) { row in
                if sqlite3_column_type(row, 0) != SQLITE_NULL {
                    let v = sqlite3_column_double(row, 0)
                    if v > globalMaxTs { globalMaxTs = v }
                }
            }

            if reportCache.count >= 16 { reportCache.removeAll(keepingCapacity: true) }
            reportCache[cacheKey] = CachedReport(
                mutationVersion: mutationVersion,
                dataVersion: dataVersion,
                weekStartSec: weekStartSec,
                cachedNowSec: nowSec,
                maxTimestampSec: globalMaxTs,
                report: report
            )
            return report
        } catch { return nil }
    }
}
