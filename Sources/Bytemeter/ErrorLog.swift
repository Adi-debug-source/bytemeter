import Foundation
import BytemeterCore

/// Writes one line to standard error. Run as the login item, that is
/// `~/Library/Logs/Bytemeter/bytemeter.err` (see Scripts/bytemeter.plist); run
/// from a terminal, it is the terminal.
func logError(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

/// The same with the date and time in front, for what the running app
/// reports, since its log is read days later. The engine reports a failed
/// transaction through it too, as the app's `Database.log`.
func logEvent(_ message: String) {
    logError(BytemeterCalendar().timestampLabel(Date()) + " " + message)
}
