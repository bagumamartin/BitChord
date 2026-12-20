import Foundation

/// What is currently playing, as far as canvas candidate validation needs.
struct CanvasTrackQuery: Equatable {
    var title: String
    /// Raw credited artist string ("A, B feat. C"); split internally.
    var artist: String
    var album: String?
    var durationSeconds: Double?
    /// Provider track id or ISRC when the playing source exposes one.
    var trackId: String?
}

/// Metadata a provider attached to a canvas candidate. Every field is
/// optional: providers that cannot supply a field simply leave it out and
/// the matcher scores what it has.
struct CanvasCandidateInfo: Equatable {
    var title: String?
    var artist: String?
    var album: String?
    var durationSeconds: Double?
    var trackId: String?
}

struct CanvasMatchVerdict: Equatable {
    var accepted: Bool
    /// 0...1; compare against [CanvasCandidateMatcher.acceptThreshold].
    var confidence: Double
    var reasons: [String]
}

/// Validates a canvas (animated artwork) candidate against the playing track
/// before it is shown. Pure Foundation so it can be compiled and tested
/// standalone with swiftc (see AppleApp/tests/CanvasMatching/).
///
/// Scoring, not just gating: title, artist, duration and album each
/// contribute weighted evidence, an explicit ID match (ISRC / provider track
/// id) wins outright, and hard version tags (live, remix, acoustic, sped up,
/// instrumental…) reject a candidate outright unless the playing track
/// carries the same tag.
enum CanvasCandidateMatcher {
    /// Confidence at or above this accepts the candidate.
    static let acceptThreshold = 0.62

    /// Version tags that indicate a *different recording*; a mismatch on
    /// either side rejects the candidate.
    static let hardVersionTags: Set<String> = [
        "live", "remix", "acoustic", "instrumental", "spedup", "slowed", "karaoke",
    ]

    /// Edition tags that only cost a little confidence (remasters and edits
    /// are usually the same performance).
    static let softVersionTags: Set<String> = [
        "remaster", "edit", "radioedit", "mono", "stereo", "deluxe", "extended", "version",
    ]

