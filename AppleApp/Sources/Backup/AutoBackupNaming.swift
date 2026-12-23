import Foundation

/// The automatic-backup filename convention, kept in its own file so the
/// check scripts can compile it without the SwiftUI SDK (which
/// `AutoBackup.swift` needs for `UIKit`).
///
/// The device id sits in the filename so pruning can tell this device's
/// files from every other device's without opening each one, and the
/// timestamp keeps successive runs from colliding.
///
/// The date formatter uses a fixed `en_US_POSIX` locale and Gregorian
/// calendar: filenames must sort identically on every device regardless of
/// the user's region, and a budget locale with a non-Gregorian calendar
/// (e.g. Japanese) would produce non-ASCII digits that break the sort.
enum AutoBackupNaming {

    /// How many snapshots per device the folder keeps before the oldest are
    /// pruned.
    static let keptSnapshotsPerDevice = 5

    /// The filename for one automatic backup of `deviceId` at `date`.
    static func filename(deviceId: String, date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        return "bitchord-auto-\(deviceId)-\(formatter.string(from: date)).json"
    }

    /// Whether a filename looks like an automatic backup this app wrote.
    static func isAutoBackupFilename(_ name: String) -> Bool {
        name.hasPrefix("bitchord-auto-") && name.hasSuffix(".json")
    }
}
