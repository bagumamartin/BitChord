import Foundation
import Foundation

// MARK: - DASH → HLS Adapter
//
// Converts a parsed DASH MPD into HLS playlists that AVPlayer can consume.
// The segments themselves always point at the ORIGINAL remote URLs — no
// transcoding, no re-muxing. Only the playlist documents are generated
// locally.
//
// Two playlists are produced per DASH presentation:
//   1. A master playlist (.m3u8) listing each audio rendition with
//      CODECS/CHANNELS/BANDWIDTH attributes.
//   2. A media playlist per rendition with EXT-X-MAP for the init segment,
//      EXTINF per media segment, EXT-X-BYTERANGE for SegmentBase, and
//      EXT-X-ENDLIST for static (VOD) presentations.
//
// Rendition selection preference order (user-configurable via settings):
//   1. Atmos — only when JOC is actually declared via SupplementalProperty /
//      EssentialProperty (urn:dolby:das:2018:complexity_index or similar).
//      Plain ec-3/ac-3 WITHOUT JOC signalling is Dolby Digital (Plus), never
//      Atmos.
//   2. FLAC/ALAC lossless — highest sample rate / bit depth the device route
//      supports.
//   3. E-AC-3 (Dolby Digital Plus).
//   4. AAC — highest bandwidth.

/// The result of converting a DASH manifest to HLS.
struct DashToHLSResult: Sendable {
    /// The master playlist content (EXT-X-STREAM-INF entries).
    let masterPlaylist: String
    /// Media playlists keyed by rendition ID.
    let mediaPlaylists: [String: String]
    /// The selected rendition after applying preference order.
    let selectedRendition: ResolvedDashRepresentation
    /// All available renditions, for diagnostics.
    let allRenditions: [ResolvedDashRepresentation]
}

/// Preference order for rendition selection.
enum DashRenditionPreference: String, Sendable, CaseIterable {
    case atmosFirst = "ATMOS_FIRST"
    case losslessFirst = "LOSSLESS_FIRST"
    case bandwidthFirst = "BANDWIDTH_FIRST"
}

enum DashToHLS {
    // MARK: - Public API

    /// Convert a parsed MPD into HLS playlists and select the best rendition.
    ///
    /// - Parameters:
    ///   - manifest: The parsed DASH manifest.
    ///   - documentURL: The URL the MPD was fetched from (for BaseURL resolution).
    ///   - preference: Rendition selection preference order.
    ///   - maxSampleRate: Maximum sample rate the output route supports (nil = no limit).
    ///   - maxBitDepth: Maximum bit depth the output route supports (nil = no limit).
    /// - Returns: The HLS playlists and selected rendition.
    static func convert(
        manifest: DashManifest,
        documentURL: URL,
        preference: DashRenditionPreference = .atmosFirst,
        maxSampleRate: Int? = nil,
        maxBitDepth: Int? = nil
    ) throws -> DashToHLSResult {
        let renditions = try resolveRenditions(manifest: manifest, documentURL: documentURL)
        guard !renditions.isEmpty else {
            throw DashParseError.noRepresentations
        }
        let selected = selectRendition(
            from: renditions,
            preference: preference,
            maxSampleRate: maxSampleRate,
            maxBitDepth: maxBitDepth
        )
        let master = generateMasterPlaylist(renditions: renditions, selected: selected)
        var mediaPlaylists: [String: String] = [:]
        for rendition in renditions {
            mediaPlaylists[rendition.id] = generateMediaPlaylist(
                rendition: rendition,
                isStatic: manifest.type != "dynamic"
            )
        }
        return DashToHLSResult(
            masterPlaylist: master,
            mediaPlaylists: mediaPlaylists,
            selectedRendition: selected,
            allRenditions: renditions
        )
    }

    // MARK: - Rendition Resolution

