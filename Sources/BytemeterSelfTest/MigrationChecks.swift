import Foundation
import SQLite3
import BytemeterCore

// Checks for the schema steps an existing database goes through when a new
// build opens it: the version 3 estimated bytes, the version 4 drop of two indexes, and two processes
// migrating the same file at once.

// MARK: - The version 3 migration keeps every figure exactly as it was

func checkVersion3KeepsEveryFigure() {
    // A schema 2 database, as 1.0.0 created it: version 1's tables, then the estimated column.
    let path = scratchFolder + "v2_\(UUID().uuidString).db"
    var sql = schemaVersion1 + """
    ALTER TABLE samples ADD COLUMN estimated INTEGER NOT NULL DEFAULT 0;
    PRAGMA user_version=2;

    """
    // Six hours on two interfaces and two networks, written with 1.0.0's
    // upsert: an hour asleep spread on en0, ending in a wake minute that
    // also holds bytes measured after waking, and a short spread on en1.
    let start: Int64 = 29_500_000
    func write(_ step: Int64, _ iface: String, _ ssid: String, _ bytesIn: Int64, _ bytesOut: Int64, estimated: Bool) {
        sql += """
        INSERT INTO samples(minute,iface,ssid,bytes_in,bytes_out,idle,estimated)
        VALUES(\(start + step),'\(iface)','\(ssid)',\(bytesIn),\(bytesOut),0,\(estimated ? 1 : 0))
        ON CONFLICT(minute,iface,ssid) DO UPDATE SET bytes_in=bytes_in+excluded.bytes_in,
            bytes_out=bytes_out+excluded.bytes_out, idle=MIN(idle,excluded.idle), estimated=MAX(estimated,excluded.estimated);

        """
    }
    for step in Int64(0)..<360 {
        if (61...120).contains(step) { write(step, "en0", ssidPlaceholder, 200_003, 20_001, estimated: true) }
        if !(61..<120).contains(step) {
            write(step, "en0", ssidPlaceholder, 1_000 + step * 37 % 500, 100 + step % 13, estimated: false)
        }
        if (180..<240).contains(step) { write(step, "en1", "Cafe", 50_000 + step, 3_000, estimated: (200...202).contains(step)) }
    }
    check(rawExec(path, sql), "the schema 2 fixture builds")

    // The figures as 1.0.0 worked them out, from the mark.
    let minutesBefore = rawRows(path, """
        SELECT minute, SUM(bytes_in), SUM(bytes_out),
               SUM(CASE WHEN estimated!=0 THEN bytes_in ELSE 0 END), SUM(CASE WHEN estimated!=0 THEN bytes_out ELSE 0 END)
        FROM samples GROUP BY minute ORDER BY minute;
        """)
    func markedTotals(_ range: MinuteRange) -> Totals {
        let row = rawRows(path, """
            SELECT COALESCE(SUM(bytes_in),0), COALESCE(SUM(bytes_out),0),
                   COALESCE(SUM(CASE WHEN estimated!=0 THEN bytes_in ELSE 0 END),0),
                   COALESCE(SUM(CASE WHEN estimated!=0 THEN bytes_out ELSE 0 END),0)
            FROM samples WHERE minute>=\(range.start) AND minute<\(range.end);
            """).first ?? [-1, -1, -1, -1]
        return Totals(bytesIn: UInt64(row[0]), bytesOut: UInt64(row[1]), estimatedIn: UInt64(row[2]), estimatedOut: UInt64(row[3]))
    }
    let whole = MinuteRange(start: start, end: start + 360)
    let wakeMinute = MinuteRange(start: start + 120, end: start + 121)
    let ranges = (Int64(0)..<6).map { MinuteRange(start: start + $0 * 60, end: start + $0 * 60 + 60) }
        + [whole, MinuteRange(start: start + 61, end: start + 121), wakeMinute, MinuteRange(start: start + 200, end: start + 202)]
    let totalsBefore = ranges.map(markedTotals)
    let wholeBefore = markedTotals(whole)
    let rowsBefore = rawInt(path, "SELECT COUNT(*) FROM samples;")
    expect(minutesBefore.count, 360, "the fixture has a row for every minute")
    check(wholeBefore.estimatedIn > 0 && wholeBefore.estimatedOut > 0, "the fixture has estimated rows")
    expect(markedTotals(wakeMinute).estimatedIn, markedTotals(wakeMinute).bytesIn,
           "1.0.0 counts the wake minute as estimated in full, measured bytes included")

    // The read only open, which --demo uses, refuses it rather than reading it wrongly or upgrading it.
    var refusal = ""
    do { _ = try Database(readOnlyPath: path) } catch { refusal = "\(error)" }
    check(refusal.contains("is at schema version 2 and this build reads version 4. Run Bytemeter --dashboard on its folder once"),
          "a version 2 database is refused read only, with the reason and what to do, got: \(refusal)")
    expect(rawInt(path, "PRAGMA user_version;"), 2, "and is left at version 2")

    do {
        let db = try! Database(path: path)                             // runs the migration
        let aggregator = Aggregator(db: db, cal: london)
        expect(rawInt(path, "PRAGMA user_version;"), 4, "a version 2 database is brought to version 4")
        expect(rawInt(path, "SELECT COUNT(*) FROM samples WHERE estimated!=0 AND (est_in!=bytes_in OR est_out!=bytes_out);"), 0,
               "every marked row keeps exactly its bytes as estimated")
        expect(rawInt(path, "SELECT COUNT(*) FROM samples WHERE estimated=0 AND (est_in!=0 OR est_out!=0);"), 0,
               "and every unmarked row none")
        expect(rawInt(path, "SELECT COUNT(*) FROM samples;"), rowsBefore, "the step leaves the row count alone")
        expect(rawInt(path, "SELECT COUNT(*) FROM events;"), 0, "and writes no event, because nothing the user sees changes")
        expect(aggregator.minuteRows(MinuteRange(start: 0, end: .max)).map {
                   [$0.minute, Int64($0.bytesIn), Int64($0.bytesOut), Int64($0.estimatedIn), Int64($0.estimatedOut)]
               }, minutesBefore, "every minute reads as it did before the step, estimated share included")
        // A closure rather than `aggregator.totals` itself, which kept the
        // database open after this block, and the read only open below needs
        // it closed, with its write-ahead log folded into the file.
        expect(ranges.map { aggregator.totals($0) }, totalsBefore,
               "every total reads as it did before the step, estimated share included")
    }

    let everyRow = "SELECT minute, bytes_in, bytes_out, idle, estimated, est_in, est_out FROM samples ORDER BY minute, iface, ssid;"
    let rowsAfter = rawRows(path, everyRow)
    _ = try! Database(path: path)
    expect(rawRows(path, everyRow), rowsAfter, "opening it again changes nothing")

    do {
        let reader = try Database(readOnlyPath: path)
        expect(Aggregator(db: reader, cal: london).totals(whole), wholeBefore,
               "a version 4 database opens read only, with the same figures")
    } catch {
        check(false, "a version 4 database opens read only: \(error)")
    }
}

