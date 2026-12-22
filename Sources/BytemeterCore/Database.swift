import Foundation
import SQLite3

public enum BytemeterError: Error, CustomStringConvertible {
    case open(String)
    case sql(String, String)

    public var description: String {
        switch self {
        case .open(let m): return "could not open the database: \(m)"
        case .sql(let s, let m): return "SQL failed: \(m) [\(s)]"
        }
    }
}

/// SQLite is told to keep the text we hand it, rather than assuming the buffer
/// outlives the call. Without this, bound strings can be freed before use.
private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public enum Binding {
    case int(Int64)
    case text(String)
}

/// A single prepared statement, wrapped so the call sites read as SQL rather
/// than as C pointer juggling.
public final class Statement {
    fileprivate var handle: OpaquePointer?
    private let sql: String

    fileprivate init(db: OpaquePointer?, sql: String) throws {
        self.sql = sql
        guard sqlite3_prepare_v2(db, sql, -1, &handle, nil) == SQLITE_OK else {
            throw BytemeterError.sql(sql, String(cString: sqlite3_errmsg(db)))
        }
    }

    deinit { sqlite3_finalize(handle) }

    fileprivate func bind(_ values: [Binding]) {
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            switch value {
            case .int(let v): sqlite3_bind_int64(handle, index, v)
            case .text(let v): sqlite3_bind_text(handle, index, v, -1, sqliteTransient)
            }
        }
    }

    public func int(_ column: Int32) -> Int64 { sqlite3_column_int64(handle, column) }

    /// False for SQL NULL, which `int` would read as 0.
    public func isNotNull(_ column: Int32) -> Bool { sqlite3_column_type(handle, column) != SQLITE_NULL }

    public func uint(_ column: Int32) -> UInt64 {
        let v = sqlite3_column_int64(handle, column)
        return v < 0 ? 0 : UInt64(v)
    }

    public func string(_ column: Int32) -> String {
        guard let c = sqlite3_column_text(handle, column) else { return "" }
        return String(cString: c)
    }
}

/// Not thread safe by itself. One serial queue owns it; see Sampler.
public final class Database {
    private var handle: OpaquePointer?
    public let path: String

    /// Where a failed transaction is reported. Standard error by default;
    /// replaceable so the self-test can count the lines.
    public var log: (String) -> Void = { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }

    /// True between BEGIN and COMMIT or ROLLBACK of `inTransaction`.
    private var transactionOpen = false
    /// The first write that failed inside the open transaction, kept even if
    /// the caller swallowed it, so the transaction can never commit without it.
    private var transactionFault: Error?
    /// Transactions rolled back in a row. The first one is logged, the rest
    /// only counted, so a full disk says so once rather than every 5 seconds.
    public private(set) var failedTransactionsInARow = 0
    /// When the current run of failed transactions began, or nil while they
    /// commit. With a full disk the figures stop moving and nothing else
    /// looks wrong, so the menu says so from this.
    public private(set) var failingSince: Date?
    /// The moment a run of failures is stamped with. The clock by default;
    /// replaceable so the self-test can fix the moment the menu names.
    public var clock: () -> Date = { Date() }
    /// Told the SQL text of every statement just before SQLite prepares it,
    /// through `run`, `query` and `exec` alike. Nil by default, which costs
    /// one check per statement; set by the self-test to read the plans of
    /// the statements the engine really runs, rather than copies of them.
    /// Set after `init`, so the migration's statements are never seen.
    public var statementObserver: ((String) -> Void)?

    /// Sums over stretches of `samples` that are over, by where each starts,
    /// kept for the menu bar figure and the menu; see `settledTotals`.
    private var settled: [Int64: (range: MinuteRange, totals: Totals, dataVersion: Int64)] = [:]
    /// The figures ask from five starts: today, the last 7 and 30 days, the
    /// month or cycle, and all time. The rest is room for a new day's starts.
    private static let mostSettled = 8
    /// True while `writeBuckets` runs, whose rows it accounts for itself.
    private var writingBuckets = false
    /// How many times `settledTotals` summed a whole stretch from the table
    /// rather than use the sum it kept. For the self-test and the measurements.
    public private(set) var settledSumsRead = 0