    /// Resolve all audio Representations from the MPD into fully-resolved
    /// renditions with computed segment URLs.
    static func resolveRenditions(
        manifest: DashManifest,
        documentURL: URL
    ) throws -> [ResolvedDashRepresentation] {
        var result: [ResolvedDashRepresentation] = []

        for period in manifest.periods {
            // Resolve period-level BaseURL
            let periodBase = resolveBaseURLs(
                period.baseURLs,
                parent: manifest.resolvedBaseURL(documentURL: documentURL) ?? documentURL
            )

            for adaptationSet in period.adaptationSets {
                // Only process audio adaptation sets
                guard isAudioAdaptationSet(adaptationSet) else { continue }

                let adaptationBase = resolveBaseURLs(
                    adaptationSet.baseURLs,
                    parent: periodBase
                )

                for representation in adaptationSet.representations {
                    let repBase = resolveBaseURLs(
                        representation.baseURLs,
                        parent: adaptationBase
                    )

                    // Merge properties: Representation overrides AdaptationSet
                    let codecs = representation.codecs ?? adaptationSet.codecs
                    let mimeType = representation.mimeType ?? adaptationSet.mimeType
                    let audioSamplingRate = representation.audioSamplingRate ?? adaptationSet.audioSamplingRate
                    let channelConfig = representation.audioChannelConfiguration ?? adaptationSet.audioChannelConfiguration
                    let supplemental = representation.supplementalProperties.isEmpty
                        ? adaptationSet.supplementalProperties
                        : representation.supplementalProperties
                    let essential = representation.essentialProperties.isEmpty
                        ? adaptationSet.essentialProperties
                        : representation.essentialProperties

                    // Segment info: Representation overrides AdaptationSet
                    let segmentTemplate = representation.segmentTemplate ?? adaptationSet.segmentTemplate
                    let segmentList = representation.segmentList ?? adaptationSet.segmentList
                    let segmentBase = representation.segmentBase ?? adaptationSet.segmentBase

                    let (initSegment, mediaSegments, totalDuration) = resolveSegments(
                        segmentTemplate: segmentTemplate,
                        segmentList: segmentList,
                        segmentBase: segmentBase,
                        baseURL: repBase,
                        representationID: representation.id,
                        bandwidth: representation.bandwidth ?? 0,
                        periodDuration: period.duration ?? manifest.mediaPresentationDuration
                    )

                    let sampleRate = parseSampleRate(audioSamplingRate)
                    let channels = parseChannelCount(channelConfig)
                    let dolbyInfo = detectDolby(
                        codecs: codecs,
                        supplemental: supplemental,
                        essential: essential
                    )

                    let resolved = ResolvedDashRepresentation(
                        id: representation.id,
                        bandwidth: representation.bandwidth ?? 0,
                        codecs: codecs,
                        mimeType: mimeType,
                        audioSamplingRate: sampleRate,
                        channels: channels,
                        isDolbyAtmos: dolbyInfo.isAtmos,
                        isDolbyDigitalPlus: dolbyInfo.isDigitalPlus,
                        isDolbyDigital: dolbyInfo.isDigital,
                        isDolbyAC4: dolbyInfo.isAC4,
                        isLossless: isLosslessCodec(codecs),
                        baseURL: repBase,
                        initializationSegment: initSegment,
                        mediaSegments: mediaSegments,
                        totalDurationSeconds: totalDuration
                    )
                    result.append(resolved)
                }
            }
        }

        return result
    }

    // MARK: - Rendition Selection

    /// Select the best rendition according to the preference order.
    static func selectRendition(
        from renditions: [ResolvedDashRepresentation],
        preference: DashRenditionPreference,
        maxSampleRate: Int?,
        maxBitDepth: Int?
    ) -> ResolvedDashRepresentation {
        // Filter by device route capabilities first. AC-4 renditions are
        // always excluded: AVFoundation ships no AC-4 decoder, so selecting
        // one would hand the renderer a stream it cannot play.
        let capable = renditions.filter { rendition in
            if rendition.isDolbyAC4 { return false }
            if let maxRate = maxSampleRate, let rate = rendition.audioSamplingRate, rate > maxRate {
                return false
            }
            return true
        }
        let candidates = capable.isEmpty ? renditions.filter { !$0.isDolbyAC4 } : capable
        // If every rendition is AC-4, fall back to the full list so the
        // caller can surface a meaningful error rather than crashing on an
        // empty array.
        let selectable = candidates.isEmpty ? renditions : candidates

        switch preference {
        case .atmosFirst:
            // 1. Atmos (JOC declared)
            if let atmos = selectable.first(where: { $0.isDolbyAtmos }) {
                return atmos
            }
            // 2. Lossless (highest sample rate)
            if let lossless = selectable.filter({ $0.isLossless })
                .sorted(by: { ($0.audioSamplingRate ?? 0) > ($1.audioSamplingRate ?? 0) })
                .first {
                return lossless
            }
            // 3. E-AC-3
            if let eac3 = selectable.first(where: { $0.isDolbyDigitalPlus }) {
                return eac3
            }
            // 4. AAC highest bandwidth
            return selectable.sorted(by: { $0.bandwidth > $1.bandwidth }).first ?? selectable[0]

        case .losslessFirst:
            if let lossless = selectable.filter({ $0.isLossless })
                .sorted(by: { ($0.audioSamplingRate ?? 0) > ($1.audioSamplingRate ?? 0) })
                .first {
                return lossless
            }
            if let atmos = selectable.first(where: { $0.isDolbyAtmos }) {
                return atmos
            }
            if let eac3 = selectable.first(where: { $0.isDolbyDigitalPlus }) {
                return eac3
            }
            return selectable.sorted(by: { $0.bandwidth > $1.bandwidth }).first ?? selectable[0]

        case .bandwidthFirst:
            return selectable.sorted(by: { $0.bandwidth > $1.bandwidth }).first ?? selectable[0]
        }
    }

