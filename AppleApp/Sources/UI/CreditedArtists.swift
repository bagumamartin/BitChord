import SwiftUI
import BitChordShared

/// One name in a credit line. Port of upstream `ArtistCredit`.
///
/// A track carries a channel id for its main artist and nothing for the rest,
/// so only the lead credit keeps a `browseId`; every other name is resolved by
/// exact-name lookup when it is tapped (see `AppModel.openArtist`).
struct ArtistCredit: Hashable {
    let name: String
    let browseId: String?
}

/// Cuts a byline into the artists it credits. Port of upstream's
/// `splitCreditLine` and its `CREDIT_SEPARATOR`.
///
/// The track's own id belongs to the lead, and to nobody else: handing it to a
/// different name would open the wrong artist's page, which is exactly the
/// mistake the exact-name lookup exists to avoid.
enum CreditedArtists {
    /// The marks a byline joins credits with: a comma, " & ", and the words
    /// "x", "and", "feat.", "ft." and "with", each standing between spaces.
    private static let separatorPattern = #",\s|\s&\s|\s(?:x|and|feat\.?|ft\.?|with)\s"#

    static func split(_ byline: String, primaryArtistId: String?) -> [ArtistCredit] {
        let text = byline.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return [] }

        guard let regex = try? NSRegularExpression(
            pattern: separatorPattern, options: [.caseInsensitive]
        ) else {
            return [ArtistCredit(name: text, browseId: primaryArtistId)]
        }
        let cuts = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        if cuts.isEmpty {
            return [ArtistCredit(name: text, browseId: primaryArtistId)]
        }

        var out: [ArtistCredit] = []
        var start = text.startIndex
        for cut in cuts {
            guard let range = Range(cut.range, in: text) else { continue }
            let name = text[start..<range.lowerBound]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty {
                out.append(ArtistCredit(
                    name: name,
                    browseId: out.isEmpty ? primaryArtistId : nil
                ))
            }
            start = range.upperBound
        }
        let tail = text[start...].trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty {
            out.append(ArtistCredit(name: tail, browseId: nil))
        }
        if out.isEmpty {
            out.append(ArtistCredit(name: text, browseId: primaryArtistId))
        }
        return out
    }
}

/// The song menu's "Open Artist" action.
///
/// A byline that credits one artist opens that artist, as it always has. A
/// collaboration gets a submenu naming every credit instead of silently
/// opening the lead — the same choice the player's credit line offers, where
/// each name opens its own page. Names the track carries no channel for are
/// resolved by exact-name lookup (`AppModel.openArtist`), so a near miss opens
/// a search for the name rather than somebody else's page.
struct OpenArtistAction: View {
    let artist: String
    let artistId: String?
    @Environment(AppModel.self) private var appModel

    var body: some View {
        let credits = CreditedArtists.split(artist, primaryArtistId: artistId)
        if credits.count > 1 {
            Menu {
                ForEach(credits, id: \.name) { credit in
                    Button(credit.name) {
                        appModel.openArtist(named: credit.name, knownId: credit.browseId)
                    }
                }
            } label: {
                Label("Open Artist", systemImage: "person.crop.circle")
            }
        } else if let artistId {
            Button("Open Artist", systemImage: "person.crop.circle") {
                appModel.pendingDetail = .detail(browseId: artistId, title: artist)
            }
        }
    }
}