    static func evaluate(query: CanvasTrackQuery, candidate: CanvasCandidateInfo) -> CanvasMatchVerdict {
        var reasons: [String] = []

        // An explicit ID match is the strongest possible evidence: same
        // ISRC / provider track id means same recording, full stop.
        if let a = query.trackId?.trimmingCharacters(in: .whitespacesAndNewlines), !a.isEmpty,
           let b = candidate.trackId?.trimmingCharacters(in: .whitespacesAndNewlines), !b.isEmpty,
           a.caseInsensitiveCompare(b) == .orderedSame {
            return CanvasMatchVerdict(accepted: true, confidence: 1, reasons: ["id-match"])
        }

        // A candidate with no metadata at all cannot be validated here; the
        // provider's own pre-filter already matched it, so accept it as-is.
        if candidate.title == nil, candidate.artist == nil, candidate.album == nil,
           candidate.durationSeconds == nil, candidate.trackId == nil {
            return CanvasMatchVerdict(accepted: true, confidence: 0.5, reasons: ["no-candidate-metadata"])
        }

        var score = 0.0
        var rejected = false

        // ---- title --------------------------------------------------------
        if let candidateTitle = candidate.title, !candidateTitle.isBlank() {
            let want = comparisonTitle(query.title)
            let got = comparisonTitle(candidateTitle)
            if want.isEmpty && got.isEmpty {
                score += 0.2
                reasons.append("title-degenerate")
            } else if keysMatch(want, got) {
                score += 0.55
                reasons.append("title-match")
            } else {
                rejected = true
                reasons.append("title-mismatch")
            }
        } else {
            // The provider did not say which track the clip belongs to.
            score += 0.35
            reasons.append("no-candidate-title")
        }

        // ---- version tags --------------------------------------------------
        let wantHard = hardTags(in: query.title)
        let gotHard = candidate.title.map { hardTags(in: $0) } ?? []
        let hardMismatch = wantHard.symmetricDifference(gotHard)
        if !hardMismatch.isEmpty {
            rejected = true
            reasons.append("version-mismatch:\(hardMismatch.sorted().joined(separator: "+"))")
        }
        let wantSoft = softTags(in: query.title)
        let gotSoft = candidate.title.map { softTags(in: $0) } ?? []
        let softMismatch = wantSoft.symmetricDifference(gotSoft)
        if !softMismatch.isEmpty {
            score -= min(0.05 * Double(softMismatch.count), 0.15)
            reasons.append("edition-differs:\(softMismatch.sorted().joined(separator: "+"))")
        }

        // ---- artist (any-of credited artists) ------------------------------
        let wantArtists = splitArtists(query.artist)
        if let candidateArtist = candidate.artist, !candidateArtist.isBlank() {
            let gotArtists = splitArtists(candidateArtist)
            if wantArtists.isEmpty || gotArtists.isEmpty {
                score += 0.1
                reasons.append("artist-uncomparable")
            } else if wantArtists.contains(where: { gotArtists.contains($0) }) {
                let allCovered = wantArtists.allSatisfy { gotArtists.contains($0) }
                score += allCovered ? 0.3 : 0.25
                reasons.append(allCovered ? "artist-all" : "artist-any")
            } else {
                rejected = true
                reasons.append("artist-mismatch")
            }
        } else {
            score += 0.15
            reasons.append("no-candidate-artist")
        }

        // ---- duration ------------------------------------------------------
        if let want = query.durationSeconds, want > 0,
           let got = candidate.durationSeconds, got > 0 {
            let diff = abs(want - got)
            let tolerance = max(3, want * 0.02)
            let hardLimit = max(10, want * 0.05)
            if diff <= tolerance {
                score += 0.15
                reasons.append("duration-match")
            } else if diff <= hardLimit {
                score += 0.05
                reasons.append("duration-near")
            } else {
                rejected = true
                reasons.append("duration-mismatch")
            }
        } else {
            score += 0.05
            reasons.append("duration-unknown")
        }

        // ---- album (supporting evidence only) ------------------------------
        if let wantAlbum = query.album, !wantAlbum.isBlank(),
           let gotAlbum = candidate.album, !gotAlbum.isBlank() {
            if normalize(wantAlbum) == normalize(gotAlbum) {
                score += 0.05
                reasons.append("album-match")
            } else {
                // Deluxe editions and compilations rename albums; cost a
                // little confidence but never reject on album alone.
                score -= 0.05
                reasons.append("album-differs")
            }
        }

        let confidence = min(1, max(0, score))
        let accepted = !rejected && confidence >= acceptThreshold
        if !accepted, !rejected {
            reasons.append("below-threshold")
        }
        return CanvasMatchVerdict(accepted: accepted, confidence: confidence, reasons: reasons)
    }

    // MARK: - normalisation