    // MARK: - HLS Playlist Generation

    /// Generate the master playlist with EXT-X-STREAM-INF entries.
    static func generateMasterPlaylist(
        renditions: [ResolvedDashRepresentation],
        selected: ResolvedDashRepresentation
    ) -> String {
        var lines: [String] = []
        lines.append("#EXTM3U")
        lines.append("#EXT-X-VERSION:7")

        for rendition in renditions {
            var attrs: [String] = []
            attrs.append("BANDWIDTH=\(max(rendition.bandwidth, 1))")
            attrs.append("CODECS=\"\(rendition.hlsCodecs)\"")
            if rendition.channels != nil {
                attrs.append("CHANNELS=\"\(rendition.hlsChannels)\"")
            }
            let attrString = attrs.joined(separator: ",")
            lines.append("#EXT-X-STREAM-INF:\(attrString)")
            // The media playlist URI uses a custom scheme that the resource
            // loader delegate intercepts. The rendition ID is embedded so the
            // delegate can look up the correct media playlist.
            lines.append("dash-hls://media/\(rendition.id).m3u8")
        }

        return lines.joined(separator: "\n") + "\n"
    }

    /// Generate a media playlist for a single rendition.
    static func generateMediaPlaylist(
        rendition: ResolvedDashRepresentation,
        isStatic: Bool
    ) -> String {
        var lines: [String] = []
        lines.append("#EXTM3U")
        lines.append("#EXT-X-VERSION:7")
        lines.append("#EXT-X-TARGETDURATION:\(Int(ceil(maxSegmentDuration(rendition))))")
        lines.append("#EXT-X-MEDIA-SEQUENCE:1")
        lines.append("#EXT-X-PLAYLIST-TYPE:VOD")

        // Init segment via EXT-X-MAP
        if let initSegment = rendition.initializationSegment {
            var mapAttrs = "URI=\"\(initSegment.url.absoluteString)\""
            if let byteRange = initSegment.byteRange {
                mapAttrs += ",BYTERANGE=\"\(byteRange.hlsString)\""
            }
            lines.append("#EXT-X-MAP:\(mapAttrs)")
        }

        // Media segments
        for segment in rendition.mediaSegments {
            lines.append("#EXTINF:\(formatDuration(segment.durationSeconds)),")
            if let byteRange = segment.byteRange {
                lines.append("#EXT-X-BYTERANGE:\(byteRange.hlsString)")
            }
            lines.append(segment.url.absoluteString)
        }

        if isStatic {
            lines.append("#EXT-X-ENDLIST")
        }

        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: - Segment Resolution

    /// Resolve segment URLs from whichever segment information is present.
    /// Priority: SegmentTemplate > SegmentList > SegmentBase.
    private static func resolveSegments(
        segmentTemplate: DashSegmentTemplate?,
        segmentList: DashSegmentList?,
        segmentBase: DashSegmentBase?,
        baseURL: URL,
        representationID: String,
        bandwidth: Int,
        periodDuration: TimeInterval?
    ) -> (initSegment: DashSegment?, mediaSegments: [DashSegment], totalDuration: Double) {
        if let template = segmentTemplate {
            return resolveSegmentTemplate(
                template, baseURL: baseURL,
                representationID: representationID,
                bandwidth: bandwidth,
                periodDuration: periodDuration
            )
        }
        if let list = segmentList {
            return resolveSegmentList(list, baseURL: baseURL)
        }
        if let base = segmentBase {
            return resolveSegmentBase(base, baseURL: baseURL, periodDuration: periodDuration)
        }
        // No segment info — single file via BaseURL
        let segment = DashSegment(
            url: baseURL,
            durationSeconds: periodDuration ?? 0,
            byteRange: nil,
            isInitialization: false
        )
        return (nil, [segment], periodDuration ?? 0)
    }

    /// Resolve segments from a SegmentTemplate with optional SegmentTimeline.
    private static func resolveSegmentTemplate(
        _ template: DashSegmentTemplate,
        baseURL: URL,
        representationID: String,
        bandwidth: Int,
        periodDuration: TimeInterval?
    ) -> (initSegment: DashSegment?, mediaSegments: [DashSegment], totalDuration: Double) {
        let timescale = template.timescale ?? 1
        let startNumber = template.startNumber ?? 1

        // Init segment — $Time$ is the presentationTimeOffset (or 0)
        var initSegment: DashSegment?
        if let initTemplate = template.initialization {
            let initURL = substituteTemplate(
                initTemplate,
                representationID: representationID,
                bandwidth: bandwidth,
                number: startNumber,
                time: Int64(template.presentationTimeOffset ?? 0)
            )
            if let url = URL(string: initURL, relativeTo: baseURL)?.absoluteURL {
                initSegment = DashSegment(
                    url: url,
                    durationSeconds: 0,
                    byteRange: nil,
                    isInitialization: true
                )
            }
        }

        var mediaSegments: [DashSegment] = []
        var totalDuration: Double = 0

        if let timeline = template.timeline, !timeline.isEmpty {
            // SegmentTimeline-driven
            var currentTime: Double = timeline[0].t ?? 0
            var number = startNumber

            for entry in timeline {
                if let t = entry.t {
                    currentTime = t
                }
                let repeatCount = entry.r ?? 0
                let actualRepeat = entry.r == nil ? estimateRepeatCount(
                    entry: entry,
                    currentTime: currentTime,
                    timescale: timescale,
                    periodDuration: periodDuration
                ) : repeatCount

                for _ in 0...actualRepeat {
                    let segDuration = entry.d / timescale
                    if let mediaTemplate = template.media {
                        let segURL = substituteTemplate(
                            mediaTemplate,
                            representationID: representationID,
                            bandwidth: bandwidth,
                            number: number,
                            time: Int64(currentTime)
                        )
                        if let url = URL(string: segURL, relativeTo: baseURL)?.absoluteURL {
                            mediaSegments.append(DashSegment(
                                url: url,
                                durationSeconds: segDuration,
                                byteRange: nil,
                                isInitialization: false
                            ))
                        }
                    }
                    totalDuration += segDuration
                    currentTime += entry.d
                    number += 1
                }
            }
        } else if let duration = template.duration {
            // Constant-duration SegmentTemplate
            let segDuration = duration / timescale
            guard let periodDur = periodDuration, periodDur > 0 else {
                // Without a period duration we cannot enumerate segments
                return (initSegment, [], 0)
            }
            let segmentCount = Int(ceil(periodDur / segDuration))
            var number = startNumber
            let pto = template.presentationTimeOffset ?? 0

            for i in 0..<segmentCount {
                if let mediaTemplate = template.media {
                    // $Time$ without SegmentTimeline: the presentation time of
                    // segment N is (N - startNumber) * duration + PTO, all in
                    // timescale units.
                    let segmentTime = Int64((Double(number - startNumber) * duration) + pto)
                    let segURL = substituteTemplate(
                        mediaTemplate,
                        representationID: representationID,
                        bandwidth: bandwidth,
                        number: number,
                        time: segmentTime
                    )
                    if let url = URL(string: segURL, relativeTo: baseURL)?.absoluteURL {
                        // Last segment may be shorter
                        let remaining = periodDur - Double(i) * segDuration
                        let actualDuration = min(segDuration, remaining)
                        mediaSegments.append(DashSegment(
                            url: url,
                            durationSeconds: actualDuration,
                            byteRange: nil,
                            isInitialization: false
                        ))
                        totalDuration += actualDuration
                    }
                    number += 1
                }
            }
        } else if let mediaTemplate = template.media {
            // Single segment with $Number$ but no duration/timeline —
            // treat as one segment covering the whole period
            let segURL = substituteTemplate(
                mediaTemplate,
                representationID: representationID,
                bandwidth: bandwidth,
                number: startNumber,
                time: nil
            )
            if let url = URL(string: segURL, relativeTo: baseURL)?.absoluteURL {
                let dur = periodDuration ?? 0
                mediaSegments.append(DashSegment(
                    url: url,
                    durationSeconds: dur,
                    byteRange: nil,
                    isInitialization: false
                ))
                totalDuration = dur
            }
        }

        return (initSegment, mediaSegments, totalDuration)
    }

    /// Resolve segments from a SegmentList.
    private static func resolveSegmentList(
        _ list: DashSegmentList,
        baseURL: URL
    ) -> (initSegment: DashSegment?, mediaSegments: [DashSegment], totalDuration: Double) {
        var initSegment: DashSegment?
        if let initURL = list.initializationURL,
           let url = URL(string: initURL, relativeTo: baseURL)?.absoluteURL {
            initSegment = DashSegment(
                url: url,
                durationSeconds: 0,
                byteRange: nil,
                isInitialization: true
            )
        }

        let timescale = list.timescale ?? 1
        let segDuration = (list.duration ?? 0) / timescale
        var mediaSegments: [DashSegment] = []
        var totalDuration: Double = 0

        for segmentURL in list.segmentURLs {
            if let url = URL(string: segmentURL, relativeTo: baseURL)?.absoluteURL {
                mediaSegments.append(DashSegment(
                    url: url,
                    durationSeconds: segDuration,
                    byteRange: nil,
                    isInitialization: false
                ))
                totalDuration += segDuration
            }
        }

        return (initSegment, mediaSegments, totalDuration)
    }

    /// Resolve a SegmentBase single-file representation with optional byte ranges.
    private static func resolveSegmentBase(
        _ base: DashSegmentBase,
        baseURL: URL,
        periodDuration: TimeInterval?
    ) -> (initSegment: DashSegment?, mediaSegments: [DashSegment], totalDuration: Double) {
        var initSegment: DashSegment?
        if let initRange = base.initializationRange {
            if let byteRange = parseByteRange(initRange) {
                initSegment = DashSegment(
                    url: baseURL,
                    durationSeconds: 0,
                    byteRange: byteRange,
                    isInitialization: true
                )
            }
        }

        // The media segment is the same file, possibly with an index range
        var byteRange: DashByteRange?
        if let indexRange = base.indexRange {
            byteRange = parseByteRange(indexRange)
        }

        let segment = DashSegment(
            url: baseURL,
            durationSeconds: periodDuration ?? 0,
            byteRange: byteRange,
            isInitialization: false
        )
        return (initSegment, [segment], periodDuration ?? 0)
    }

    // MARK: - Template Substitution

    /// Substitute $RepresentationID$, $Bandwidth$, $Number$, $Time$ in a
    /// SegmentTemplate media/initialization string.
    static func substituteTemplate(
        _ template: String,
        representationID: String,
        bandwidth: Int,
        number: Int?,
        time: Int64?
    ) -> String {
        var result = template

        // $$ → $ (escape)
        result = result.replacingOccurrences(of: "$$", with: "\u{0}DOLLAR\u{0}")

        // $RepresentationID$
        result = result.replacingOccurrences(of: "$RepresentationID$", with: representationID)

        // $Bandwidth$
        result = result.replacingOccurrences(of: "$Bandwidth$", with: String(bandwidth))

        // $Number$ with optional format tag ($Number%05d$)
        if let number {
            result = substituteNumberFormat(result, value: number)
        }

        // $Time$ with optional format tag
        if let time {
            result = substituteTimeFormat(result, value: time)
        }

        // Restore escaped dollars
        result = result.replacingOccurrences(of: "\u{0}DOLLAR\u{0}", with: "$")

        return result
    }

    private static func substituteNumberFormat(_ string: String, value: Int) -> String {
        substituteFormattedTag(string, tag: "Number", value: value)
    }

    private static func substituteTimeFormat(_ string: String, value: Int64) -> String {
        substituteFormattedTag(string, tag: "Time", value: Int(value))
    }

    /// Substitute $<tag>$ or $<tag>%0Nd$ patterns with the formatted value.
    private static func substituteFormattedTag(_ string: String, tag: String, value: Int) -> String {
        let pattern = "\\$\(tag)(%0(\\d+)d)?\\$"
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return string.replacingOccurrences(of: "$\(tag)$", with: String(value))
        }
        var result = string
        while true {
            guard let match = regex.firstMatch(
                in: result,
                range: NSRange(result.startIndex..., in: result)
            ) else { break }

            let fullRange = match.range(at: 0)
            let widthRange = match.range(at: 2)

            let replacement: String
            if widthRange.location != NSNotFound,
               let swiftWidthRange = Range(widthRange, in: result) {
                let width = Int(result[swiftWidthRange]) ?? 0
                replacement = width > 0
                    ? String(format: "%0\(width)d", value)
                    : String(value)
            } else {
                replacement = String(value)
            }

            guard let swiftFullRange = Range(fullRange, in: result) else { break }
            result.replaceSubrange(swiftFullRange, with: replacement)
        }
        return result
    }

