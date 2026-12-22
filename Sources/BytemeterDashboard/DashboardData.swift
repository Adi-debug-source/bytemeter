import Foundation
import BytemeterCore

/// Everything the dashboard shows, gathered in one pass on the database queue
/// so the page generator itself is pure string work.
public struct DashboardData {

    /// The preferences the page reads, as plain values, so the page needs
    /// nothing from the app but the engine and these.
    public struct Options {
        var ssidCapture: Bool
        var perAppSampling: Bool
        var capEnabled: Bool
        var capBytes: UInt64
        /// What macOS calls each port, by kernel name, or empty to show the
        /// kernel names alone; see `InterfaceNames`.
        var interfaceNames: [String: String]

        public init(ssidCapture: Bool, perAppSampling: Bool, capEnabled: Bool, capBytes: UInt64,
                    interfaceNames: [String: String] = [:]) {
            self.ssidCapture = ssidCapture
            self.perAppSampling = perAppSampling
            self.capEnabled = capEnabled
            self.capBytes = capBytes
            self.interfaceNames = interfaceNames
        }
    }

    let generatedAt: Date
    let cal: BytemeterCalendar

    let today: Totals
    let yesterday: Totals
    /// Yesterday up to the same time of day, for the comparison under today's figure.
    let yesterdaySoFar: Totals
    let thisWeek: Totals
    let last7: Totals
    let thisMonth: Totals
    let last30: Totals
    let allTime: AllTimeSummary

    let hourly: [Totals]
    let daily: [LabelledTotals]
    let rollingAverage: [Double?]
    let heat: [HeatCell]
    let monthly: [LabelledTotals]

    let topTalkersToday: [TopTalker]
    let topTalkersMonth: [TopTalker]
    /// Over the last 30 days, as the idle split is, in idle minutes alone.
    let topTalkersAway: [TopTalker]
    let idleTotals: Totals
    let activeTotals: Totals
    /// By kernel name, as the export has them.
    let byInterface: [(String, Totals)]
    /// The same, under the names the page shows; see `InterfaceNames`.
    var byInterfaceNamed: [(String, Totals)] {
        byInterface.map { (InterfaceNames.label($0.0, names: interfaceNames), $0.1) }
    }
    let interfaceNames: [String: String]
    /// Each network under the name the page shows, as `NetworkNames.displayed` gives it.
    let bySSID: [(String, Totals)]

    /// Download and upload together, worded as the menu words it.
    let projection: ProjectionWording
    /// Both by download, as the menu has them.
    let peakHour: (hour: Int, totals: Totals)?
    let peakDay: LabelledTotals?

    let ssidCapture: Bool
    /// Where recording network names stands, for the "Per network" note.
    let networkNames: NetworkNames.Status
    let perAppSampling: Bool
    let capEnabled: Bool
    let capBytes: UInt64
    let counterSource: String
    let events: [LedgerEvent]

    /// `networkNames` comes from the running app, which knows what macOS has
    /// said. Without it, as from the command line, Location Services is not
    /// consulted and the note only says whether the box is on.
    public init(aggregator: Aggregator, options: Options, now: Date, networkNames: NetworkNames.Status? = nil) {
        generatedAt = now
        cal = aggregator.cal

        // One fetch of the minute rows for the days the daily bars read, 30
        // and the six before them for the average, which hold the heatmap's
        // four whole weeks, this cycle's days and today's hours as well.
        // Today's hours are worked out once, for the chart and the peak hour.
        let minutes = aggregator.fetchMinutes(cal.rollingDays(30 + 6, now: now))
        let hoursToday = aggregator.hourly(day: now, now: now, from: minutes)

        // The same figures the menu and the menu bar show, from one place.
        let headlines = Headlines(aggregator: aggregator, now: now, hourlyToday: hoursToday, from: minutes)
        today = headlines.today
        yesterday = headlines.yesterday
        yesterdaySoFar = aggregator.totals(cal.yesterdayUntil(now))
        thisWeek = headlines.thisWeek
        last7 = headlines.last7
        thisMonth = headlines.thisMonth
        last30 = headlines.last30
        allTime = headlines.allTime

        hourly = hoursToday
        // A seven-day rolling mean over the download figures, drawn over the
        // bars so a single heavy day does not read as a trend.
        (daily, rollingAverage) = aggregator.dailyWithAverage(lastDays: 30, now: now, from: minutes)

        heat = aggregator.heatmap(weeks: 4, now: now, from: minutes)
        monthly = aggregator.monthly(now: now)

        topTalkersToday = aggregator.topTalkers(cal.today(now), limit: 10)
        topTalkersMonth = aggregator.topTalkers(cal.thisCycle(now), limit: 10)

        topTalkersAway = aggregator.topTalkers(cal.rollingDays(30, now: now), limit: 5, whileAway: true)

        let split = aggregator.idleSplit(cal.rollingDays(30, now: now))
        idleTotals = split.idle
        activeTotals = split.active

        byInterface = aggregator.byInterface(cal.rollingDays(30, now: now))
        bySSID = NetworkNames.displayed(aggregator.bySSID(cal.rollingDays(30, now: now)))

        projection = headlines.projection
        peakHour = headlines.peakHour
        peakDay = headlines.peakDay

        ssidCapture = options.ssidCapture
        interfaceNames = options.interfaceNames
        self.networkNames = networkNames
            ?? NetworkNames.status(boxTicked: options.ssidCapture, permission: nil, asking: false)
        perAppSampling = options.perAppSampling
        capEnabled = options.capEnabled
        capBytes = options.capBytes
        counterSource = aggregator.db.state(StateKey.counterSource) ?? "unknown"
        events = aggregator.db.recentEvents(upTo: Int64(now.timeIntervalSince1970), limit: 10)
    }
}