// MARK: - The version 4 migration drops the two indexes on minute alone

/// Every row a query returns, each as its columns read as text and joined,
/// so rows with text in them can be compared whole.
private func rawLines(_ path: String, _ sql: String) -> [String] {
    var handle: OpaquePointer?
    var statement: OpaquePointer?
    guard sqlite3_open(path, &handle) == SQLITE_OK else { return [] }
    defer { sqlite3_finalize(statement); sqlite3_close(handle) }
    guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else { return [] }
    var lines: [String] = []
    while sqlite3_step(statement) == SQLITE_ROW {
        lines.append((0..<sqlite3_column_count(statement)).map { column in
            sqlite3_column_text(statement, column).map { String(cString: $0) } ?? "NULL"
        }.joined(separator: "|"))
    }
    return lines
}

func checkVersion4DropsTheMinuteIndexes() {
    let minuteIndexes = "SELECT COUNT(*) FROM sqlite_master WHERE type='index' AND name IN ('idx_samples_minute','idx_proc_minute');"
    let eventsIndex = "SELECT COUNT(*) FROM sqlite_master WHERE type='index' AND name='idx_events_ts';"
    // Two hours of rows on two interfaces and an app, as a version 3 build wrote them.
    var sql = schemaVersion1 + """
        ALTER TABLE samples ADD COLUMN estimated INTEGER NOT NULL DEFAULT 0;
        ALTER TABLE samples ADD COLUMN est_in INTEGER NOT NULL DEFAULT 0;
        ALTER TABLE samples ADD COLUMN est_out INTEGER NOT NULL DEFAULT 0;
        PRAGMA user_version=3;

        """
    for step in Int64(0)..<120 {
        let minute = 29_600_000 + step
        sql += "INSERT INTO samples VALUES(\(minute),'en0','Home',\(1_000 + step * 7),\(100 + step),\(step % 2),0,0,0);\n"
        sql += "INSERT INTO samples VALUES(\(minute),'en1','-',\(50_000 + step),\(3_000 + step),0,1,\(50_000 + step),\(3_000 + step));\n"
        sql += "INSERT INTO proc_samples VALUES(\(minute),'Safari',\(400 + step * 3),\(40 + step));\n"
    }
    let path = scratchFolder + "v3idx_\(UUID().uuidString).db"
    check(rawExec(path, sql), "the schema 3 fixture for the index drop builds")
    let everyRow = ["SELECT * FROM samples ORDER BY minute, iface, ssid;", "SELECT * FROM proc_samples ORDER BY minute, proc;",
                    "SELECT * FROM events ORDER BY rowid;"]
    let before = everyRow.map { rawLines(path, $0) }
    expect(before.map(\.count), [240, 120, 0], "the version 3 fixture has rows in both tables")
    expect(rawInt(path, minuteIndexes), 2, "and both indexes on minute alone")

    for time in ["opened", "opened again"] {
        _ = try! Database(path: path)                                  // the first time runs the migration
        expect(rawInt(path, "PRAGMA user_version;"), 4, "a version 3 database \(time) is at version 4")
        expect(rawInt(path, minuteIndexes), 0, "\(time), it has neither index on minute alone")
        expect(rawInt(path, eventsIndex), 1, "\(time), it keeps the index on event times")
        expect(everyRow.map { rawLines(path, $0) }, before, "\(time), every row is intact and no event is written")
    }
    let fresh = makeDatabase()
    expect(rawInt(fresh.path, "PRAGMA user_version;"), 4, "a new database is made at version 4")
    expect([rawInt(fresh.path, minuteIndexes), rawInt(fresh.path, eventsIndex)], [0, 1], "with only the index on event times")

}