    // MARK: - BaseURL Resolution

    /// Resolve a list of BaseURLs against a parent URL. Returns the first
    /// successfully resolved URL, or the parent if the list is empty.
    static func resolveBaseURLs(_ baseURLs: [String], parent: URL) -> URL {
        guard let first = baseURLs.first else { return parent }
        return URL(string: first, relativeTo: parent)?.absoluteURL ?? parent
    }

    // MARK: - Dolby Detection

    /// Detect Dolby format from codecs and descriptor properties.
    ///
    /// CRITICAL: Plain ec-3/ac-3 WITHOUT JOC signalling must be labelled
    /// Dolby Digital (Plus), never Atmos. JOC (Joint Object Coding) is the
    /// metadata channel that carries Atmos spatial information inside an
    /// E-AC-3 stream. It is signalled via SupplementalProperty or
    /// EssentialProperty with schemeIdUri "urn:dolby:das:2018:complexity_index"
    /// or similar urn:dolby entries.
    static func detectDolby(
        codecs: String?,
        supplemental: [DashDescriptor],
        essential: [DashDescriptor]
    ) -> (isAtmos: Bool, isDigitalPlus: Bool, isDigital: Bool, isAC4: Bool) {
        let codecLower = codecs?.lowercased() ?? ""
        let allDescriptors = supplemental + essential

        // Check for JOC signalling in descriptors
        let hasJOC = allDescriptors.contains { desc in
            let uri = desc.schemeIdUri.lowercased()
            let value = desc.value?.lowercased() ?? ""
            // Dolby JOC complexity index or Atmos-specific signalling
            return uri.contains("dolby") && (
                uri.contains("joc") ||
                uri.contains("complexity") ||
                uri.contains("atmos") ||
                value.contains("joc") ||
                value.contains("atmos")
            )
        }

        // Check codec string for JOC variants
        let codecHasJOC = codecLower.contains("joc") || codecLower.contains("eac3-joc") || codecLower.contains("ec3-joc")

        let isAtmos = hasJOC || codecHasJOC

        // E-AC-3 / ec-3 detection
        let isEAC3 = codecLower.contains("ec-3") || codecLower.contains("eac3") || codecLower.contains("ec3")
        // AC-3 detection (but not as substring of ec-3 or ac-4)
        let isAC3 = !isEAC3 && !codecLower.contains("ac-4") && !codecLower.contains("ac4") &&
            (codecLower.contains("ac-3") || codecLower.contains("ac3"))
        // AC-4 detection — recognised but never labelled Atmos: AVFoundation
        // has no AC-4 decoder, so this rendition cannot be routed to the
        // Apple renderer and must not be claimed as playable.
        let isAC4 = codecLower.contains("ac-4") || codecLower.contains("ac4")

        return (
            isAtmos: isAtmos && isEAC3,
            isDigitalPlus: isEAC3 && !isAtmos,
            isDigital: isAC3,
            isAC4: isAC4
        )
    }

