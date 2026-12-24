import Foundation

/// What the widget and Control Center draw: written by the app, read by the
/// extension. One file, so a cover can never be shown with another song's name.
struct WidgetSnapshot: Codable, Equatable, Sendable {
    static let kind = "BitChordMediaWidget"

    var title: String
    var artist: String
    var playing: Bool
    var canNext: Bool
    var canPrevious: Bool
    var explicit: Bool
    /// Already the size the widget shows it: extensions have little memory.
    var artwork: Data?

    /// On iPhone and iPad this is the App Group's folder, or nil in a copy signed
    /// without one.
    ///
    /// A Mac app is only given a group's folder when a developer team signed it,
    /// which the download is not: macOS then asks the listener to allow "access to
    /// data from other apps", and refuses the widget altogether. So on the Mac it
    /// is a folder of the app's own, which the widget's entitlements let it read.
    static var folder: URL? {
        #if os(macOS)
        // The extension's own idea of home is its sandbox.
        guard let home = getpwuid(getuid())?.pointee.pw_dir else { return nil }
        return URL(fileURLWithPath: String(cString: home), isDirectory: true)
            .appendingPathComponent("Library/Application Support/BitChord/Widget", isDirectory: true)
        #else
        return shared
        #endif
    }

    #if os(iOS)
    private static let shared: URL? = AppGroupName.candidates(granted: AppGroupName.granted()).lazy
        .compactMap { FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) }.first
    #endif

    private static func file(in folder: URL) -> URL { folder.appendingPathComponent("widget-state.plist") }

    static func read(from folder: URL? = folder) -> WidgetSnapshot? {
        guard let folder, let data = try? Data(contentsOf: file(in: folder)) else { return nil }
        return try? PropertyListDecoder().decode(WidgetSnapshot.self, from: data)
    }

    func write(to folder: URL? = Self.folder) throws {
        guard let folder else { return }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try encoder.encode(self).write(to: Self.file(in: folder), options: .atomic)
    }
}

/// Which App Group this copy really has. Signing apps rename it: SideStore and
/// AltStore add the listener's team to its name, and others sign with whatever
/// groups their certificate came with. Both leave the profile that says so in
/// the app and in its extension, so the two arrive at the same one.
enum AppGroupName {
    static let ours = "group.app.bitchord.BitChord"

    /// Ours, then one made from it, then any other, always in the same order.
    static func candidates(granted: [String]) -> [String] {
        let others = Set(granted).subtracting([ours]).sorted()
        return [ours] + others.filter { $0.contains(ours) } + others.filter { !$0.contains(ours) }
    }

    static func granted(in bundle: URL = Bundle.main.bundleURL) -> [String] {
        // An extension sits in PlugIns, two folders inside its app.
        let places = bundle.pathExtension == "appex"
            ? [bundle, bundle.deletingLastPathComponent().deletingLastPathComponent()] : [bundle]
        for place in places {
            guard let profile = try? Data(contentsOf: place.appendingPathComponent("embedded.mobileprovision")) else { continue }
            return groups(inProfile: profile)
        }
        return []
    }

    /// A profile is a signed envelope around a property list.
    static func groups(inProfile data: Data) -> [String] {
        guard let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex),
              let plist = try? PropertyListSerialization.propertyList(
                  from: data.subdata(in: start.lowerBound..<end.upperBound), format: nil
              ) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any] else { return [] }
        return (entitlements["com.apple.security.application-groups"] as? [String] ?? []).filter { !$0.contains("*") }
    }
}
