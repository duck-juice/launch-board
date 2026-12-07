import Foundation
import SQLite3

public struct StoreLimits: Sendable, Equatable {
    public var rawRetention: TimeInterval
    public var aggregateRetention: TimeInterval
    public var maxRawRows: Int
    public var maxAggregateRows: Int
    /// Hard size budget enforced with SQLite max_page_count (WAL excluded, bounded separately by journal_size_limit).
    public var maxDatabaseBytes: Int64
    /// 10 s raw for 24 h and 1 min aggregates for 7 days. A raw row with indexes is roughly 200–250 bytes, so 1 M raw rows ≈ 250 MB;
    /// 24 h of raw history is kept fully for up to ~115 running services, beyond that the row cap shortens the raw window.
    public static let standard = StoreLimits(rawRetention: 86_400, aggregateRetention: 604_800, maxRawRows: 1_000_000, maxAggregateRows: 1_000_000,
                                             maxDatabaseBytes: 512 << 20)
    public init(rawRetention: TimeInterval, aggregateRetention: TimeInterval, maxRawRows: Int, maxAggregateRows: Int, maxDatabaseBytes: Int64 = 512 << 20) {
        self.rawRetention = rawRetention; self.aggregateRetention = aggregateRetention; self.maxRawRows = maxRawRows; self.maxAggregateRows = maxAggregateRows
        self.maxDatabaseBytes = maxDatabaseBytes
    }
}

public struct StoredSample: Sendable, Equatable {
    public let date: Date
    public let session: CollectorSessionID
    public let domain: String
    public let label: String
    public let pid: Int32
    public let start: ProcessStartID?
    public let cpuPercent: Double?
    public let intervalSeconds: Double?
    public let rssBytes: UInt64?
    public let quality: CPUSampleQuality
    public init(date: Date, session: CollectorSessionID, domain: String, label: String, pid: Int32, start: ProcessStartID?, cpuPercent: Double?,
                intervalSeconds: Double?, rssBytes: UInt64?, quality: CPUSampleQuality) {
        self.date = date; self.session = session; self.domain = domain; self.label = label; self.pid = pid; self.start = start
        self.cpuPercent = cpuPercent; self.intervalSeconds = intervalSeconds; self.rssBytes = rssBytes; self.quality = quality
    }
}

public enum StoreError: LocalizedError, Equatable {
    case open(String), incompatible(String), sqlite(String), full
    public var errorDescription: String? {
        switch self {
        case let .open(text): return "이력 저장소를 열지 못했습니다: \(text)"
        case let .incompatible(text): return "이력 저장소를 사용할 수 없습니다: \(text)"
        case let .sqlite(text): return "이력 저장소 오류: \(text)"
        case .full: return "이력 저장소가 크기 상한에 도달했습니다. 오래된 기록을 정리해도 공간이 부족합니다."
        }
    }
}

/// Single-writer SQLite history. Raw samples plus per-minute aggregates with explicit metadata.
/// The collector owns the only instance; readers go through the collector's protocol, not the file.
public final class MetricStore: @unchecked Sendable {
    public static let schemaVersion = 1
    public let url: URL
    public let limits: StoreLimits
    public let serverID: ServerID
    private var db: OpaquePointer?
    private let lock = NSLock()