    // MARK: - Codec Classification

    static func isLosslessCodec(_ codecs: String?) -> Bool {
        guard let codecs else { return false }
        let lower = codecs.lowercased()
        return lower.contains("flac") || lower.contains("alac") ||
               lower.contains("wav") || lower.contains("aiff") ||
               lower.contains("ape") || lower.contains("wv") ||
               lower.contains("dsd") || lower.contains("dsf") ||
               lower.contains("dff") || lower.contains("pcm")
    }

    static func isAudioAdaptationSet(_ adaptationSet: DashAdaptationSet) -> Bool {
        if adaptationSet.contentType?.lowercased() == "audio" { return true }
        if adaptationSet.mimeType?.lowercased().hasPrefix("audio/") == true { return true }
        // Check if any representation has an audio mime type
        if adaptationSet.representations.contains(where: {
            $0.mimeType?.lowercased().hasPrefix("audio/") == true
        }) { return true }
        // Check codecs for known audio codec patterns
        if let codecs = adaptationSet.codecs?.lowercased() {
            if codecs.contains("mp4a") || codecs.contains("ec-3") ||
               codecs.contains("ac-3") || codecs.contains("ac-4") ||
               codecs.contains("ac4") || codecs.contains("flac") ||
               codecs.contains("opus") || codecs.contains("vorbis") {
                return true
            }
        }
        return false
    }