// MARK: - Two processes migrating the same file

private final class OpenResults: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Int: String] = [:]
    func set(_ index: Int, _ value: String) { lock.lock(); values[index] = value; lock.unlock() }
    var sorted: [String] { lock.lock(); defer { lock.unlock() }; return values.keys.sorted().map { values[$0]! } }
}

func checkTwoProcessesCanMigrateAtOnce() {
    let path = scratchFolder + "race_\(UUID().uuidString).db"
    // The first release's schema in write-ahead mode, with one row to migrate.
    check(rawExec(path, "PRAGMA journal_mode=WAL;\n" + schemaVersion1 + "INSERT INTO samples VALUES(100,'en0','-',5,5,0);\n"),
          "the schema 1 fixture for the race builds")
    // A third connection holds the write lock, so both openers read version 1 before either can migrate.
    var holder: OpaquePointer?
    check(sqlite3_open(path, &holder) == SQLITE_OK && sqlite3_exec(holder, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK,
          "the lock is held")
    let results = OpenResults()
    let group = DispatchGroup()
    for index in 0..<2 {
        group.enter()
        Thread.detachNewThread {
            do { _ = try Database(path: path); results.set(index, "opened") } catch { results.set(index, "\(error)") }
            group.leave()
        }
    }
    Thread.sleep(forTimeInterval: 0.5)
    sqlite3_exec(holder, "COMMIT;", nil, nil, nil)
    sqlite3_close(holder)
    group.wait()
    expect(results.sorted, ["opened", "opened"], "two processes opening an old database at once both succeed")
    expect(rawInt(path, "PRAGMA user_version;"), 4, "the file ends at version 4")
}