    public init(url: URL, serverID: ServerID, limits: StoreLimits = .standard) throws {
        self.url = url; self.limits = limits; self.serverID = serverID
        var handle: OpaquePointer?
        // SQLITE_OPEN_NOFOLLOW rejects a symlink anywhere in the path, so open through the resolved directory (e.g. /tmp → /private/tmp).
        guard let resolved = realpath(url.deletingLastPathComponent().path, nil) else { throw StoreError.open("저장소 디렉토리를 찾지 못했습니다.") }
        let directory = String(decoding: UnsafeRawBufferPointer(start: resolved, count: strlen(resolved)), as: UTF8.self)
        free(resolved)
        let path = URL(fileURLWithPath: directory, isDirectory: true).appendingPathComponent(url.lastPathComponent).path
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW
        let code = sqlite3_open_v2(path, &handle, flags, nil)
        guard code == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "코드 \(code)"
            sqlite3_close(handle)
            throw StoreError.open(message)
        }
        db = handle
        chmod(path, 0o600)
        do { try setUp() } catch { sqlite3_close(handle); db = nil; throw error }
    }
    deinit { if let db { sqlite3_close(db) } }

    public func close() { lock.lock(); defer { lock.unlock() }; if let db { sqlite3_close(db) }; db = nil }

    private func setUp() throws {
        try exec("PRAGMA busy_timeout=2000")
        try exec("PRAGMA journal_mode=WAL")
        try exec("PRAGMA synchronous=NORMAL")
        try exec("PRAGMA journal_size_limit=67108864")
        var pageSize = 4_096
        try query("PRAGMA page_size", []) { pageSize = Int($0.int(0) ?? 4_096) }
        try exec("PRAGMA max_page_count=\(max(Int(limits.maxDatabaseBytes) / max(pageSize, 512), 16))")
        try exec("CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT NOT NULL)")
        if let version = try metaValue("schema_version") {
            guard Int(version) == Self.schemaVersion else { throw StoreError.incompatible("스키마 버전 \(version)은 지원하지 않습니다(기존 파일은 변경하지 않음).") }
            guard try metaValue("server_id") == serverID.description else { throw StoreError.incompatible("다른 서버 ID의 저장소입니다(기존 파일은 변경하지 않음).") }
        }
        try exec("BEGIN IMMEDIATE")
        do {
            try exec("""
                CREATE TABLE IF NOT EXISTS raw_samples(id INTEGER PRIMARY KEY, ts REAL NOT NULL, session TEXT NOT NULL, domain TEXT NOT NULL, label TEXT NOT NULL,
                  pid INTEGER NOT NULL, start_id TEXT, cpu REAL, interval_s REAL, rss INTEGER, quality TEXT NOT NULL)
                """)
            try exec("CREATE INDEX IF NOT EXISTS raw_by_service ON raw_samples(domain, label, ts)")
            try exec("CREATE INDEX IF NOT EXISTS raw_by_ts ON raw_samples(ts)")
            try exec("""
                CREATE TABLE IF NOT EXISTS minute_aggregates(minute INTEGER NOT NULL, domain TEXT NOT NULL, label TEXT NOT NULL,
                  cpu_seconds REAL NOT NULL DEFAULT 0, measured_seconds REAL NOT NULL DEFAULT 0, cpu_max REAL,
                  rss_sum REAL NOT NULL DEFAULT 0, rss_count INTEGER NOT NULL DEFAULT 0, rss_max INTEGER,
                  samples INTEGER NOT NULL DEFAULT 0, valid_cpu INTEGER NOT NULL DEFAULT 0, UNIQUE(minute, domain, label))
                """)
            try exec("CREATE INDEX IF NOT EXISTS agg_by_minute ON minute_aggregates(minute)")
            let meta: [(String, String)] = [
                ("schema_version", String(Self.schemaVersion)), ("server_id", serverID.description),
                ("raw_retention_seconds", String(Int(limits.rawRetention))), ("aggregate_retention_seconds", String(Int(limits.aggregateRetention))),
                ("max_raw_rows", String(limits.maxRawRows)), ("max_aggregate_rows", String(limits.maxAggregateRows)), ("max_database_bytes", String(limits.maxDatabaseBytes)),
                ("aggregate_bucket_seconds", "60"), ("cpu_unit", "percent_of_one_core"), ("metric_scope", "mainPID"),
                ("cpu_aggregate", "sum(cpu_seconds)/sum(measured_seconds) over valid intervals"),
            ]
            for (key, value) in meta { try run("INSERT INTO meta(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value", [.text(key), .text(value)]) }
            try run("INSERT OR IGNORE INTO meta(key, value) VALUES('created_at', ?)", [.text(String(Date().timeIntervalSince1970))])
            try exec("COMMIT")
        } catch { try? exec("ROLLBACK"); throw error }
    }

    /// Inserts raw rows and folds valid intervals into minute aggregates in one transaction.
    /// On SQLITE_FULL the oldest rows are dropped (a quarter of raw, a tenth of aggregates) and the batch is retried once;
    /// a second failure is reported as `StoreError.full`. Returns the rows removed to make space (0 normally).
    @discardableResult
    public func record(_ samples: [StoredSample]) throws -> Int {
        guard !samples.isEmpty else { return 0 }
        lock.lock(); defer { lock.unlock() }
        do { try insert(samples); return 0 }
        catch StoreError.full {
            let raw = try scalar("SELECT count(*) FROM raw_samples"), aggregate = try scalar("SELECT count(*) FROM minute_aggregates")
            try run("DELETE FROM raw_samples WHERE id IN (SELECT id FROM raw_samples ORDER BY ts, id LIMIT ?)", [.int(Int64(max(raw / 4, 1)))]); var removed = changes()
            try run("DELETE FROM minute_aggregates WHERE rowid IN (SELECT rowid FROM minute_aggregates ORDER BY minute, rowid LIMIT ?)", [.int(Int64(max(aggregate / 10, 1)))]); removed += changes()
            try insert(samples)
            return removed
        }
    }
    private func insert(_ samples: [StoredSample]) throws {
        try exec("BEGIN IMMEDIATE")
        do {
            for sample in samples {
                try run("INSERT INTO raw_samples(ts, session, domain, label, pid, start_id, cpu, interval_s, rss, quality) VALUES(?,?,?,?,?,?,?,?,?,?)", [
                    .real(sample.date.timeIntervalSince1970), .text(sample.session.description), .text(sample.domain), .text(sample.label), .int(Int64(sample.pid)),
                    sample.start.map { .text($0.description) } ?? .null, sample.cpuPercent.map { .real($0) } ?? .null,
                    sample.intervalSeconds.map { .real($0) } ?? .null, sample.rssBytes.map { .int(Int64(clamping: $0)) } ?? .null, .text(sample.quality.rawValue),
                ])
                let valid = sample.quality == .valid && sample.cpuPercent != nil && (sample.intervalSeconds ?? 0) > 0
                let measured = valid ? sample.intervalSeconds! : 0
                let cpuSeconds = valid ? sample.cpuPercent! / 100 * measured : 0
                try run("""
                    INSERT INTO minute_aggregates(minute, domain, label, cpu_seconds, measured_seconds, cpu_max, rss_sum, rss_count, rss_max, samples, valid_cpu)
                    VALUES(?,?,?,?,?,?,?,?,?,1,?)
                    ON CONFLICT(minute, domain, label) DO UPDATE SET
                      cpu_seconds = cpu_seconds + excluded.cpu_seconds, measured_seconds = measured_seconds + excluded.measured_seconds,
                      cpu_max = CASE WHEN excluded.cpu_max IS NULL THEN cpu_max WHEN cpu_max IS NULL THEN excluded.cpu_max ELSE max(cpu_max, excluded.cpu_max) END,
                      rss_sum = rss_sum + excluded.rss_sum, rss_count = rss_count + excluded.rss_count,
                      rss_max = CASE WHEN excluded.rss_max IS NULL THEN rss_max WHEN rss_max IS NULL THEN excluded.rss_max ELSE max(rss_max, excluded.rss_max) END,
                      samples = samples + 1, valid_cpu = valid_cpu + excluded.valid_cpu
                    """, [
                    .int(Int64(floor(sample.date.timeIntervalSince1970 / 60))), .text(sample.domain), .text(sample.label), .real(cpuSeconds), .real(measured),
                    valid ? .real(sample.cpuPercent!) : .null, .real(sample.rssBytes.map { Double($0) } ?? 0), .int(sample.rssBytes == nil ? 0 : 1),
                    sample.rssBytes.map { .int(Int64(clamping: $0)) } ?? .null, .int(valid ? 1 : 0),
                ])
            }
            try exec("COMMIT")
        } catch { try? exec("ROLLBACK"); throw error }
    }

    /// Applies retention and row caps; oldest rows go first. Returns removed raw and aggregate rows.
    @discardableResult
    public func prune(now: Date = Date()) throws -> (raw: Int, aggregate: Int) {
        lock.lock(); defer { lock.unlock() }
        try exec("BEGIN IMMEDIATE")
        do {
            var raw = 0, aggregate = 0
            try run("DELETE FROM raw_samples WHERE ts < ?", [.real(now.timeIntervalSince1970 - limits.rawRetention)]); raw += changes()
            try run("DELETE FROM minute_aggregates WHERE minute < ?", [.int(Int64(floor((now.timeIntervalSince1970 - limits.aggregateRetention) / 60)))]); aggregate += changes()
            let rawExcess = try scalar("SELECT count(*) FROM raw_samples") - limits.maxRawRows
            if rawExcess > 0 { try run("DELETE FROM raw_samples WHERE id IN (SELECT id FROM raw_samples ORDER BY ts, id LIMIT ?)", [.int(Int64(rawExcess))]); raw += changes() }
            let aggregateExcess = try scalar("SELECT count(*) FROM minute_aggregates") - limits.maxAggregateRows
            if aggregateExcess > 0 { try run("DELETE FROM minute_aggregates WHERE rowid IN (SELECT rowid FROM minute_aggregates ORDER BY minute, rowid LIMIT ?)", [.int(Int64(aggregateExcess))]); aggregate += changes() }
            try exec("COMMIT")
            return (raw, aggregate)
        } catch { try? exec("ROLLBACK"); throw error }
    }

    public func counts() throws -> (raw: Int, aggregate: Int) {
        lock.lock(); defer { lock.unlock() }
        return (try scalar("SELECT count(*) FROM raw_samples"), try scalar("SELECT count(*) FROM minute_aggregates"))
    }

    public func metadata() throws -> [String: String] {
        lock.lock(); defer { lock.unlock() }
        var result: [String: String] = [:]
        try query("SELECT key, value FROM meta", []) { row in result[row.text(0) ?? ""] = row.text(1) ?? "" }
        return result
    }

    public func history(_ query: HistoryQuery, now: Date = Date()) throws -> MetricHistory {
        let until = query.until ?? now
        let maxPoints = min(max(query.maxPoints ?? HistoryQuery.defaultMaxPoints, 1), HistoryQuery.maxPointsLimit)
        let resolution: HistoryResolution = query.resolution == .auto ? (until.timeIntervalSince(query.since) <= 7_200 ? .raw : .minute) : query.resolution
        lock.lock(); defer { lock.unlock() }
        var points: [MetricPoint] = []
        if resolution == .raw {
            try self.query("SELECT ts, interval_s, cpu, rss, pid, quality FROM raw_samples WHERE domain = ? AND label = ? AND ts >= ? AND ts <= ? ORDER BY ts DESC, id DESC LIMIT ?",
                           [.text(query.domain), .text(query.label), .real(query.since.timeIntervalSince1970), .real(until.timeIntervalSince1970), .int(Int64(maxPoints + 1))]) { row in
                let end = Date(timeIntervalSince1970: row.double(0) ?? 0)
                let interval = row.double(1)
                let cpu = row.double(2)
                let quality = row.text(5).flatMap(CPUSampleQuality.init(rawValue:))
                let rss = row.int(3).map { UInt64(max($0, 0)) }
                points.append(MetricPoint(start: end.addingTimeInterval(-(interval ?? 0)), end: end, cpuPercent: cpu, cpuMaxPercent: cpu, rssBytes: rss, rssMaxBytes: rss,
                                          samples: 1, validCPUSamples: quality == .valid && cpu != nil ? 1 : 0, pid: row.int(4).map { Int32(clamping: $0) }, quality: quality))
            }
        } else {
            try self.query("""
                SELECT minute, cpu_seconds, measured_seconds, cpu_max, rss_sum, rss_count, rss_max, samples, valid_cpu FROM minute_aggregates
                WHERE domain = ? AND label = ? AND minute >= ? AND minute <= ? ORDER BY minute DESC LIMIT ?
                """, [.text(query.domain), .text(query.label), .int(Int64(floor(query.since.timeIntervalSince1970 / 60))),
                      .int(Int64(floor(until.timeIntervalSince1970 / 60))), .int(Int64(maxPoints + 1))]) { row in
                let start = Date(timeIntervalSince1970: Double(row.int(0) ?? 0) * 60)
                let measured = row.double(2) ?? 0
                let rssCount = row.int(5) ?? 0
                points.append(MetricPoint(start: start, end: start.addingTimeInterval(60), cpuPercent: measured > 0 ? (row.double(1) ?? 0) / measured * 100 : nil,
                                          cpuMaxPercent: row.double(3), rssBytes: rssCount > 0 ? UInt64(max((row.double(4) ?? 0) / Double(rssCount), 0)) : nil,
                                          rssMaxBytes: row.int(6).map { UInt64(max($0, 0)) }, samples: Int(row.int(7) ?? 0), validCPUSamples: Int(row.int(8) ?? 0), pid: nil, quality: nil))
            }
        }
        let truncated = points.count > maxPoints
        if truncated { points.removeLast(points.count - maxPoints) }
        return MetricHistory(serverID: serverID, domain: query.domain, label: query.label, resolution: resolution, since: query.since, until: until,
                             points: points.reversed(), truncated: truncated, rawRetentionSeconds: limits.rawRetention, aggregateRetentionSeconds: limits.aggregateRetention)
    }

    // MARK: - SQLite helpers (caller holds `lock` where needed)

    enum Value { case int(Int64), real(Double), text(String), null }
    struct Row {
        let statement: OpaquePointer
        func double(_ index: Int32) -> Double? { sqlite3_column_type(statement, index) == SQLITE_NULL ? nil : sqlite3_column_double(statement, index) }
        func int(_ index: Int32) -> Int64? { sqlite3_column_type(statement, index) == SQLITE_NULL ? nil : sqlite3_column_int64(statement, index) }
        func text(_ index: Int32) -> String? { sqlite3_column_text(statement, index).map { String(cString: $0) } }
    }
    private func connection() throws -> OpaquePointer { guard let db else { throw StoreError.sqlite("저장소가 닫혔습니다.") }; return db }
    private func failure(_ db: OpaquePointer) -> StoreError {
        sqlite3_errcode(db) & 0xff == SQLITE_FULL ? .full : .sqlite(String(cString: sqlite3_errmsg(db)))
    }
    private func exec(_ sql: String) throws {
        let db = try connection()
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw failure(db) }
    }
    private func changes() -> Int { db.map { Int(sqlite3_changes($0)) } ?? 0 }
    private func prepare(_ sql: String, _ values: [Value]) throws -> OpaquePointer {
        let db = try connection()
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw failure(db) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let code: Int32
            switch value {
            case let .int(number): code = sqlite3_bind_int64(statement, index, number)
            case let .real(number): code = sqlite3_bind_double(statement, index, number)
            case let .text(text): code = sqlite3_bind_text(statement, index, text, -1, transient)
            case .null: code = sqlite3_bind_null(statement, index)
            }
            guard code == SQLITE_OK else { sqlite3_finalize(statement); throw failure(db) }
        }
        return statement
    }
    private func run(_ sql: String, _ values: [Value]) throws {
        let statement = try prepare(sql, values)
        defer { sqlite3_finalize(statement) }
        let code = sqlite3_step(statement)
        guard code == SQLITE_DONE || code == SQLITE_ROW else { throw failure(try connection()) }
    }
    private func query(_ sql: String, _ values: [Value], _ each: (Row) -> Void) throws {
        let statement = try prepare(sql, values)
        defer { sqlite3_finalize(statement) }
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_ROW { each(Row(statement: statement)); continue }
            guard code == SQLITE_DONE else { throw failure(try connection()) }
            return
        }
    }
    private func scalar(_ sql: String) throws -> Int {
        var value = 0
        try query(sql, []) { value = Int($0.int(0) ?? 0) }
        return value
    }
    private func metaValue(_ key: String) throws -> String? {
        var value: String?
        try query("SELECT value FROM meta WHERE key = ?", [.text(key)]) { value = $0.text(0) }
        return value
    }
}