    /// Fold case, diacritics and punctuation so catalogue names compare equal.
    /// Letters and numbers of *any* script are kept (CJK, Cyrillic, …), so
    /// non-latin titles still match; everything else collapses to single
    /// spaces.
    static func normalize(_ raw: String) -> String {
        var folded = raw.folding(options: .diacriticInsensitive, locale: Locale(identifier: "en_US_POSIX"))
        for (pair, replacement) in Self.specialFolds {
            folded = folded.replacingOccurrences(of: pair, with: replacement, options: .caseInsensitive)
        }
        folded = folded.lowercased()
        var out = String()
        out.reserveCapacity(folded.count)
        var pendingSpace = false
        for scalar in folded.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter,
                 .modifierLetter, .otherLetter, .decimalNumber, .letterNumber, .otherNumber:
                if pendingSpace, !out.isEmpty { out.append(" ") }
                pendingSpace = false
                out.unicodeScalars.append(scalar)
            default:
                pendingSpace = true
            }
        }
        return out
    }

    private static let specialFolds: [(String, String)] = [
        ("æ", "ae"), ("œ", "oe"), ("ß", "ss"), ("ø", "o"),
        ("ł", "l"), ("đ", "d"), ("ð", "d"), ("þ", "th"),
    ]

    /// Title key used for comparison: parenthesised/bracketed asides and
    /// trailing feat. credits are dropped ("Song (feat. X)" and
    /// "Song [Remastered]" both key as "song"). Version evidence itself is
    /// judged separately through [hardTags]/[softTags] and [keysMatch], which
    /// also lets one key extend the other with a version/edition word
    /// ("song" matches "song live at wembley", but "i live" does not match
    /// "i live more").
    static func comparisonTitle(_ raw: String) -> String {
        var work = raw.folding(options: .diacriticInsensitive, locale: Locale(identifier: "en_US_POSIX")).lowercased()
        // Drop parenthesised and bracketed asides: "(feat. X)", "[Remastered]".
        for pattern in [#"\([^)]*\)"#, #"\[[^]]*\]"#, #"\{[^}]*\}"#] {
            work = work.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        // Drop an unparenthesised trailing feat. credit.
        work = work.replacingOccurrences(
            of: #"\s+(?:feat|ft|featuring)\.?[\s:].*$"#,
            with: "", options: [.regularExpression, .caseInsensitive]
        )
        let key = mergeVersionPhrases(normalize(work))
        return key.split(separator: " ").joined(separator: " ")
    }

    private static func keysMatch(_ ka: String, _ kb: String) -> Bool {
        if ka.isEmpty || kb.isEmpty { return ka == kb }
        if ka == kb { return true }
        let (shorter, longer) = ka.count <= kb.count ? (ka, kb) : (kb, ka)
        guard longer.hasPrefix(shorter + " ") else { return false }
        let rest = longer.dropFirst(shorter.count + 1)
        guard let firstWord = rest.split(separator: " ").first else { return false }
        return isVersionWord(String(firstWord))
    }

    /// Hard version tags present in a title ("live", "remix", …).
    static func hardTags(in raw: String) -> Set<String> {
        tags(in: raw, matching: hardVersionTags)
    }

    /// Soft edition tags present in a title ("remaster", "edit", …).
    static func softTags(in raw: String) -> Set<String> {
        tags(in: raw, matching: softVersionTags)
    }

    private static func tags(in raw: String, matching wanted: Set<String>) -> Set<String> {
        let key = mergeVersionPhrases(normalize(raw))
        var found = Set<String>()
        for word in key.split(separator: " ") {
            let tag = canonicalTag(String(word))
            if wanted.contains(tag) { found.insert(tag) }
        }
        return found
    }

    private static func isVersionWord(_ word: String) -> Bool {
        let tag = canonicalTag(word)
        return hardVersionTags.contains(tag) || softVersionTags.contains(tag)
    }

    /// Map inflected spellings onto canonical tag names.
    private static func canonicalTag(_ word: String) -> String {
        switch word {
        case "remixes", "rmx", "rmxed": return "remix"
        case "unplugged", "stripped": return "acoustic"
        case "instr": return "instrumental"
        case "sped": return "spedup"
        case "remastered", "remastering": return "remaster"
        case "edits": return "edit"
        default: return word
        }
    }

    /// Join multi-word version phrases so tag detection sees one token.
    private static func mergeVersionPhrases(_ normalized: String) -> String {
        normalized
            .replacingOccurrences(of: "sped up", with: "spedup")
            .replacingOccurrences(of: "slowed down", with: "slowed")
            .replacingOccurrences(of: "slowed and reverb", with: "slowed")
            .replacingOccurrences(of: "radio edit", with: "radioedit")
    }

    /// Credited artists in a raw artist string, normalised. Splits on the
    /// separators catalogues use: commas, "&", "×", "x", feat./ft./featuring
    /// and "with".
    static func splitArtists(_ raw: String) -> [String] {
        let separators = #"\s*,\s*|\s*&\s*|\s*×\s*|\s+x\s+|\s+feat\.?\s+|\s+ft\.?\s+|\s+featuring\s+|\s+with\s+"#
        let sentinel = "\u{0}"
        let split = raw.replacingOccurrences(
            of: separators, with: sentinel, options: [.regularExpression, .caseInsensitive]
        )
        return split.components(separatedBy: sentinel)
            .map { normalize($0) }
            .filter { !$0.isEmpty }
    }

    /// Stable cache key for a lookup: comparison title, sorted artists,
    /// album, a coarse duration bucket and the hard version tags, so two
    /// different versions of the same song never share a cached result.
    static func cacheKey(for query: CanvasTrackQuery) -> String {
        let artists = splitArtists(query.artist).sorted().joined(separator: ",")
        let album = query.album.map { normalize($0) } ?? ""
        let duration = query.durationSeconds.map { String(Int(($0 / 5).rounded()) * 5) } ?? ""
        let tags = hardTags(in: query.title).sorted().joined(separator: "+")
        return "\(comparisonTitle(query.title))|\(artists)|\(album)|\(duration)|\(tags)"
    }
}

private extension String {
    func isBlank() -> Bool {
        trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