    public init(path: String) throws {
        self.path = path
        let folder = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)

        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK, db != nil else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
            throw BytemeterError.open(message)
        }
        handle = db
        sqlite3_busy_timeout(handle, Self.busyWait)
        watchSampleRows()
        try exec("PRAGMA journal_mode=WAL;")
        try exec("PRAGMA synchronous=NORMAL;")
        try migrate()
    }

    /// Makes `folder` if need be and closes it to every other account on the
    /// Mac, and so everything in it: the database, the dashboard, the export
    /// and any copy beside them. For the app's own folder, which holds app and
    /// network names; a folder named on the command line is its owner's to set.
    public static func keepPrivate(folder: String) {
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder)
    }

    /// How long a statement waits for another connection's write lock, in
    /// milliseconds, before it fails as busy. Ordinary writes hold it for
    /// milliseconds, so this is reached only when something holds it far
    /// longer, such as another process bringing the file up to date.
    public static let busyWait: Int32 = 3_000

    /// How long an open that finds the file out of date waits for the write
    /// lock, in milliseconds. Whoever holds it may be upgrading the same file:
    /// the app on its first launch after an update, say, while a `--dashboard`
    /// run opens it too. On a large file that takes far longer than any
    /// ordinary write. When the lock comes free the upgrade is usually done,
    /// and the waiting open has nothing left to do; if it was not, because
    /// the other upgrade failed and rolled back, the waiting open does it.
    /// An open of a file that is already up to date never waits here at all.
    public static let migrationWait: Int32 = 60_000

    /// The schema version this build writes and reads. Raise it with each new
    /// step in `migrate()`.
    public static let schemaVersion: Int64 = 4

    /// Open an existing database for reading only, for `--demo`, which must
    /// leave its folder exactly as it found it.
    ///
    /// Opened immutable: no migration, no journal mode, no locks, and nothing
    /// written, not even the -wal and -shm files that WAL mode normally keeps
    /// beside the database. Immutable means SQLite reads the main file alone,
    /// so a write-ahead log that still holds changes is refused rather than
    /// silently ignored, and so is a file at a different schema version.
    public init(readOnlyPath path: String) throws {
        self.path = path
        guard FileManager.default.fileExists(atPath: path) else {
            throw BytemeterError.open("there is no database at \(path)")
        }
        let wal = (try? FileManager.default.attributesOfItem(atPath: path + "-wal"))?[.size] as? NSNumber
        if let size = wal, size.int64Value > 0 {
            throw BytemeterError.open("\(path) has changes in its write-ahead log that are not in the file yet. "
                                      + "Quit whatever has it open, then try again")
        }
        let uri = URL(fileURLWithPath: path).absoluteString + "?immutable=1"
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(uri, &db, flags, nil) == SQLITE_OK, db != nil else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
            sqlite3_close(db)
            throw BytemeterError.open(message)
        }
        handle = db
        var version: Int64 = -1
        try query("PRAGMA user_version;") { version = $0.int(0) }
        // An older file can be brought up to date with --dashboard; nothing in
        // this build can bring a newer one back, so the two say different things.
        if version < Self.schemaVersion {
            throw BytemeterError.open("\(path) is at schema version \(version) and this build reads version "
                                      + "\(Self.schemaVersion). Run Bytemeter --dashboard on its folder once to "
                                      + "bring it up to date")
        }
        if version > Self.schemaVersion {
            throw BytemeterError.open("\(path) is at schema version \(version), from a later Bytemeter than this "
                                      + "build, which reads version \(Self.schemaVersion). Update this Bytemeter "
                                      + "to read it")
        }
    }

    deinit { sqlite3_close(handle) }

    // MARK: - Plumbing

    public func exec(_ sql: String) throws {
        try guardOpenTransaction(sql)
        // Free-form SQL can drop or empty a table without changing a row
        // SQLite reports, so a kept sum never outlives one.
        settled = [:]
        do { try rawExec(sql) } catch { noteFault(error); throw error }
    }

    public func run(_ sql: String, _ binds: [Binding] = []) throws {
        try guardOpenTransaction(sql)
        // An insert or an update is always reported row by row, and ends a
        // kept sum only if it touches `samples`. Anything else might be a
        // delete of a whole table, which is not reported; see `settledTotals`.
        if !(sql.hasPrefix("INSERT") || sql.hasPrefix("UPDATE")) { settled = [:] }
        do {
            let statement = try prepare(sql)
            statement.bind(binds)
            let result = sqlite3_step(statement.handle)
            guard result == SQLITE_DONE || result == SQLITE_ROW else {
                throw BytemeterError.sql(sql, String(cString: sqlite3_errmsg(handle)))
            }
        } catch {
            noteFault(error)
            throw error
        }
    }

    /// The one place a `Statement` is made, so `statementObserver` sees each.
    private func prepare(_ sql: String) throws -> Statement {
        statementObserver?(sql)
        return try Statement(db: handle, sql: sql)
    }

    /// SQLite prepares these itself, inside `sqlite3_exec`, so the observer
    /// is told here too.
    private func rawExec(_ sql: String) throws {
        statementObserver?(sql)
        var error: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(handle, sql, nil, nil, &error) != SQLITE_OK {
            let message = error.map { String(cString: $0) } ?? "unknown"
            sqlite3_free(error)
            throw BytemeterError.sql(sql, message)
        }
    }

    /// Inside a transaction, refuse to run anything once it has gone wrong.
    /// Two ways it can: a write already failed, or SQLite ended the
    /// transaction itself, which it does on a full disk or an I/O error.
    /// In the second case a statement run now would not join the
    /// transaction but commit on its own, which is how a baseline used to
    /// move forward while the bytes it measured were lost.
    private func guardOpenTransaction(_ sql: String) throws {
        guard transactionOpen else { return }
        if let fault = transactionFault { throw fault }
        if sqlite3_get_autocommit(handle) != 0 {
            let error = BytemeterError.sql(sql, "the transaction was already ended by SQLite, so this was not run")
            transactionFault = error
            throw error
        }
    }

    private func noteFault(_ error: Error) {
        if transactionOpen && transactionFault == nil { transactionFault = error }
    }

    /// Throws if the statement cannot be prepared, and also if it stops
    /// part way: a read that ends on an error is reported, never passed off
    /// as the end of its rows.
    public func query(_ sql: String, _ binds: [Binding] = [], each: (Statement) -> Void) throws {
        let statement = try prepare(sql)
        statement.bind(binds)
        while true {
            let result = sqlite3_step(statement.handle)
            if result == SQLITE_ROW { each(statement); continue }
            guard result == SQLITE_DONE else {
                throw BytemeterError.sql(sql, String(cString: sqlite3_errmsg(handle)))
            }
            return
        }
    }

    /// Run `body` as one transaction: all of it commits, or none of it does.
    /// Any failure rolls the lot back and is thrown, including a write whose
    /// error `body` caught and ignored, and SQLite ending the transaction on
    /// its own. Not reentrant.
    public func inTransaction(_ body: () throws -> Void) throws {
        guard !transactionOpen else {
            throw BytemeterError.sql("BEGIN IMMEDIATE;", "a transaction is already open on this connection")
        }
        try rawExec("BEGIN IMMEDIATE;")
        transactionOpen = true
        transactionFault = nil
        defer {
            transactionOpen = false
            transactionFault = nil
        }
        do {
            try body()
            if let fault = transactionFault { throw fault }
            guard sqlite3_get_autocommit(handle) == 0 else {
                throw BytemeterError.sql("COMMIT;", "the transaction was already ended by SQLite")
            }
            try rawExec("COMMIT;")
        } catch {
            if sqlite3_get_autocommit(handle) == 0 { try? rawExec("ROLLBACK;") }
            throw error
        }
    }

    /// The same, for callers with nothing to do about a failure but carry
    /// on: true if it committed. A failure is logged the first time only,
    /// and the end of a run of failures is logged once too. `failingSince`
    /// is set at the first failure of a run and cleared by the next commit.
    @discardableResult
    public func transaction(_ body: () throws -> Void) -> Bool {
        do {
            try inTransaction(body)
            if failedTransactionsInARow > 0 {
                log("Bytemeter: writing again after \(failedTransactionsInARow) failed attempts.")
                failedTransactionsInARow = 0
            }
            failingSince = nil
            return true
        } catch {
            if failedTransactionsInARow == 0 {
                failingSince = clock()
                let oneLine = "\(error)".split(whereSeparator: \.isWhitespace).joined(separator: " ")
                log("Bytemeter: a write failed and was rolled back, so nothing was half written: \(oneLine). "
                    + "Further failures are counted but not logged until a write succeeds.")
            }
            failedTransactionsInARow += 1
            return false
        }
    }

    // MARK: - Schema

    private func userVersion() throws -> Int64 {
        var version: Int64 = 0
        try query("PRAGMA user_version;") { version = $0.int(0) }
        return version
    }

    /// Bring the file up to `schemaVersion`, as one transaction.
    ///
    /// Two processes can open the same file at once, the app and a
    /// `--dashboard` run for example. Both read the version, both find it
    /// old, and one waits for the other's write lock, for up to
    /// `migrationWait` rather than the ordinary `busyWait`. So the version is read
    /// again once the lock is held, and if the other process has already
    /// done the work there is nothing left to do. Every step, the version
    /// number with it, commits together or not at all, so a failure leaves
    /// the file as it was and the next launch tries again.
    private func migrate() throws {
        guard try userVersion() < Self.schemaVersion else { return }
        sqlite3_busy_timeout(handle, Self.migrationWait)
        defer { sqlite3_busy_timeout(handle, Self.busyWait) }
        try exec("BEGIN IMMEDIATE;")
        do {
            let version = try userVersion()
            if version < Self.schemaVersion {
                try migrateSteps(from: version)
                try exec("PRAGMA user_version=\(Self.schemaVersion);")
            }
            try exec("COMMIT;")
        } catch {
            try? exec("ROLLBACK;")
            throw error
        }
    }

    private func migrateSteps(from version: Int64) throws {
        if version < 1 {
            try exec("""
            CREATE TABLE IF NOT EXISTS samples(
                minute    INTEGER NOT NULL,
                iface     TEXT    NOT NULL,
                ssid      TEXT    NOT NULL,
                bytes_in  INTEGER NOT NULL DEFAULT 0,
                bytes_out INTEGER NOT NULL DEFAULT 0,
                idle      INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY(minute, iface, ssid)
            );
            CREATE TABLE IF NOT EXISTS proc_samples(
                minute    INTEGER NOT NULL,
                proc      TEXT    NOT NULL,
                bytes_in  INTEGER NOT NULL DEFAULT 0,
                bytes_out INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY(minute, proc)
            );
            CREATE TABLE IF NOT EXISTS state(
                key   TEXT PRIMARY KEY,
                value TEXT NOT NULL
            );
            CREATE TABLE IF NOT EXISTS events(
                ts     INTEGER NOT NULL,
                kind   TEXT    NOT NULL,
                detail TEXT    NOT NULL DEFAULT ''
            );
            CREATE INDEX IF NOT EXISTS idx_events_ts      ON events(ts);
            """)
        }

        if version < 2 {
            // Version 2 marks rows whose minute is an estimate.
            try exec("ALTER TABLE samples ADD COLUMN estimated INTEGER NOT NULL DEFAULT 0;")
            // A brand new database has nothing to mark and nothing to report.
            if version >= 1 {
                let result = try markPastSpreads()
                let detail = "Marked \(result.rows) minute rows as estimated, from \(result.gaps) earlier gaps "
                    + "whose traffic was spread evenly rather than measured minute by minute. "
                    + "\(result.skipped) gap events could not be read and were left unmarked. "
                    + "No byte moved: totals are unchanged, only the timing of those rows is uncertain."
                // With `run`, which throws: the record of the backfill
                // commits with the backfill or not at all.
                try run("INSERT INTO events(ts,kind,detail) VALUES(?,?,?);",
                        [.int(Int64(Date().timeIntervalSince1970)), .text("estimated_backfill"), .text(detail)])
            }
        }

        if version < 3 {
            // Version 3 keeps how many of a row's bytes are estimated, not
            // only a mark. The 90-day tidy up gave a collapsed hour the mark
            // of any minute in it, so the measured bytes around a wake or a
            // restart came to count as estimated too. A row marked before
            // this step was counted as estimated in full, so that is what it
            // keeps, and every figure reads exactly as it did. Nothing the
            // user sees changes, so no event is written.
            //
            // The mark stays, and is still written with MAX, for an older
            // build that opens this file. Its app and --dashboard open it
            // without migrating, because they only migrate a file older than
            // they are, and read the mark. The estimated rows it writes leave
            // est_in and est_out at 0, and so do the hours its tidy up
            // collapses, so their estimated share reads low here. Its --demo
            // refuses the file, because it reads only its own version.
            try exec("""
            ALTER TABLE samples ADD COLUMN est_in INTEGER NOT NULL DEFAULT 0;
            ALTER TABLE samples ADD COLUMN est_out INTEGER NOT NULL DEFAULT 0;
            UPDATE samples SET est_in=bytes_in, est_out=bytes_out WHERE estimated!=0;
            """)
        }

        if version < 4 {
            // Version 4 drops the two indexes on minute alone. Each table's
            // primary key already starts with minute, so every range the
            // engine reads, sums, marks or prunes is searched on the primary
            // key's index instead, never scanned, and the extra indexes only
            // cost space, about a fifth of the file, and a second index to
            // write for every row the sampler adds. A new database is made
            // without them.
            //
            // An older build opens this file as before: it only migrates a
            // file older than it is, never makes these indexes again, and its
            // queries search the primary key here too. Its --demo refuses the
            // file, because it reads only its own version.
            try exec("""
            DROP INDEX IF EXISTS idx_samples_minute;
            DROP INDEX IF EXISTS idx_proc_minute;
            """)
        }
    }

    /// Before version 2 nothing recorded which rows were spread. Each spread
    /// wrote a `gap_` event at the wake moment saying how many minutes it
    /// covered, and those are exactly the minutes ending at the event, so the
    /// rows can be found without guessing. `gap_too_long` is left out: it put
    /// its bytes in a single minute and never fired before this version.
    ///
    /// The wake minute is marked too, although it also holds bytes measured
    /// after waking. Conservative on purpose: a mixed minute is drawn as
    /// estimated rather than an estimate drawn as measured.
    private func markPastSpreads() throws -> (gaps: Int, rows: Int64, skipped: Int) {
        var spreads: [(ts: Int64, detail: String)] = []
        try query("""
            SELECT ts, detail FROM events
            WHERE kind LIKE 'gap\\_%' ESCAPE '\\' AND kind != 'gap_too_long' ORDER BY ts;
            """) { spreads.append(($0.int(0), $0.string(1))) }

        var gaps = 0
        var rows: Int64 = 0
        var skipped = 0
        for spread in spreads {
            guard let window = Ledger.spreadWindow(eventTs: spread.ts, detail: spread.detail) else {
                skipped += 1
                continue
            }
            try run("""
                UPDATE samples SET estimated=1
                WHERE iface=? AND minute>=? AND minute<=? AND estimated=0;
                """, [.text(window.iface), .int(window.firstMinute), .int(window.lastMinute)])
            rows += Int64(sqlite3_changes(handle))
            gaps += 1
        }
        return (gaps, rows, skipped)
    }

    // MARK: - A sum that is kept

    /// The sum of `range`, a stretch of `samples` that is over, read from the
    /// table once and then kept for as long as nothing in it can have changed.
    /// `sum` is the query; this only decides whether it has to run.
    ///
    /// It exists for the menu bar figure, which is asked for after every
    /// reading. On 90 days of minute rows the all time figure took 20
    /// milliseconds every 5 seconds, nearly all of it adding up hours that
    /// ended long ago. The menu asks for five such figures each time it
    /// opens. `Aggregator.runningTotals` splits its range at the
    /// start of the current hour, keeps the earlier part here and reads the
    /// current hour fresh each time.
    ///
    /// A kept sum is thrown away by anything that could change a row in
    /// its stretch:
    /// 1. `writeBuckets`, when a bucket falls inside the stretch, as the
    ///    minutes of a sleep do when they are filled in on waking;
    /// 2. any other change to a row of `samples` on this connection, whatever
    ///    made it, such as the 90-day tidy up. SQLite reports each through
    ///    its update hook; see `watchSampleRows`;
    /// 3. anything run through `exec`, and anything through `run` but an
    ///    insert or an update, because emptying or dropping a table outright
    ///    is the one change SQLite makes without reporting a row;
    /// 4. a commit by another connection or process, which moves
    ///    `PRAGMA data_version`.
    /// One sum is kept for each start. Asked for a stretch with the same
    /// start and a later end, as each new hour does, the minutes between are
    /// added to it rather than the whole stretch read again.
    ///
    /// Only a sum that was really read is kept. `sum` answers nil when its
    /// read failed, and then nothing is kept and nil comes back, so a read
    /// that failed once is not carried into every later figure. The same
    /// goes for a `data_version` that cannot be read: with no way to tell
    /// whether another connection has written, nothing is kept or trusted.
    public func settledTotals(_ range: MinuteRange, sum: (MinuteRange) -> Totals?) -> Totals? {
        guard let version = dataVersion() else {
            settled = [:]
            return sum(range)
        }
        if let kept = settled[range.start], kept.dataVersion == version, kept.range.end <= range.end {
            if kept.range.end == range.end { return kept.totals }
            settled[range.start] = nil
            guard let added = sum(MinuteRange(start: kept.range.end, end: range.end)) else { return nil }
            settled[range.start] = (range, kept.totals + added, version)
            return kept.totals + added
        }
        settled[range.start] = nil
        settledSumsRead += 1
        guard let totals = sum(range) else { return nil }
        if settled.count >= Self.mostSettled { settled = [:] }
        settled[range.start] = (range, totals, version)
        return totals
    }

    /// Changes each time another connection commits to the file, and never
    /// for this connection's own writes. Nil if it cannot be read.
    private func dataVersion() -> Int64? {
        var version: Int64?
        try? query("PRAGMA data_version;") { version = $0.int(0) }
        return version
    }

    /// Has SQLite say whenever a row of `samples` is inserted, updated or
    /// deleted on this connection. `writeBuckets` knows which minutes it
    /// writes and settles those itself; every other change ends the kept
    /// sums, so a new way of writing the table cannot leave it stale. The hook
    /// only clears a value: it runs inside the statement making the change,
    /// where nothing may be asked of the connection.
    private func watchSampleRows() {
        sqlite3_update_hook(handle, { context, _, _, table, _ in
            guard let context, let table, strcmp(table, "samples") == 0 else { return }
            let database = Unmanaged<Database>.fromOpaque(context).takeUnretainedValue()
            if !database.writingBuckets { database.settled = [:] }
        }, Unmanaged.passUnretained(self).toOpaque())
    }

    // MARK: - State

    public func state(_ key: String) -> String? {
        var value: String?
        try? query("SELECT value FROM state WHERE key=?;", [.text(key)]) { value = $0.string(0) }
        return value
    }

    /// Forgiving: a failure is dropped. Inside a transaction it still rolls
    /// the transaction back; see `inTransaction`.
    public func setState(_ key: String, _ value: String) {
        try? writeState(key, value)
    }

    public func writeState(_ key: String, _ value: String) throws {
        try run("INSERT INTO state(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value;",
                [.text(key), .text(value)])
    }

    public func flag(_ key: String, default fallback: Bool) -> Bool {
        guard let raw = state(key) else { return fallback }
        return raw == "1" || raw == "true"
    }

    public func number(_ key: String, default fallback: Int64) -> Int64 {
        guard let raw = state(key), let value = Int64(raw) else { return fallback }
        return value
    }

    // MARK: - Raw counters

    /// Every saved baseline. One saved before sources were kept is given one
    /// where the database can say: earlier versions stored the source of the
    /// whole last snapshot under `counter_source`. If that was the 64 bit
    /// counter, so was every baseline. If it was the 32 bit one, a value
    /// that fits in 32 bits is taken as 32 bit, and the ledger works out the
    /// rest (see `Ledger.assumedSource`).
    public func baselines() -> [String: RawCounter] {
        var out: [String: RawCounter] = [:]
        try? query("SELECT key, value FROM state WHERE key LIKE 'raw:%';") { row in
            let iface = String(row.string(0).dropFirst(4))
            if let counter = RawCounter(encoded: row.string(1)) { out[iface] = counter }
        }
        if out.values.contains(where: { $0.source == nil }),
           let legacy = state(StateKey.counterSource).flatMap(CounterSource.init(rawValue:)) {
            for (iface, counter) in out where counter.source == nil {
                var known = counter
                let fits32 = counter.bytesIn <= UInt64(UInt32.max) && counter.bytesOut <= UInt64(UInt32.max)
                known.source = legacy == .ifdata32 && fits32 ? .ifdata32 : .mib64
                out[iface] = known
            }
        }
        return out
    }

    public func writeBaselines(_ baselines: [String: RawCounter]) throws {
        for (iface, counter) in baselines.sorted(by: { $0.key < $1.key }) {
            try writeState(StateKey.rawCounter(iface), counter.encoded)
        }
    }

    // MARK: - Events

    /// The newest events at or before `ts`, newest first. Only what had
    /// happened by then, so a page drawn as of an earlier moment does not
    /// list events from after it.
    public func recentEvents(upTo ts: Int64, limit: Int) -> [LedgerEvent] {
        var events: [LedgerEvent] = []
        try? query("SELECT ts, kind, detail FROM events WHERE ts<=? ORDER BY ts DESC LIMIT ?;",
                   [.int(ts), .int(Int64(limit))]) { row in
            events.append(LedgerEvent(ts: row.int(0), kind: row.string(1), detail: row.string(2)))
        }
        return events
    }

    // MARK: - Writes
    //
    // The writes throw, for a transaction that must stop at the first
    // failure, which is what `writeReading` builds on for the sampler. A
    // forgiving write, such as `setState` or `addProcBuckets`, drops the
    // error, for callers with nothing to do about it. Inside a transaction
    // even a forgiving write cannot let a commit through without its rows:
    // the failure is remembered and the transaction rolls back.

    public func writeEvents(_ events: [LedgerEvent]) throws {
        for event in events {
            try run("INSERT INTO events(ts,kind,detail) VALUES(?,?,?);",
                    [.int(event.ts), .text(event.kind), .text(event.detail)])
        }
    }

    /// Add traffic to minute buckets. `idle` uses MIN so that a minute with any
    /// activity at all counts as active; only a wholly idle minute stays idle.
    ///
    /// An estimated bucket adds its bytes to `est_in` and `est_out` as well,
    /// and a measured one adds nothing there, so a minute keeps exactly how
    /// much of it is estimated. The wake minute after a sleep is the case that
    /// needs it: it holds the end of the spread and then the bytes measured
    /// after waking, and only the first part is estimated. `estimated` still
    /// uses MAX, so bytes measured into a minute later never clear its mark,
    /// which is all a build before schema version 3 reads.
    ///
    /// `estimatedIdle`, when given, is the flag for the estimated buckets in
    /// place of `idle`; measured buckets always take `idle`. See `writeReading`.
    public func writeBuckets(_ buckets: [BucketDelta], ssid: String, idle: Bool, estimatedIdle: Bool? = nil) throws {
        guard !buckets.isEmpty else { return }
        // A bucket in a stretch whose sum is kept ends that sum; a bucket
        // after it, which is every ordinary reading, leaves it standing.
        settled = settled.filter { _, kept in
            !buckets.contains { $0.minute >= kept.range.start && $0.minute < kept.range.end }
        }
        writingBuckets = true
        defer { writingBuckets = false }
        let sql = """
        INSERT INTO samples(minute,iface,ssid,bytes_in,bytes_out,idle,estimated,est_in,est_out)
        VALUES(?,?,?,?,?,?,?,?,?)
        ON CONFLICT(minute,iface,ssid) DO UPDATE SET
            bytes_in  = bytes_in  + excluded.bytes_in,
            bytes_out = bytes_out + excluded.bytes_out,
            idle      = MIN(idle, excluded.idle),
            estimated = MAX(estimated, excluded.estimated),
            est_in    = est_in    + excluded.est_in,
            est_out   = est_out   + excluded.est_out;
        """
        for bucket in buckets {
            let bucketIdle = bucket.estimated ? (estimatedIdle ?? idle) : idle
            try run(sql, [.int(bucket.minute), .text(bucket.iface), .text(ssid),
                           .int(Int64(bitPattern: bucket.bytesIn)),
                           .int(Int64(bitPattern: bucket.bytesOut)),
                           .int(bucketIdle ? 1 : 0),
                           .int(bucket.estimated ? 1 : 0),
                           .int(bucket.estimated ? Int64(bitPattern: bucket.bytesIn) : 0),
                           .int(bucket.estimated ? Int64(bitPattern: bucket.bytesOut) : 0)])
        }
    }

    /// Everything one reading writes, in this order: the buckets, the
    /// baselines, the events, and which counter the interfaces were read
    /// from, which is left alone when `counterSource` is nil. Every write
    /// throws, for use inside `inTransaction` or `transaction`, so a reading
    /// is written whole or not at all.
    ///
    /// Estimated buckets from a reading after a sleep are written idle.
    /// Nobody can type into a sleeping Mac, and waking it is itself input,
    /// so the wake moment's flag would book a night's Power Nap and backup
    /// traffic as someone at the keyboard. Estimated buckets for any other
    /// reason, and every measured bucket, take `idle`. A wake minute that
    /// also holds measured traffic still ends active if anyone was there,
    /// because a minute keeps the lower flag.
    public func writeReading(_ outcome: IngestOutcome, ssid: String, idle: Bool, reason: GapReason,
                             counterSource: CounterSource?) throws {
        try writeBuckets(outcome.buckets, ssid: ssid, idle: idle, estimatedIdle: reason == .sleep || idle)
        try writeBaselines(outcome.baselines)
        try writeEvents(outcome.events)
        if let source = counterSource {
            try writeState(StateKey.counterSource, source.rawValue)
        }
    }

    /// One per-app sample, forgiving: a failure is dropped. Outside a
    /// transaction it makes its own, so a sample of 25 apps is one commit
    /// where it was 25, each its own write to the log, and it lands whole or
    /// not at all. A failure here is dropped without touching
    /// `failingSince`, which speaks for the interface readings alone.
    public func addProcBuckets(minute: Int64, deltas: [String: (bytesIn: UInt64, bytesOut: UInt64)]) {
        let moved = deltas.filter { $0.value.bytesIn > 0 || $0.value.bytesOut > 0 }
        guard !moved.isEmpty else { return }
        let sql = """
        INSERT INTO proc_samples(minute,proc,bytes_in,bytes_out) VALUES(?,?,?,?)
        ON CONFLICT(minute,proc) DO UPDATE SET
            bytes_in  = bytes_in  + excluded.bytes_in,
            bytes_out = bytes_out + excluded.bytes_out;
        """
        func write() {
            for (name, delta) in moved {
                try? run(sql, [.int(minute), .text(name),
                               .int(Int64(bitPattern: delta.bytesIn)),
                               .int(Int64(bitPattern: delta.bytesOut))])
            }
        }
        if transactionOpen { write() } else { try? inTransaction(write) }
    }
}
