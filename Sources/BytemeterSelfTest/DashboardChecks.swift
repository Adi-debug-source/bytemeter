import Foundation
import BytemeterCore
import BytemeterDashboard

// Checks on the dashboard page and its CSV export, read as text, the way a
// browser and a spreadsheet get them. The charts and the stylesheet are
// internal to BytemeterDashboard, so nothing here reaches into how the page is
// built: each check makes a page from a small synthetic database and reads
// what came out. This is where the README's promise that the page fetches
// nothing is held, and where the dashboard's own fixes are proved.

func runDashboardChecks() {
    let fewDays = BuiltPage(fewDaysDatabase(), now: fixtureMoment)
    let fortyDays = BuiltPage(fortyUniformDaysDatabase(), now: fixtureMoment)
    checkPageFetchesNothing(["few days": fewDays, "40 days": fortyDays])
    checkOutsideNamesAreEscaped(fewDays)
    checkCSVLinesHaveFiveFields(["few days": fewDays, "40 days": fortyDays])
    checkPageAsOfAMomentMatchesThatMoment()
}

// MARK: - The fixtures

/// A Thursday at noon in London, well clear of a clock change, so every
/// local hour of the last 40 days has exactly one row in the uniform fixture.
private let fixtureMoment = "2026-10-08T12:00"

/// A page and its CSV, made from one database as of one moment. Calendar
/// months, no cap and no network names unless a check says otherwise.
private struct BuiltPage {
    let data: DashboardData
    let html: String
    let csv: String

    init(_ db: Database, now: String, cal: BytemeterCalendar = london, capBytes: UInt64 = 0, ssidCapture: Bool = false,
         perAppSampling: Bool = true, interfaceNames: [String: String] = [:]) {
        let options = DashboardData.Options(ssidCapture: ssidCapture, perAppSampling: perAppSampling,
                                            capEnabled: capBytes > 0, capBytes: capBytes,
                                            interfaceNames: interfaceNames)
        data = DashboardData(aggregator: Aggregator(db: db, cal: cal), options: options, now: cal.parseLocal(now)!)
        html = DashboardGenerator.html(data)
        csv = DashboardGenerator.csvExport(data)
    }

    /// The CSV's lines, each read back as a spreadsheet would read it.
    var csvRows: [[String]] {
        csv.split(separator: "\n", omittingEmptySubsequences: false).dropLast().map { readCSVLine(String($0)) }
    }
}

/// Four days of traffic before the fixture moment, which is under seven whole
/// counted days. The heaviest is 2.2 GB down, so the 30-day chart's axis tops
/// out at 2.5 GB. A night's sleep is spread across the gap, which writes a
/// gap event, and two processes have names a page or a spreadsheet could take
/// for markup or a formula.
private func fewDaysDatabase() -> Database {
    let db = makeDatabase()
    addTraffic(db, at: "2026-10-05T09:00", 300_000_000, 30_000_000)
    addTraffic(db, at: "2026-10-06T10:00", 2_200_000_000, 100_000_000)
    addTraffic(db, at: "2026-10-07T09:00", 400_000_000, 40_000_000)
    addTraffic(db, at: "2026-10-08T10:00", 100_000_000, 10_000_000)

    // Asleep from 23:00 to 07:00, then the first reading after waking.
    let slept = Int64(london.parseLocal("2026-10-07T23:00")!.timeIntervalSince1970)
    let woke = Int64(london.parseLocal("2026-10-08T07:00")!.timeIntervalSince1970)
    db.saveBaselines(["en0": RawCounter(bytesIn: 1_000_000, bytesOut: 100_000, at: slept, bootSession: "A", source: .mib64)])
    let wake = Ledger.ingest(readings: [reading("en0", 1_000_000 + 480_000_000, 100_000 + 48_000_000)],
                             previous: db.baselines(), now: woke, reason: .sleep, bootTime: nil, bootSession: "A")
    _ = db.transaction { try db.writeReading(wake, ssid: ssidPlaceholder, idle: false, reason: .sleep, counterSource: .mib64) }

    db.addProcBuckets(minute: londonMinute("2026-10-08T10:00"),
                      deltas: ["=HYPERLINK(\"x\")": (50_000_000, 5_000_000), "<b>bold</b>": (20_000_000, 2_000_000)])
    return db
}

/// 60 MB down and 6 MB up at the start of every hour for the 40 days before
/// the fixture moment.
private func fortyUniformDaysDatabase() -> Database {
    let db = makeDatabase()
    let end = londonMinute(fixtureMoment)
    let rows = stride(from: end - 40 * 24 * 60, to: end, by: 60).map {
        BucketDelta(minute: $0, iface: "en0", bytesIn: 60_000_000, bytesOut: 6_000_000)
    }
    _ = db.transaction { db.addBuckets(rows, ssid: ssidPlaceholder, idle: false) }
    return db
}

