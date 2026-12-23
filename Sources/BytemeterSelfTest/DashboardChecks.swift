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
    let fortyDaysOnACycle = BuiltPage(fortyUniformDaysDatabase(), now: fixtureMoment, cal: cycleFrom15th)
    checkPageFetchesNothing(["few days": fewDays, "40 days": fortyDays])
    checkOutsideNamesAreEscaped(fewDays)
    checkCSVLinesHaveFiveFields(["few days": fewDays, "40 days": fortyDays])
    checkWriteMakesBothFiles(fewDays)
    checkAverageSharesTheChartsScale()
    checkHeatmapCellsAverageWholeWeeks(fortyDays)
    checkChartsAndNamesCanBeRead(fewDays: fewDays, fortyDays: fortyDays, cycles: fortyDaysOnACycle)
    checkEventsReadInPlainWordsOnThePage(fewDays)
    checkNetworkNamesAreShownAsGiven()
    checkAwayListOnThePage(fewDays)
    checkPortsAreNamedOnThePage(unnamed: fewDays)
    checkPageAsOfAMomentMatchesThatMoment()
    checkCapPanelAndBillingCycles(months: fortyDays, cycles: fortyDaysOnACycle)
}

// MARK: - The fixtures

/// A Thursday at noon in London, well clear of a clock change, so every
/// local hour of the last 40 days has exactly one row in the uniform fixture.
private let fixtureMoment = "2026-10-08T12:00"

/// A billing cycle from the 15th, in London. As of the fixture moment, the
/// 40 uniform days span the cycles from 15 August and 15 September.
private let cycleFrom15th = BytemeterCalendar(timeZone: london.calendar.timeZone, cycleStartDay: 15)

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

/// Every axis figure in a piece of the page, in order.
private func axisFigures(_ html: String) -> [String] {
    html.components(separatedBy: "class=\"axis\">").dropFirst().map { $0.components(separatedBy: "<")[0] }
}

/// The height of each point on the first dashed line in a piece of the
/// page, as its y in the chart's viewBox.
private func averageLine(_ html: String) -> [String] {
    let points = html.components(separatedBy: "<polyline points=\"").dropFirst().first?
        .components(separatedBy: "\"").first?.split(separator: " ") ?? []
    return points.map { String($0.split(separator: ",").last ?? "") }
}

/// The part of a page from a panel's heading to the end of its section, so a
/// check on one chart cannot pass on a figure another chart printed.
private func panel(_ page: String, heading: String) -> String {
    guard let start = page.range(of: "<h2>\(heading)</h2>"),
          let end = page.range(of: "</section>", range: start.upperBound..<page.endIndex) else { return "" }
    return String(page[start.lowerBound..<end.upperBound])
}

// MARK: - While you were away