    // MARK: - Parsing Helpers

    private static func parseSampleRate(_ string: String?) -> Int? {
        guard let string else { return nil }
        // audioSamplingRate may be a single value or a space-separated list
        let first = string.split(separator: " ").first.map(String.init) ?? string
        return Int(first)
    }

    private static func parseChannelCount(_ config: DashAudioChannelConfiguration?) -> Int? {
        guard let config, let value = config.value else { return nil }
        // Value may be a simple number or a space-separated list of channel
        // counts (for multiple configurations)
        let first = value.split(separator: " ").first.map(String.init) ?? value
        return Int(first)
    }

    private static func parseByteRange(_ string: String) -> DashByteRange? {
        // Format: "lower-upper" or "lower-"
        let parts = string.split(separator: "-", maxSplits: 1)
        guard parts.count == 2,
              let lower = Int64(parts[0]) else { return nil }
        if parts[1].isEmpty {
            return DashByteRange(lowerBound: lower, upperBound: nil)
        }
        guard let upper = Int64(parts[1]) else { return nil }
        return DashByteRange(lowerBound: lower, upperBound: upper)
    }

    private static func estimateRepeatCount(
        entry: DashTimelineEntry,
        currentTime: Double,
        timescale: Double,
        periodDuration: TimeInterval?
    ) -> Int {
        // When r is not specified, repeat until the end of the period
        guard let periodDur = periodDuration else { return 0 }
        let remaining = (periodDur * timescale) - currentTime
        guard remaining > 0, entry.d > 0 else { return 0 }
        return max(0, Int(ceil(remaining / entry.d)) - 1)
    }

