import Foundation

/// The apps people sign BitChord with, and the links each one answers to.
/// The raw value is what `bitchord.signer` has always stored.
enum SignerApp: String, CaseIterable, Identifiable {
    case esignReborn = "ESign Reborn"
    case esign = "ESign"
    case altStore = "AltStore Classic"
    case sideStore = "SideStore"
    case feather = "Feather"
    case other = "Other"

    static let key = "bitchord.signer"

    var id: String { rawValue }

    /// Each is also listed under `LSApplicationQueriesSchemes` in project.yml.
    var scheme: String? {
        switch self {
        case .esignReborn: "esignreborn"
        case .esign: "esign"
        case .altStore: "altstore"
        case .sideStore: "sidestore"
        case .feather: "feather"
        case .other: nil
        }
    }

    /// Renews what it installed on its own, without the file.
    var refreshesInPlace: Bool { self == .altStore || self == .sideStore }

    var home: URL? { scheme.flatMap { URL(string: $0 + "://") } }

    /// Has the signer fetch, sign and install a published file.
    func install(_ ipa: URL?) -> URL? {
        guard let scheme, let ipa, ipa.scheme == "https", ipa.host == "github.com",
              ipa.path.hasPrefix("/bagumamartin/BitChord/releases/download/"),
              ipa.pathExtension == "ipa", ipa.user == nil, ipa.password == nil else { return nil }
        // Feather takes the address as it is, after the path.
        if self == .feather { return URL(string: "feather://install/" + ipa.absoluteString) }
        guard let encoded = ipa.absoluteString.addingPercentEncoding(
            withAllowedCharacters: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        ) else { return nil }
        return URL(string: scheme + "://install?url=" + encoded)
    }

    /// Opens the signer with a source to subscribe to; see `UpdateChannel.source`.
    func addSource(_ source: String) -> URL? {
        switch self {
        case .esign: URL(string: "esign://addsource?url=" + source)
        case .altStore: URL(string: "altstore://source?url=" + source)
        case .sideStore: URL(string: "sidestore://source?url=" + source)
        case .feather: URL(string: "feather://source/" + source)
        case .esignReborn, .other: nil
        }
    }

    /// The likeliest signer among those on the device. A week-long signature
    /// comes from a free account, which SideStore and AltStore are built for.
    static func guess(installed: Set<SignerApp>, shortLived: Bool) -> SignerApp? {
        let order: [SignerApp] = shortLived
            ? [.sideStore, .altStore, .feather, .esignReborn, .esign]
            : [.esignReborn, .esign, .feather, .sideStore, .altStore]
        return order.first(where: installed.contains)
    }
}
