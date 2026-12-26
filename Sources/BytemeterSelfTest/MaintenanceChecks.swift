import Foundation
import BytemeterCore

// Checks for the daily tidy up, which collapses minute rows older than 90
// days into hourly ones: no byte lost, local hours kept in every time zone,
// and the estimated share carried through exactly.

// MARK: - Pruning keeps the estimated bytes exactly

func checkPruningKeepsEstimatedBytesExactly() {
    // One old hour: on en0 two spread minutes among 58 measured ones,
    // and on en1, on another network, measured minutes only.
    let db = makeDatabase()
    let now = london.parseLocal("2026-10-02T12:00")!
    let hour = londonMinute("2026-05-02T10:00")
    for offset in Int64(0)..<60 {
        let spread = offset == 17 || offset == 40
        db.addBuckets([BucketDelta(minute: hour + offset, iface: "en0", bytesIn: spread ? 7_777 : 1_000,
                                   bytesOut: spread ? 333 : 100, estimated: spread)], ssid: ssidPlaceholder, idle: false)
        db.addBuckets([BucketDelta(minute: hour + offset, iface: "en1", bytesIn: 2_000, bytesOut: 200)], ssid: "Cafe", idle: false)
    }
    let aggregator = Aggregator(db: db, cal: london)
    let range = MinuteRange(start: hour, end: hour + 60)
    let before = aggregator.totals(range)
    expect(before, Totals(bytesIn: 58_000 + 15_554 + 120_000, bytesOut: 5_800 + 666 + 12_000, estimatedIn: 15_554, estimatedOut: 666),
           "the hour before pruning holds both spread minutes' bytes as estimated")
    expect(try! Maintenance.prune(db: db, now: now, timeZone: london.calendar.timeZone), 118,
           "pruning collapses every minute row but the two already on the hour")
    expect(aggregator.totals(range), before, "a pruned hour keeps exactly its spread minutes' estimated bytes, and its total")
    expect(estimatedBytes(db, minute: hour), [15_554, 666], "on the collapsed row of the interface it was spread on")
    expect(estimatedBytes(db, minute: hour, iface: "en1"), [0, 0], "and none on the other interface's")
    expect([estimatedFlag(db, minute: hour), estimatedFlag(db, minute: hour, iface: "en1")], [1, 0],
           "the collapsed row keeps its mark, and an hour of measured minutes stays measured")

    let everyRow = "SELECT minute, bytes_in, bytes_out, idle, estimated, est_in, est_out FROM samples ORDER BY minute, iface, ssid;"
    let rowsAfter = rawRows(db.path, everyRow)
    expect(rowsAfter.count, 2, "one row is left for the hour on each interface and network")
    expect(try! Maintenance.prune(db: db, now: now, timeZone: london.calendar.timeZone), 0, "a second prune collapses nothing")
    expect(rawRows(db.path, everyRow), rowsAfter, "pruning twice changes nothing")
    expect(aggregator.totals(range), before, "and the hour reads as it did")
}

// MARK: - Pruning leaves the last 90 days alone

/// Collapsed minutes cannot be had back, so none goes before its time.
func checkPruningLeavesNinetyDays() {
    let db = makeDatabase()
    for (day, minutes) in [("2026-07-05", [17, 18]), ("2026-07-03", [17, 18])] {     // 89 and 91 days before
        for m in minutes { addTraffic(db, at: "\(day)T10:\(m)", 1_000, 100) }
    }
    _ = try! Maintenance.prune(db: db, now: london.parseLocal("2026-10-02T12:00")!, timeZone: london.calendar.timeZone)
    expect(rawRows(db.path, "SELECT minute, bytes_in FROM samples ORDER BY minute;"),
           [[londonMinute("2026-07-03T10:00"), 2_000], [londonMinute("2026-07-05T10:17"), 1_000], [londonMinute("2026-07-05T10:18"), 1_000]],
           "a day 91 days old is collapsed to its hour, and one 89 days old keeps its minutes")
}

// MARK: - Pruning keeps local hours in every zone

