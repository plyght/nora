import Foundation
import SQLite3

nonisolated struct LiveHeartRateReading: Sendable {
    let date: Date
    let bpm: Double
    let hrv: Double?
    let stress: Double?
}

nonisolated final class LiveHeartRateStore: @unchecked Sendable {
    static let shared = LiveHeartRateStore(
        url: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("live-heart-rate.sqlite")
    )

    private let url: URL
    private let queue = DispatchQueue(label: "nora.live-heart-rate", qos: .utility)
    private var database: OpaquePointer?
    private var insert: OpaquePointer?
    /// Only touched on `queue`.
    private var lastPrune: Date?

    init(url: URL) { self.url = url }

    deinit { close() }

    func record(_ reading: LiveHeartRateReading) {
        queue.async {
            guard self.open(create: true), let insert = self.insert else { return }
            sqlite3_bind_int64(insert, 1, Self.milliseconds(reading.date))
            sqlite3_bind_double(insert, 2, reading.bpm)
            if let hrv = reading.hrv { sqlite3_bind_double(insert, 3, hrv) }
            else { sqlite3_bind_null(insert, 3) }
            if let stress = reading.stress { sqlite3_bind_double(insert, 4, stress) }
            else { sqlite3_bind_null(insert, 4) }
            let status = sqlite3_step(insert)
            sqlite3_reset(insert)
            if status != SQLITE_DONE { RingTrace.record("Live history write failed code=\(status)") }
            self.pruneIfDue()
        }
    }

    /// Raw beats are only needed for the recent trace; the 5-minute bins feed the
    /// 30-day chart. Drop anything older, at most once an hour. Runs on `queue`.
    private func pruneIfDue() {
        let now = Date.now
        if let lastPrune, now.timeIntervalSince(lastPrune) < 3_600 { return }
        lastPrune = now
        let beatsCutoff = Self.milliseconds(now.addingTimeInterval(-86_400))
        let binsCutoff = Self.milliseconds(now.addingTimeInterval(-30 * 86_400)) / 300_000
        let sql = """
            DELETE FROM live_beats WHERE captured_ms < \(beatsCutoff);
            DELETE FROM live_heart_rate_bins WHERE bucket < \(binsCutoff);
            """
        if sqlite3_exec(database, sql, nil, nil, nil) != SQLITE_OK {
            RingTrace.record("Live history prune failed code=\(sqlite3_errcode(database))")
        }
    }

    func recent() async -> [LiveHeartRateReading] {
        await read("""
            SELECT captured_ms, bpm, hrv, stress FROM live_beats
            WHERE captured_ms >= min(?, (SELECT max(captured_ms) FROM live_beats))
            ORDER BY captured_ms DESC LIMIT 900
            """, since: .now.addingTimeInterval(-600)) { row in
            LiveHeartRateReading(
                date: Self.date(row), bpm: sqlite3_column_double(row, 1),
                hrv: sqlite3_column_type(row, 2) == SQLITE_NULL ? nil : sqlite3_column_double(row, 2),
                stress: sqlite3_column_type(row, 3) == SQLITE_NULL ? nil : sqlite3_column_double(row, 3)
            )
        }.reversed()
    }

    func history() async -> [TimedValue] {
        await read("""
            SELECT first_ms, total_bpm / sample_count FROM live_heart_rate_bins
            WHERE bucket >= (? / 300000) ORDER BY bucket
            """, since: .now.addingTimeInterval(-30 * 86_400)) { row in
            TimedValue(date: Self.date(row), value: sqlite3_column_double(row, 1))
        }
    }

    func clear() {
        queue.async {
            self.close()
            for suffix in ["-wal", "-shm", ""] {
                try? FileManager.default.removeItem(atPath: self.url.path + suffix)
            }
        }
    }

    private func read<T: Sendable>(
        _ sql: String, since cutoff: Date, row: @escaping @Sendable (OpaquePointer) -> T
    ) async -> [T] {
        await withCheckedContinuation { continuation in
            queue.async {
                var statement: OpaquePointer?
                guard self.open(create: false),
                      sqlite3_prepare_v2(self.database, sql, -1, &statement, nil) == SQLITE_OK,
                      let statement else {
                    continuation.resume(returning: [])
                    return
                }
                defer { sqlite3_finalize(statement) }
                sqlite3_bind_int64(statement, 1, Self.milliseconds(cutoff))
                var result: [T] = []
                while sqlite3_step(statement) == SQLITE_ROW { result.append(row(statement)) }
                continuation.resume(returning: result)
            }
        }
    }

    private func open(create: Bool) -> Bool {
        if database != nil { return true }
        if create {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        } else if !FileManager.default.fileExists(atPath: url.path) {
            return false
        }
        let sql = """
            PRAGMA journal_mode=WAL;
            PRAGMA synchronous=NORMAL;
            CREATE TABLE IF NOT EXISTS live_beats (
                captured_ms INTEGER PRIMARY KEY, bpm REAL NOT NULL, hrv REAL, stress REAL
            );
            CREATE TABLE IF NOT EXISTS live_heart_rate_bins (
                bucket INTEGER PRIMARY KEY, first_ms INTEGER NOT NULL, total_bpm REAL NOT NULL, sample_count INTEGER NOT NULL
            );
            CREATE TRIGGER IF NOT EXISTS roll_up_live_heart_rate AFTER INSERT ON live_beats
            BEGIN
                INSERT INTO live_heart_rate_bins VALUES (NEW.captured_ms / 300000, NEW.captured_ms, NEW.bpm, 1)
                ON CONFLICT(bucket) DO UPDATE SET
                    first_ms = min(first_ms, excluded.first_ms),
                    total_bpm = total_bpm + excluded.total_bpm,
                    sample_count = sample_count + 1;
            END;
            """
        guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK,
              sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK,
              sqlite3_prepare_v2(database, "INSERT OR IGNORE INTO live_beats VALUES (?, ?, ?, ?)", -1, &insert, nil) == SQLITE_OK else {
            RingTrace.record("Live history open failed code=\(sqlite3_errcode(database))")
            close()
            return false
        }
        return true
    }

    private func close() {
        if let insert { sqlite3_finalize(insert) }
        if let database { sqlite3_close(database) }
        insert = nil
        database = nil
    }

    private static func date(_ row: OpaquePointer) -> Date {
        Date(timeIntervalSince1970: Double(sqlite3_column_int64(row, 0)) / 1000)
    }

    private static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }
}