private func checkAwayListOnThePage(_ fewDays: BuiltPage) {
    /// The list alone: from its heading to the next one in the same panel.
    func away(_ built: BuiltPage) -> String {
        built.html.components(separatedBy: "<h2>While you were away</h2>").dropFirst().first?
            .components(separatedBy: "<h2>").first ?? ""
    }
    check(away(fewDays).contains("Nothing recorded yet."), "apps seen only with someone at the Mac leave the list empty")

    let db = fewDaysDatabase()
    let night = londonMinute("2026-10-07T03:00")
    db.addBuckets([BucketDelta(minute: night, iface: "en0", bytesIn: 900_000_000, bytesOut: 1)], ssid: ssidPlaceholder, idle: true)
    db.addProcBuckets(minute: night, deltas: ["<i>sly</i>": (800_000_000, 2_000_000), "a": (5, 0), "b": (4, 0), "c": (3, 0),
                                              "d": (2, 0), "e": (1, 0)])
    let page = BuiltPage(db, now: fixtureMoment)
    let list = away(page)
    check(list.contains("title=\"&lt;i&gt;sly&lt;/i&gt;\"") && list.contains("800\u{00A0}MB") && list.contains("2.0\u{00A0}MB"),
          "an app that worked through the night is listed with both its figures, its name escaped")
    expect(list.components(separatedBy: "<td class=\"name\"").count - 1, 5, "five apps at most")
    check(!list.contains("bold"), "and none from the minutes someone was there")
    check(panel(page.html, heading: "Idle against active").contains("<h2>While you were away</h2>"), "in the panel of the idle split")

    let off = BuiltPage(fewDaysDatabase(), now: fixtureMoment, perAppSampling: false)
    check(!off.html.contains("While you were away"), "with sampling off and nothing recorded, there is no list")
    check(BuiltPage(db, now: fixtureMoment, perAppSampling: false).html.contains("While you were away"),
          "but what was recorded before it was switched off still shows")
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

// MARK: - Writing puts both files in the folder

private func checkWriteMakesBothFiles(_ built: BuiltPage) {
    let folder = URL(fileURLWithPath: scratchFolder + "dashboard-\(UUID().uuidString)", isDirectory: true)
    let written = try? DashboardGenerator.write(data: built.data, folder: folder)
    expect(written, folder.appendingPathComponent(DashboardGenerator.pageFile), "write makes the folder and returns the page")
    let page = try? String(contentsOf: folder.appendingPathComponent(DashboardGenerator.pageFile), encoding: .utf8)
    let csv = try? String(contentsOf: folder.appendingPathComponent(DashboardGenerator.csvFile), encoding: .utf8)
    check(page == built.html, "the page written is the page built")
    check(csv == built.csv, "and the CSV is written beside it")
    check(built.html.contains("href=\"\(DashboardGenerator.csvFile)\""), "the page's export link names the CSV beside it")
}

// MARK: - The seven-day average is drawn on the chart's own scale

private func checkAverageSharesTheChartsScale() {
    let end = londonMinute(fixtureMoment)
    /// 125 MB down at the start of every hour from `start` up to `end`,
    /// which is 3 GB a whole day.
    func steady(_ db: Database, from start: Int64, to end: Int64) {
        let rows = stride(from: start, to: end, by: 60).map {
            BucketDelta(minute: $0, iface: "en0", bytesIn: 125_000_000, bytesOut: 12_500_000)
        }
        _ = db.transaction { db.addBuckets(rows, ssid: ssidPlaceholder, idle: false) }
    }

    // 3 GB a day for 40 days, and 30 GB on 5 September, 33 days back. That
    // day is before the chart's first, 9 September, but inside the week
    // each of its first three points averages: (30 + 6 x 3) / 7 = 6.86 GB.
    // The axis was set by the bars alone, so it topped out at 5 GB and those
    // three points were pinned to its top line.
    let heavy = makeDatabase()
    steady(heavy, from: end - 40 * 1_440, to: end)
    heavy.addBuckets([BucketDelta(minute: londonMinute("2026-09-05T09:30"),
                                  iface: "en0", bytesIn: 27_000_000_000, bytesOut: 0)],
                     ssid: ssidPlaceholder, idle: false)
    let heavyChart = panel(BuiltPage(heavy, now: fixtureMoment).html, heading: "Last 30 days")
    expect(axisFigures(heavyChart).prefix(4), ["5 GB", "5 GB", "10 GB", "10 GB"],
           "a 30 GB day just before the 30-day chart lifts its top line to 10 GB, above the 6.86 GB average it brings")
    // The baseline is at 98 and each half is 84 high: 6.86 GB of 10 GB
    // sits at 40.40, and 3 GB at 72.80.
    expect(averageLine(heavyChart), Array(repeating: "40.40", count: 3) + Array(repeating: "72.80", count: 26),
           "each point sits at its own figure on that scale, and none is pinned to the top line")

    // 3 GB a day from 24 August to 7 September, 45 to 31 days back, then
    // nothing for the 30 days shown. Every bar is empty, but the first five
    // points average days that had traffic, so the line is drawn, and a
    // line needs a scale to be read against.
    let gone = makeDatabase()
    steady(gone, from: londonMinute("2026-08-24T00:00"),
           to: londonMinute("2026-09-08T00:00"))
    let goneChart = panel(BuiltPage(gone, now: fixtureMoment).html, heading: "Last 30 days")
    check(goneChart.contains("Seven-day average"), "after a month off, the key still names the average its line draws")
    expect(axisFigures(goneChart).prefix(5), ["1.25 GB", "1.25 GB", "2.5 GB", "2.5 GB", "0"],
           "so the chart draws its scale and its 0, though every bar on it is empty")
    // 15, 12, 9, 6 and 3 GB over a week, on a 2.5 GB scale.
    expect(averageLine(goneChart), ["26.00", "40.40", "54.80", "69.20", "83.60"],
           "and its five points fall as the busy days leave the week, each at its own figure")
}

// MARK: - The heatmap is an average over whole weeks

private func checkHeatmapCellsAverageWholeWeeks(_ built: BuiltPage) {
    let tooltips = built.html.components(separatedBy: "<g class=\"cell\"><title>").dropFirst()
        .map { $0.components(separatedBy: "</title>")[0] }
    expect(tooltips.count, 168, "the heatmap has a cell for every hour of the week")
    let figures = Set(tooltips.map { tip in tip.range(of: "on average down").map { String(tip[$0.lowerBound...]) } ?? tip })
    expect(figures, ["on average down 60.0 MB, up 6.0 MB, over 4 weeks."],
           "on 40 uniform days every heatmap cell carries the same average, over four whole weeks")
}

// MARK: - Interfaces are shown by the names macOS gives its ports

private func checkPortsAreNamedOnThePage(unnamed: BuiltPage) {
    expect(InterfaceNames.label("en0", names: ["en0": "Wi-Fi"]), "Wi-Fi (en0)", "a named port reads as its name, then the kernel's")
    expect(InterfaceNames.label("en7", names: ["en0": "Wi-Fi"]), "en7", "an interface with no name is shown by the kernel's alone")
    expect(InterfaceNames.label("en0", names: ["en0": "  "]), "en0", "an empty name is no name")
    expect(InterfaceNames.label("en0", names: ["en0": "en0"]), "en0", "a name that only repeats the kernel's is not said twice")

    let db = fewDaysDatabase()
    db.addBuckets([BucketDelta(minute: londonMinute("2026-10-08T10:00"), iface: "en5", bytesIn: 9_000_000, bytesOut: 900_000)],
                  ssid: ssidPlaceholder, idle: false)
    let named = BuiltPage(db, now: fixtureMoment, interfaceNames: ["en0": "Wi-Fi", "en5": "<i>Phone</i> USB", "en9": "Unused"])
    let list = panel(named.html, heading: "Per interface, last 30 days")
    check(list.contains("<dt>Wi-Fi (en0)</dt>"), "the per-interface list names the Wi-Fi port")
    check(list.contains("<dt>&lt;i&gt;Phone&lt;/i&gt; USB (en5)</dt>") && !named.html.contains("<i>Phone"),
          "a port's name is escaped like any other outside text")
    check(!named.html.contains("Unused"), "a named port that carried nothing is not listed")
    expect(named.csvRows.filter { $0.first == "interface_30d" }.map { $0[1] }.sorted(), ["en0", "en5"],
           "the CSV keeps the kernel's names, so its shape does not depend on the Mac")
    check(panel(unnamed.html, heading: "Per interface, last 30 days").contains("<dt>en0</dt>"),
          "with no names given, the list shows the kernel's")
}

// MARK: - A screen reader can tell what each chart shows, and a cut-short name can be read whole

private func checkChartsAndNamesCanBeRead(fewDays: BuiltPage, fortyDays: BuiltPage, cycles: BuiltPage) {
    /// The aria-label of each chart, in page order, or "" for one without.
    func chartLabels(_ html: String) -> [String] {
        html.components(separatedBy: "role=\"img\"").dropFirst().map { rest in
            let tag = rest.components(separatedBy: ">").first ?? ""
            guard tag.hasPrefix(" aria-label=\"") else { return "" }
            return tag.dropFirst(" aria-label=\"".count).components(separatedBy: "\"").first ?? ""
        }
    }
    func count(_ text: String, in html: String) -> Int { html.components(separatedBy: text).count - 1 }

    // Hourly, daily, the heatmap and the idle split, and Month by month once
    // a second month has begun.
    for (name, built, charts) in [("few days", fewDays, 4), ("40 days", fortyDays, 5), ("billing cycle", cycles, 5)] {
        let labels = chartLabels(built.html)
        expect(labels.count, charts, "the \(name) page draws \(charts) charts, each a role=\"img\"")
        check(!labels.contains(""), "every chart on the \(name) page has an aria-label")
        expect(count("aria-label=", in: built.html), count("<svg ", in: built.html),
               "the \(name) page has one aria-label for each chart drawn, and none elsewhere")
        let names = count("<td class=\"name\"", in: built.html)
        check(names > 0 || name != "few days", "the few days page lists processes")
        expect(count("<td class=\"name\" title=\"", in: built.html), names,
               "every process name on the \(name) page carries its whole name as a title")
    }
    check(fewDays.html.contains("<td class=\"name\" title=\"&lt;b&gt;bold&lt;/b&gt;\">"), "and the title is escaped")

    // 66 MB an hour, all active, from 00:00 on 9 September to noon on 8 October: 46.728 GB.
    let heatmap = "Average download and upload by day of the week and hour of the day, over the last four whole weeks."
    expect(chartLabels(fortyDays.html), [
        "Download and upload for each hour of today.",
        "Download and upload for each of the last 30 days, with a seven-day average.",
        heatmap,
        "Active 46.7 GB and idle 0 B, over the last 30 days.",
        "Download and upload for each month.",
    ], "on 40 days each chart says what it shows, and the idle split gives both figures")
    expect(chartLabels(cycles.html).last, "Download and upload for each billing cycle.",
           "on a billing cycle Month by month says each bar is a cycle")
    expect(chartLabels(fewDays.html).dropFirst().first, "Download and upload for each of the last 30 days.",
           "with no seven-day average drawn, the 30-day chart does not name one")
    expect(chartLabels(fewDays.html).last, "Active 3.18 GB and idle 528 MB, over the last 30 days.",
           "the idle split names both its figures, the sleep's spread traffic as idle")
}

// MARK: - Muted text is readable on the page

/// The WCAG 2 contrast ratio of two #rrggbb colours.
private func contrast(_ first: String, _ second: String) -> Double {
    func luminance(_ hex: String) -> Double {
        let value = Int(hex.dropFirst(), radix: 16) ?? 0
        let channels = [value >> 16, value >> 8 & 0xff, value & 0xff].map { channel -> Double in
            let c = Double(channel) / 255
            return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channels[0] + 0.7152 * channels[1] + 0.0722 * channels[2]
    }
    let (a, b) = (luminance(first), luminance(second))
    return (max(a, b) + 0.05) / (min(a, b) + 0.05)
}

// MARK: - Recent events in plain words

private func checkEventsReadInPlainWordsOnThePage(_ built: BuiltPage) {
    // The fixture's one event: the night's sleep, from 23:00 to 07:00.
    check(!built.html.contains("gap_"), "no raw gap_ kind appears on the page")
    check(built.html.contains("<span class=\"kind\">Asleep</span><span class=\"detail\">en0: 8 h asleep. "
                              + "480\u{00A0}MB down and 48.0\u{00A0}MB up, spread evenly across the gap.</span>"),
          "the night's sleep is labelled Asleep, beside a plain sentence")
}

// MARK: - A network is shown under the name macOS gave

private func checkNetworkNamesAreShownAsGiven() {
    // Found on 22 December 2026: a network really called Loading... was taken
    // for a stand-in and counted as Unknown network.
    let db = makeDatabase()
    let minute = londonMinute("2026-10-07T09:00")
    for (offset, ssid, bytesIn) in [(0, "Harbour Cafe", 900_000_000), (1, "Loading...", 300_000_000),
                                    (2, NetworkNames.unknown, 200_000_000)] as [(Int64, String, UInt64)] {
        db.addBuckets([BucketDelta(minute: minute + offset, iface: "en0", bytesIn: bytesIn, bytesOut: 0)],
                      ssid: ssid, idle: false)
    }
    let built = BuiltPage(db, now: fixtureMoment, ssidCapture: true)
    let section = panel(built.html, heading: "Per network, last 30 days")
    check(section.contains("<dt>Loading...</dt>"), "a network called Loading... is listed under its name")
    expect(section.components(separatedBy: NetworkNames.unknown).count - 1, 2,
           "Unknown network is listed once, and named once in the note above the list")
    let rows = built.csvRows.filter { $0.first == "network_30d" }.map { Array($0.prefix(3)) }
    expect(rows, [["network_30d", "Harbour Cafe", "900000000"], ["network_30d", "Loading...", "300000000"],
                  ["network_30d", NetworkNames.unknown, "200000000"]], "and in the export, apart from Unknown network")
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

// MARK: - The cap panel, and what a billing cycle changes on the page

private func checkCapPanelAndBillingCycles(months: BuiltPage, cycles: BuiltPage) {
    // 66 MB an hour, down and up together: 37.224 GB from 15 September, 11.88 GB from 1 October.
    check(!months.html.contains("Monthly cap"), "with no cap set, the page has no cap panel")
    for (cal, cap, note) in [(cycleFrom15th, 40_000_000_000, "37.2\u{00A0}GB of 40.0\u{00A0}GB used, 93%. 2.78\u{00A0}GB left, 7 days to go."),
                             (london, 10_000_000_000, "11.9\u{00A0}GB of 10.0\u{00A0}GB used, 118%. 1.88\u{00A0}GB over the cap.")] {
        let built = BuiltPage(fortyUniformDaysDatabase(), now: fixtureMoment, cal: cal, capBytes: UInt64(cap))
        check(panel(built.html, heading: "Monthly cap").contains(note), "the cap panel reads \(note)")
    }
    for (built, names, table) in [(months, ["Aug 2026", "Sep 2026", "Oct 2026"], "This month"), (cycles, ["15 Aug 2026", "15 Sep 2026"], "This cycle")] {
        expect(built.csvRows.filter { $0.first == "month" }.map { $0[1] }, names, "the export names each month, or the day each cycle starts")
        check(built.html.contains("<caption>\(table)</caption>"), "and the second Top talkers table is \(table)")
    }

    // Fourteen cycles are too many dates to print, so every second one is, the current one always.
    let db = makeDatabase()
    addTraffic(db, at: "2025-08-20T10:00", 1_000_000, 100_000)
    let labels = panel(BuiltPage(db, now: fixtureMoment, cal: cycleFrom15th).html, heading: "Month by month")
        .components(separatedBy: "text-anchor=\"middle\" class=\"axis\">").dropFirst().map { $0.components(separatedBy: "<")[0] }
    expect([labels.count.description, labels.last ?? ""], ["7", "15 Sep 2026"], "a long history keeps its labels apart, and the current one")

    // A new install: no made-up scale, and no projection.
    let empty = BuiltPage(makeDatabase(), now: fixtureMoment).html
    expect(axisFigures(empty).filter { $0.hasSuffix("B") }, [], "an empty page has no axis figure in bytes, where it had 0 B and 1 B")
    check(empty.contains("Too early") && !empty.contains("On track for"), "and says it is too early to project")
}
