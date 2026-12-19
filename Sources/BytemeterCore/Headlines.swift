import Foundation

/// The headline figures, worked out in one place and always read whole: what
/// the dashboard shows, and what the self-test holds the menu and the menu bar
/// figure to, since those two use running totals (`figure`).
///
/// Like every figure, they are read from `samples` when asked, as of `now`.
public struct Headlines {
    public let today: Totals
    public let yesterday: Totals
    public let thisWeek: Totals
    public let last7: Totals
    /// This month, or this billing cycle when one starts on another day.
    public let thisMonth: Totals
    public let last30: Totals
    public let allTime: AllTimeSummary
    /// Where this month or cycle is heading, download and upload together,
    /// or nil when it is too early to say.
    public let projected: Totals?
    /// The projection worded once, for the menu and the dashboard alike.
    public let projection: ProjectionWording
    /// The hour today and the day this month or cycle with the most
    /// downloaded, or nil before there is any. Download only, like every
    /// headline figure, so the peak day can never read larger than the month
    /// printed above it.
    public let peakHour: (hour: Int, totals: Totals)?
    public let peakDay: LabelledTotals?

    /// `now` is the moment the figures describe: the clock for the real app,
    /// or a fixed moment for a page drawn as of a time, a demo or a test.
    ///
    /// The dashboard, which shows today's hours and reads the last five
    /// weeks of minute rows anyway, passes both in: `hourlyToday` is
    /// `hourly(day: now, now: now)`, and the peak day reads its rows from
    /// `fetched`. Without them, each is worked out here.
    public init(aggregator: Aggregator, now: Date, hourlyToday: [Totals]? = nil, from fetched: FetchedMinutes? = nil) {
        let cal = aggregator.cal
        today = aggregator.totals(cal.today(now))
        yesterday = aggregator.totals(cal.yesterday(now))
        thisWeek = aggregator.totals(cal.thisWeek(now))
        last7 = aggregator.totals(cal.rollingDays(7, now: now))
        thisMonth = aggregator.totals(cal.thisCycle(now))
        last30 = aggregator.totals(cal.rollingDays(30, now: now))
        allTime = aggregator.allTime(now: now)
        projected = aggregator.projection(now: now, soFar: thisMonth)
        projection = ProjectionWording(projected: projected, now: now, cal: cal)
        if let hourlyToday {
            peakHour = Aggregator.peakDownloadHour(in: hourlyToday)
        } else {
            peakHour = aggregator.peakDownloadHourToday(now: now)
        }
        peakDay = aggregator.peakDownloadDayThisCycle(now: now, from: fetched)
    }

    /// The figure the menu bar shows in `mode`, with the start date its
    /// tooltip names for all time, worked out on its own rather than as one
    /// of the headlines. The menu bar asks for its one figure every five
    /// seconds, on the main thread, and every headline at once costs far more
    /// than the one. Even the one, read whole, was 20 milliseconds for all
    /// time on 90 days of minute rows, so it is a running total: the hours
    /// that are over are summed once and only the current hour is read each
    /// time (`Aggregator.runningTotals`). The self-test holds it to the
    /// matching headline, which is always read whole.
    public static func figure(for mode: StatusMode, aggregator: Aggregator,
                              now: Date) -> (totals: Totals, since: Date?) {
        let cal = aggregator.cal
        switch mode {
        case .today: return (aggregator.runningTotals(cal.today(now), now: now), nil)
        case .last7: return (aggregator.runningTotals(cal.rollingDays(7, now: now), now: now), nil)
        case .last30: return (aggregator.runningTotals(cal.rollingDays(30, now: now), now: now), nil)
        case .allTime:
            guard let range = aggregator.allTimeRange(now: now) else { return (Totals(), nil) }
            return (aggregator.runningTotals(range, now: now), BytemeterCalendar.date(fromMinute: range.start))
        }
    }

    /// How the month or cycle stands against a cap of `limit` bytes, or nil
    /// with no cap. The menu bar asks with its figure, after every reading,
    /// so this is a running total too. It counts the month whatever period
    /// the figure shows.
    public static func cap(_ limit: UInt64, aggregator: Aggregator, now: Date) -> CapProgress? {
        guard limit > 0 else { return nil }
        let used = aggregator.runningTotals(aggregator.cal.thisCycle(now), now: now)
        return CapProgress(used: used.total, cap: limit, now: now, cal: aggregator.cal)
    }
}