func checkPruningKeepsLocalHoursInEveryZone() {
    // Twelve hours of minutes centred on local midnight; each clock change here falls between 01:00 and 03:00.
    let cases = [("Asia/Kolkata", "2026-06-01T00:00"), ("Asia/Kathmandu", "2026-06-01T00:00"),
                 ("America/St_Johns", "2026-03-08T00:00"), ("Australia/Adelaide", "2026-04-05T00:00"),
                 ("Australia/Lord_Howe", "2026-04-05T00:00"), ("Australia/Lord_Howe", "2026-10-04T00:00"),
                 ("Europe/London", "2026-03-29T00:00")]
    for (zone, around) in cases {
        let tz = TimeZone(identifier: zone)!
        let cal = BytemeterCalendar(timeZone: tz)
        let db = makeDatabase()
        let firstMinute = BytemeterCalendar.minute(from: cal.parseLocal(around)!) - 6 * 60 - 7
        var rows: [BucketDelta] = []
        for step in 0..<(12 * 60) {
            let offset = Int64(step)
            rows.append(BucketDelta(minute: firstMinute + offset, iface: "en0", bytesIn: 1_000 + UInt64(step), bytesOut: 1,
                                    estimated: step % 97 == 0))
        }
        db.addBuckets(rows, ssid: ssidPlaceholder, idle: false)
        db.addProcBuckets(minute: firstMinute + 400, deltas: ["Safari": (5_000, 50)])
        let before = localHourTotals(db, cal)
        let dayBefore = Aggregator(db: db, cal: cal).daily(lastDays: 3, now: cal.parseLocal(around)!.addingTimeInterval(86_400))
        let now = cal.parseLocal(around)!.addingTimeInterval(200 * 86_400)
        let collapsed = try! Maintenance.prune(db: db, now: now, timeZone: tz)
        check(collapsed > 600, "\(zone) around \(around): the old minutes are collapsed, got \(collapsed)")
        expect(localHourTotals(db, cal), before, "\(zone) around \(around): no byte moves into another local hour")
        let dayAfter = Aggregator(db: db, cal: cal).daily(lastDays: 3, now: cal.parseLocal(around)!.addingTimeInterval(86_400))
        // Estimated share included: a collapsed hour keeps exactly its minutes' estimated bytes.
        expect(dayAfter.map(\.totals), dayBefore.map(\.totals), "\(zone) around \(around): every day's figure is unchanged")
        var misplaced = 0
        try! db.query("SELECT minute FROM samples UNION SELECT minute FROM proc_samples;") { row in
            let date = BytemeterCalendar.date(fromMinute: row.int(0))
            let onTheHour = cal.calendar.component(.minute, from: date) == 0
            let onAChange = tz.secondsFromGMT(for: date) != tz.secondsFromGMT(for: date.addingTimeInterval(-60))
            if !onTheHour && !onAChange { misplaced += 1 }
        }
        expect(misplaced, 0, "\(zone) around \(around): every collapsed row is on a local hour, or on the clock change itself")
        expect(try! Maintenance.prune(db: db, now: now, timeZone: tz), 0, "\(zone) around \(around): a second prune finds nothing to do")
    }

    // A prune that fails records neither its event nor the tidy up as done, and the next check does the work.
    let db = makeDatabase()
    let now = london.parseLocal("2026-10-02T12:00")!
    let oldHour = londonMinute("2026-03-02T10:00")
    db.addBuckets((1...60).map { BucketDelta(minute: oldHour + Int64($0), iface: "en0", bytesIn: 1_000, bytesOut: 10) },
                  ssid: ssidPlaceholder, idle: false)
    try! db.exec("CREATE TRIGGER fail_prune BEFORE INSERT ON samples BEGIN SELECT RAISE(ABORT, 'simulated failure'); END;")
    var threw = false
    do { _ = try Maintenance.runIfDue(db: db, now: now, timeZone: london.calendar.timeZone) } catch { threw = true }
    check(threw, "a prune that fails says so")
    func countRows(_ sql: String) -> Int64 { var n: Int64 = -1; try? db.query(sql) { n = $0.int(0) }; return n }
    expect(countRows("SELECT COUNT(*) FROM events WHERE kind='prune';"), 0, "and writes no prune event")
    expect(db.state(StateKey.lastMaintenance), nil, "and does not record the tidy up as done")
    expect(countRows("SELECT COUNT(*) FROM samples;"), 60, "and leaves every minute row where it was")
    try! db.exec("DROP TRIGGER fail_prune;")
    expect(try! Maintenance.runIfDue(db: db, now: now, timeZone: london.calendar.timeZone), 59, "the next check collapses them")
    expect(countRows("SELECT COUNT(*) FROM events WHERE kind='prune';"), 1, "writes its event")
    expect(db.state(StateKey.lastMaintenance), String(Int64(now.timeIntervalSince1970)), "and records the tidy up")
    expect(try! Maintenance.runIfDue(db: db, now: now.addingTimeInterval(3_600), timeZone: london.calendar.timeZone), nil,
           "after which it is not due again for a day")
}
