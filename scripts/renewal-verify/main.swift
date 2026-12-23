import Foundation

var failures = 0, total = 0
func check(_ ok: Bool, _ what: String) {
    total += 1
    if !ok { failures += 1 }
    print("  \(ok ? "ok  " : "FAIL") \(what)")
}

var calendar = Calendar(identifier: .gregorian)
calendar.timeZone = TimeZone(identifier: "Africa/Kampala")!
func at(_ day: Int, _ hour: Int) -> Date {
    calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour))!
}

// The envelope: signed bytes around a plain property list.
func envelope(_ created: Date, _ expires: Date) -> Data {
    let plist = try! PropertyListSerialization.data(
        fromPropertyList: ["CreationDate": created, "ExpirationDate": expires, "LocalProvision": true],
        format: .xml, options: 0)
    return Data([0x30, 0x82, 0x00, 0xff]) + plist + Data([0x00, 0x13, 0x37])
}
let week = SigningProfile(data: envelope(at(10, 14), at(17, 14)))
check(week == SigningProfile(created: at(10, 14), expires: at(17, 14)), "a free account's profile is read out of its envelope")
check(week?.isShortLived == true, "seven days is short-lived")
check(SigningProfile(data: Data("not a profile".utf8)) == nil, "other bytes are no profile")
check(SigningProfile(data: envelope(at(17, 14), at(10, 14))) == nil, "an end before the start is no profile")

let free = SigningProfile(created: at(10, 14), expires: at(17, 14))
check(free.reminders(end: free.expires, now: at(10, 15), calendar: calendar) == [at(15, 14), at(16, 14), at(17, 11)],
      "a week reminds two days, one day and three hours before")
check(free.reminders(end: free.expires, now: at(16, 15), calendar: calendar) == [at(17, 11)], "past reminders are dropped")
check(free.reminders(end: free.expires, now: at(18, 0), calendar: calendar).isEmpty, "nothing after the end")
let night = SigningProfile(created: at(10, 3), expires: at(17, 3))
check(night.reminders(end: night.expires, now: at(10, 4), calendar: calendar) == [at(14, 20), at(15, 20), at(16, 20)],
      "night reminders move to the evening before")
let late = SigningProfile(created: at(10, 23), expires: at(17, 23))
let lateDates = late.reminders(end: late.expires, now: at(10, 23), calendar: calendar)
check(lateDates == [at(15, 20), at(16, 20), at(17, 20)], "late reminders come earlier the same evening")
check(lateDates.allSatisfy { $0 < late.expires }, "every reminder comes before the end")
let year = SigningProfile(created: at(1, 12), expires: at(1, 12).addingTimeInterval(365 * 86_400))
check(!year.isShortLived && year.reminders(end: year.expires, now: at(1, 13), calendar: calendar).count == 3, "a year-long profile reminds three times")

check(free.end(confirmedRenewal: nil) == at(17, 14), "without a renewal the profile's date stands")
check(free.end(confirmedRenewal: at(15, 14)) == at(22, 14), "a confirmed refresh counts a week from then")
check(free.end(confirmedRenewal: at(9, 14)) == at(17, 14), "a refresh from before this install is ignored")

let ipa = URL(string: "https://github.com/bagumamartin/BitChord/releases/download/v1.2.4/BitChord-1.2.4-build1-ios-unsigned.ipa")!
for signer in SignerApp.allCases where signer != .other {
    let link = signer.install(ipa)
    if signer == .feather {
        check(link?.absoluteString == "feather://install/" + ipa.absoluteString, "Feather gets the plain address")
    } else {
        let query = link.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
        check(query?.host == "install" && query?.scheme == signer.scheme
              && query?.queryItems?.first(where: { $0.name == "url" })?.value == ipa.absoluteString,
              "\(signer.rawValue) reads the whole address back")
    }
    check(signer.home != nil, "\(signer.rawValue) can be opened on its own")
}
let source = "https://bagumamartin.github.io/BitChord/nightly/source.json"
for signer in [SignerApp.esign, .altStore, .sideStore, .feather] {
    check(signer.addSource(source)?.absoluteString.hasSuffix(source) == true, "\(signer.rawValue) is given the channel's source")
}
check(SignerApp.other.install(ipa) == nil && SignerApp.other.home == nil, "Other has nothing to open")
check(SignerApp.sideStore.install(URL(string: "https://example.com/BitChord.ipa")!) == nil, "a file from elsewhere is refused")
check(SignerApp.guess(installed: [.esign, .sideStore], shortLived: true) == .sideStore, "a week-long signature points to SideStore")
check(SignerApp.guess(installed: [.esign, .sideStore], shortLived: false) == .esign, "a long one points to ESign")
check(SignerApp.guess(installed: [], shortLived: true) == nil, "no signer, no guess")

let project = (try? String(contentsOfFile: CommandLine.arguments[1], encoding: .utf8)) ?? ""
let queries = project.split(separator: "\n").first { $0.contains("LSApplicationQueriesSchemes") } ?? ""
check(SignerApp.allCases.compactMap(\.scheme).allSatisfy { queries.contains($0) }, "every signer's scheme is declared")
check(project.contains("- app.bitchord.renewal") && project.contains("- fetch"), "the background check is declared")

if CommandLine.arguments.count > 2 {
    let real = (try? Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2]))).flatMap(SigningProfile.init(data:))
    check(real != nil, "the given profile is read: \(real.map { "\($0.created) to \($0.expires)" } ?? "no")")
}
print(failures == 0 ? "\nall \(total) checks passed" : "\n\(failures) of \(total) failed")
exit(failures == 0 ? 0 : 1)
