import Foundation
import Security

/// What the installed copy's signature says about how long it will open.
///
/// A sideloaded app carries the profile it was signed with. One from a free
/// Apple account lasts seven days, after which iOS refuses to open the app and
/// nothing inside it can run, so the date has to be read and acted on before.
/// Kept to Foundation and Security so `scripts/check-renewal.sh` can run it.
struct SigningProfile: Equatable {
    let created: Date
    /// The earlier of the profile's own end and its certificate's.
    let expires: Date
    /// How long a new one from the same signer should last.
    var lifetime: TimeInterval { max(0, expires.timeIntervalSince(created)) }
    /// A week from a free account; paid and shared certificates run for months.
    var isShortLived: Bool { lifetime < 10 * Self.day }

    static let day: TimeInterval = 86_400

    init(created: Date, expires: Date) {
        self.created = created
        self.expires = expires
    }

    /// The property list sits in plain text inside the signed envelope.
    init?(data: Data) {
        guard let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex),
              let plist = try? PropertyListSerialization.propertyList(
                from: data.subdata(in: start.lowerBound..<end.upperBound), format: nil) as? [String: Any],
              let created = plist["CreationDate"] as? Date,
              let expires = plist["ExpirationDate"] as? Date, expires > created else { return nil }
        // Which certificate signed this copy is not said, so the longest-lived
        // one counts: a reminder that comes too early is the worse mistake.
        let certificates = (plist["DeveloperCertificates"] as? [Data] ?? []).compactMap { der in
            SecCertificateCreateWithData(nil, der as CFData).flatMap { SecCertificateCopyNotValidAfterDate($0) as Date? }
        }
        let certificateEnd = certificates.max().flatMap { $0 > created ? $0 : nil }
        self.init(created: created, expires: min(expires, certificateEnd ?? expires))
    }

    /// Nil for an App Store or TestFlight copy, which carries no profile.
    static func installed(in bundle: Bundle = .main) -> SigningProfile? {
        guard let url = bundle.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url) else { return nil }
        return SigningProfile(data: data)
    }

    /// SideStore and AltStore refresh by handing iOS a new profile and leaving
    /// the app's files alone, so the date read above does not move. When the
    /// listener says they refreshed, the week is counted from then.
    func end(confirmedRenewal: Date?) -> Date {
        guard let confirmedRenewal, confirmedRenewal > created else { return expires }
        return max(expires, confirmedRenewal.addingTimeInterval(lifetime))
    }

    /// How long before the end the app itself starts asking.
    var noticePeriod: TimeInterval { isShortLived ? 2 * Self.day : 14 * Self.day }

    /// When to remind, earliest first. A reminder that would fall at night moves
    /// back to the evening before, never later.
    func reminders(end: Date, now: Date, calendar: Calendar = .current) -> [Date] {
        let leads: [TimeInterval] = isShortLived
            ? [2 * Self.day, Self.day, 3 * 3_600]
            : [14 * Self.day, 3 * Self.day, Self.day]
        var dates: [Date] = []
        for lead in leads {
            let date = Self.waking(end.addingTimeInterval(-lead), calendar: calendar)
            guard date > now, dates.last.map({ date.timeIntervalSince($0) >= 3_600 }) ?? true else { continue }
            dates.append(date)
        }
        return dates
    }

    private static func waking(_ date: Date, calendar: Calendar) -> Date {
        let hour = calendar.component(.hour, from: date)
        if hour >= 22 { return calendar.date(bySettingHour: 20, minute: 0, second: 0, of: date) ?? date }
        guard hour < 9, let before = calendar.date(byAdding: .day, value: -1, to: date) else { return date }
        return calendar.date(bySettingHour: 20, minute: 0, second: 0, of: before) ?? date
    }
}