// MARK: - The page fetches nothing

private func checkPageFetchesNothing(_ pages: [String: BuiltPage]) {
    for (name, built) in pages.sorted(by: { $0.key < $1.key }) {
        let text = built.html.lowercased()
        for banned in ["<script", "http:", "https:", "<link", "@import"] {
            check(!text.contains(banned), "the \(name) page holds no \(banned), in any case")
        }
        check(built.html.contains("<meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'none'; style-src 'unsafe-inline'; font-src data:; img-src data:\">"),
              "the \(name) page carries the policy that refuses scripts and anything fetched")
        let urls = text.components(separatedBy: "url(").dropFirst()
        check(!urls.isEmpty && urls.allSatisfy { $0.hasPrefix("data:") || $0.hasPrefix("#") },
              "every url( on the \(name) page is a data: URL or a fragment on the page")
    }
    // The fonts give data: URLs; the sleep's hatched hours give fragments.
    check(pages["few days"].map { $0.html.contains("url(data:") && $0.html.contains("url(#") } ?? false,
          "the few days page has both kinds of url(, so the rule above is tried on each")
}

// MARK: - Names from outside are text, on the page and in the CSV

private func checkOutsideNamesAreEscaped(_ built: BuiltPage) {
    check(built.html.contains("&lt;b&gt;bold&lt;/b&gt;"), "a process name is escaped on the page")
    check(!built.html.contains("<b>bold</b>"), "so it never reaches the page as markup")
    check(built.html.contains("=HYPERLINK(&quot;x&quot;)"), "and its quotes are escaped too")
    let names = built.csvRows.filter { $0.first == "process_today" }.map { $0.count > 1 ? $0[1] : "" }
    expect(names, ["'=HYPERLINK(\"x\")", "<b>bold</b>"],
           "in the CSV a formula name reads back with a leading apostrophe, and markup reads back as it is")
    check(built.html.contains("<ul class=\"events\">"), "the sleep's event is listed under Recent events")
}

// MARK: - The CSV has one shape of line

private func checkCSVLinesHaveFiveFields(_ pages: [String: BuiltPage]) {
    for (name, built) in pages.sorted(by: { $0.key < $1.key }) {
        let rows = built.csvRows
        check(built.csv.hasSuffix("\n") && rows.count > 1, "the \(name) CSV has rows and ends with a line break")
        expect(rows.first, ["scope", "label", "bytes_in", "bytes_out", "total_gb"], "the \(name) CSV's header")
        expect(Set(rows.map(\.count)), [5], "every line of the \(name) CSV has exactly five fields")
    }
}

// MARK: - As of a moment, nothing later counts

private func checkPageAsOfAMomentMatchesThatMoment() {
    // One database runs three days past the moment asked about; the other
    // holds only what existed at it. The page, the export and the menu must be the same.
    let moment = "2026-10-02T21:30", asOf = london.parseLocal(moment)!
    let last = BytemeterCalendar.minute(from: asOf)
    let later = makeDatabase(), then = makeDatabase()
    for db in [later, then] {
        db.transaction {
            for step in Int64(-1_600)...(db === later ? 120 : 0) {
                let minute = last + step * 37
                db.addBuckets([BucketDelta(minute: minute, iface: minute % 3 == 0 ? "en1" : "en0", bytesIn: UInt64(1_000 + (minute % 977) * 1_301),
                                           bytesOut: UInt64(100 + (minute % 89) * 97), estimated: minute % 11 == 0)],
                              ssid: ssidPlaceholder, idle: minute % 5 == 0)
                db.addProcBuckets(minute: minute, deltas: [minute % 2 == 0 ? "Safari" : "Music": (UInt64(minute % 1_000) * 50, 10)])
            }
        }
    }
    let past = BuiltPage(later, now: moment), live = BuiltPage(then, now: moment)
    check(past.html == live.html, "the page as of a moment is the page at that moment")
    expect(past.csvRows, live.csvRows, "and so is the export")
    func menu(_ db: Database) -> [MenuLine] {
        MenuModel.information(MenuSnapshot(aggregator: Aggregator(db: db, cal: london), now: asOf), options: menuOptions())
    }
    expect(menu(later), menu(then), "and so is the menu")
    check(BuiltPage(later, now: "2026-10-05T21:30").html != BuiltPage(then, now: "2026-10-05T21:30").html, "though the later rows are there")
    for bad in ["2026-10-02 21:30", "2026-13-02T21:30", "2026-10-02", "21:30", ""] {
        check(london.parseLocal(bad) == nil, "\"\(bad)\" is refused as a moment rather than guessed")
    }
}
