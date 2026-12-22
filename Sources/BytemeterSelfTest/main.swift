import Foundation

// A plain executable rather than XCTest: XCTest cannot be resolved with the
// Command Line Tools alone, and this must run without full Xcode. The checks
// below are the real ones, covering the counting rules that have to be right.
//
// Each check is a function in the file for its subject (LedgerChecks.swift,
// DatabaseChecks.swift and the rest), and the helpers they share are in
// Harness.swift. They run side by side, so a check may share nothing that
// changes with another: each makes its own database.

// `--measure` times the engine's repeated work and exits; see Measure.swift.
// It checks nothing, so it runs in place of the checks, never with them.
if CommandLine.arguments.contains("--measure") {
    runMeasurements()
    try? FileManager.default.removeItem(atPath: scratchFolder)
    exit(0)
}

// It waits more than four seconds for a lock, so it starts first.
let everyCheck: [() -> Void] = [
    checkOpenWaitsOutAnotherUpgrade,
    checkOrdinaryReadingBooksItsDelta,
    checkFirstSightIsABaseline,
    checkResetBooksNoSpike,
    checkThirtyTwoBitWrapIsCarried,
    checkFarFallIsAResetNotAWrap,
    checkSleepGapIsSpreadWhole,
    checkRelaunchRecoversTheGap,
    checkOnlyPhysicalInterfacesCount,
    checkUnitsAreDecimal,
    checkNoFigureReadsAsAThousand,
    checkBucketsAddUpOnConflict,
    checkBaselinesRoundTrip,
    checkPruningLosesNoByte,
    checkWeekStartsOnMonday,
    checkTopTalkersRankByTotal,
    checkTopTalkersWhileAway,
    checkStatusModesCycle,
    checkOnlySpreadRowsAreEstimated,
    checkMeasuredBytesNeverClearTheMark,
    checkMinuteKeepsItsEstimatedBytes,
    checkVersion2MarksOnlySpreadRows,
    checkVersion3KeepsEveryFigure,
    checkVersion4DropsTheMinuteIndexes,
    checkPruningKeepsTheMark,
    checkPruningKeepsEstimatedBytesExactly,
    checkShapedViewsCarryTheEstimate,
    checkRestartBooksBytesSinceBoot,
    checkIdleInterfaceSaysNothingAcrossRestart,
    checkRestartIsDecidedFirst,
    checkCounterSourceIsPerReading,
    checkFailedWriteMovesNothing,
    checkSkippedMidnightsKeepEachDay,
    checkClockChangeHoursKeepTheirSlot,
    checkPruningKeepsLocalHoursInEveryZone,
    checkClockSetBackwardsBooksNothingInThePast,
    checkMonthByMonthKeepsTheNewestMonths,
    checkClockThatStaysWrongBooksNothingInThePast,
    checkAveragesCountFromWhenCountingBegan,
    checkProjectionOnACyclesFirstDay,
    checkHeatmapAveragesWholeWeeks,
    checkSevenDayAverageCountsWholeDays,
    checkTodayAgainstYesterdayAtThisTime,
    checkYesterdayUntilStaysInYesterday,
    checkTwoProcessesCanMigrateAtOnce,
    checkReadingBeforeSleep,
    checkProcessTallyDeltas,
    checkPerAppRowsAreHeld,
    checkSleepSpreadIsIdle,
    checkWriteReadingCounterSourceAndRollback,
    checkAllTimeIsTheSumOfSamples,
    checkAsOfAMomentMatchesThatMoment,
    checkHeadlinesAreOneSet,
    checkMenuBarFigureIsARunningTotal,
    checkMenuOffersThePeriods,
    checkMenuIsFourPeriodsInDownload,
    checkProcessNames,
    checkRecentEventsStopAtTheMoment,
    checkDataFolderIsPrivate,
    checkReadOnlyOpenChangesNothing,
    checkCapSaysWhatIsLeftOrOver,
    checkCapLevelWarnsFromEightyPercent,
    checkMonthByMonthNamesItsPeriods,
    checkMenuSaysWhenRecordingStops,
    checkMenuSaysCountingHasJustStarted,
    checkEventsReadInPlainWords,
    checkKeptFormattersLabelAsAFreshOne,
    checkOneFetchGivesTheSameViews,
    runAppChecks,
    runDashboardChecks,
]
DispatchQueue.concurrentPerform(iterations: everyCheck.count) { everyCheck[$0]() }

// MARK: - Result

try? FileManager.default.removeItem(atPath: scratchFolder)
print("Bytemeter self-test: \(checksRun) checks run, \(failures.count) failed.")
for failure in failures.sorted() { print("  FAILED: \(failure)") }
exit(failures.isEmpty ? 0 : 1)