    private static func maxSegmentDuration(_ rendition: ResolvedDashRepresentation) -> Double {
        rendition.mediaSegments.map { $0.durationSeconds }.max() ?? 1
    }

    private static func formatDuration(_ seconds: Double) -> String {
        // HLS EXTINF durations are decimal seconds with up to 3 decimal places
        String(format: "%.3f", seconds)
    }

    // MARK: - DASH Detection

    /// Detect whether a URL or MIME type indicates a DASH manifest.
    ///
    /// Checks, in order:
    /// 1. File extension (.mpd)
    /// 2. MIME type (application/dash+xml)
    /// 3. Content sniffing (XML starting with <MPD)
    static func isDashManifest(url: URL?, mimeType: String?, contentPrefix: Data?) -> Bool {
        // 1. Extension check
        if let url, url.pathExtension.lowercased() == "mpd" {
            return true
        }

        // 2. MIME type check
        if let mimeType {
            let lower = mimeType.lowercased()
            if lower.contains("dash+xml") || lower.contains("application/dash") {
                return true
            }
        }

        // 3. Content sniff — look for <MPD in the first bytes
        if let contentPrefix,
           let prefixString = String(data: contentPrefix.prefix(512), encoding: .utf8) {
            let trimmed = prefixString.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("<MPD") || trimmed.contains("<MPD ") || trimmed.contains("<MPD>") {
                return true
            }
            // Also check after XML declaration
            if trimmed.hasPrefix("<?xml") {
                if let mpdRange = trimmed.range(of: "<MPD") {
                    // <MPD should appear within the first ~200 chars after xml decl
                    if mpdRange.lowerBound.utf16Offset(in: trimmed) < 200 {
                        return true
                    }
                }
            }
        }

        return false
    }
}


