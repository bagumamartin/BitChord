import Foundation

// MARK: - DASH MPD Parser
//
// A pure-Swift parser for MPEG-DASH Media Presentation Description (MPD)
// documents. No app dependencies — compiles standalone with `swiftc` so the
// parser and the HLS generator built on it can be unit-tested without an
// Xcode project. XML parsing uses FoundationXML's XMLParser (available on
// both iOS 18 and macOS 15).
//
// The parser extracts exactly what the DASH→HLS adapter needs:
//   - Period / AdaptationSet / Representation hierarchy
//   - SegmentTemplate ($Number$, $Time$, $RepresentationID$, $Bandwidth$
//     substitution + SegmentTimeline)
//   - SegmentList (explicit segment URLs)
//   - SegmentBase (single-file with optional byte ranges via sidx-less
//     BaseURL + indexRange)
//   - BaseURL resolution at every level (MPD → Period → AdaptationSet →
//     Representation)
//   - mediaPresentationDuration, startNumber, timescale
//   - audioSamplingRate, codecs, AudioChannelConfiguration
//   - SupplementalProperty / EssentialProperty for Dolby JOC detection
//     (urn:dolby:das:2018:complexity_index etc.)

/// A parsed DASH MPD document.
struct DashManifest: Sendable {
    let baseURLs: [String]
    let mediaPresentationDuration: TimeInterval?
    let minimumUpdatePeriod: TimeInterval?
    let type: String? // "static" or "dynamic"
    let periods: [DashPeriod]

    /// The MPD-level BaseURL resolved against the document's own URL.
    func resolvedBaseURL(documentURL: URL) -> URL? {
        guard let first = baseURLs.first else { return documentURL }
        return URL(string: first, relativeTo: documentURL)?.absoluteURL
    }
}

struct DashPeriod: Sendable {
    let id: String?
    let baseURLs: [String]
    let duration: TimeInterval?
    let start: TimeInterval?
    let adaptationSets: [DashAdaptationSet]
}

struct DashAdaptationSet: Sendable {
    let id: String?
    let baseURLs: [String]
    let contentType: String? // "audio", "video", "text"
    let mimeType: String?
    let codecs: String?
    let audioSamplingRate: String?
    let segmentTemplate: DashSegmentTemplate?
    let segmentList: DashSegmentList?
    let segmentBase: DashSegmentBase?
    let audioChannelConfiguration: DashAudioChannelConfiguration?
    let supplementalProperties: [DashDescriptor]
    let essentialProperties: [DashDescriptor]
    let representations: [DashRepresentation]
}

struct DashRepresentation: Sendable {
    let id: String
    let baseURLs: [String]
    let bandwidth: Int?
    let codecs: String?
    let mimeType: String?
    let audioSamplingRate: String?
    let width: Int?
    let height: Int?
    let segmentTemplate: DashSegmentTemplate?
    let segmentList: DashSegmentList?
    let segmentBase: DashSegmentBase?
    let audioChannelConfiguration: DashAudioChannelConfiguration?
    let supplementalProperties: [DashDescriptor]
    let essentialProperties: [DashDescriptor]
}

struct DashSegmentTemplate: Sendable {
    let media: String?
    let initialization: String?
    let timescale: Double?
    let duration: Double?
    let startNumber: Int?
    let presentationTimeOffset: Double?
    let timeline: [DashTimelineEntry]?
}

struct DashTimelineEntry: Sendable {
    let t: Double?
    let d: Double
    let r: Int? // repeat count; nil means "until end of period"
}

struct DashSegmentList: Sendable {
    let timescale: Double?
    let duration: Double?
    let startNumber: Int?
    let initializationURL: String?
    let segmentURLs: [String]
}

struct DashSegmentBase: Sendable {
    let timescale: Double?
    let presentationTimeOffset: Double?
    let indexRange: String?
    let indexRangeExact: Bool?
    let initializationRange: String?
}

struct DashAudioChannelConfiguration: Sendable {
    let schemeIdUri: String?
    let value: String?
}

struct DashDescriptor: Sendable {
    let schemeIdUri: String
    let value: String?
}

// MARK: - XML Parser Delegate

private final class MPDParserDelegate: NSObject, XMLParserDelegate {
    var manifest: DashManifest?
    private var parseError: Error?

    // Stack-based state tracking
    private var elementStack: [String] = []
    private var currentBaseURLs: [String] = []
    private var baseURLStack: [[String]] = []

    // MPD-level
    private var mpdBaseURLs: [String] = []
    private var mpdDuration: TimeInterval?
    private var mpdMinUpdatePeriod: TimeInterval?
    private var mpdType: String?

    // Period-level
    private var periods: [DashPeriod] = []
    private var currentPeriodID: String?
    private var currentPeriodDuration: TimeInterval?
    private var currentPeriodStart: TimeInterval?
    private var currentPeriodBaseURLs: [String] = []
    private var currentAdaptationSets: [DashAdaptationSet] = []

    // AdaptationSet-level
    private var currentAdaptationSetID: String?
    private var currentAdaptationSetBaseURLs: [String] = []
    private var currentContentType: String?
    private var currentMimeType: String?
    private var currentCodecs: String?
    private var currentAudioSamplingRate: String?
    private var currentSegmentTemplate: DashSegmentTemplate?
    private var currentSegmentList: DashSegmentList?
    private var currentSegmentBase: DashSegmentBase?
    private var currentAudioChannelConfig: DashAudioChannelConfiguration?
    private var currentSupplementalProperties: [DashDescriptor] = []
    private var currentEssentialProperties: [DashDescriptor] = []
    private var currentRepresentations: [DashRepresentation] = []

    // Representation-level
    private var currentRepID: String?
    private var currentRepBaseURLs: [String] = []
    private var currentRepBandwidth: Int?
    private var currentRepCodecs: String?
    private var currentRepMimeType: String?
    private var currentRepAudioSamplingRate: String?
    private var currentRepWidth: Int?
    private var currentRepHeight: Int?
    private var currentRepSegmentTemplate: DashSegmentTemplate?
    private var currentRepSegmentList: DashSegmentList?
    private var currentRepSegmentBase: DashSegmentBase?
    private var currentRepAudioChannelConfig: DashAudioChannelConfiguration?
    private var currentRepSupplementalProperties: [DashDescriptor] = []
    private var currentRepEssentialProperties: [DashDescriptor] = []

    // SegmentTemplate parsing state
    private var inSegmentTemplate = false
    private var templateMedia: String?
    private var templateInitialization: String?
    private var templateTimescale: Double?
    private var templateDuration: Double?
    private var templateStartNumber: Int?
    private var templatePresentationTimeOffset: Double?
    private var templateTimeline: [DashTimelineEntry] = []

    // SegmentTimeline parsing state
    private var inSegmentTimeline = false

    // SegmentList parsing state
    private var inSegmentList = false
    private var segmentListTimescale: Double?
    private var segmentListDuration: Double?
    private var segmentListStartNumber: Int?
    private var segmentListInitURL: String?
    private var segmentListURLs: [String] = []

    // SegmentBase parsing state
    private var inSegmentBase = false
    private var segmentBaseTimescale: Double?
    private var segmentBasePTO: Double?
    private var segmentBaseIndexRange: String?
    private var segmentBaseIndexRangeExact: Bool?
    private var segmentBaseInitRange: String?

    // BaseURL text capture
    private var capturingBaseURL = false
    private var baseURLText = ""

    // Current text capture for elements we read as text
    private var currentText = ""

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
        elementStack.append(elementName)
        currentText = ""

        // Push BaseURL context
        baseURLStack.append(currentBaseURLs)

        switch elementName {
        case "MPD":
            mpdType = attributeDict["type"]
            mpdDuration = parseISO8601Duration(attributeDict["mediaPresentationDuration"])
            mpdMinUpdatePeriod = parseISO8601Duration(attributeDict["minimumUpdatePeriod"])

        case "Period":
            currentPeriodID = attributeDict["id"]
            currentPeriodDuration = parseISO8601Duration(attributeDict["duration"])
            currentPeriodStart = parseISO8601Duration(attributeDict["start"])
            currentPeriodBaseURLs = []
            currentAdaptationSets = []

        case "AdaptationSet":
            currentAdaptationSetID = attributeDict["id"]
            currentAdaptationSetBaseURLs = []
            currentContentType = attributeDict["contentType"]
            currentMimeType = attributeDict["mimeType"]
            currentCodecs = attributeDict["codecs"]
            currentAudioSamplingRate = attributeDict["audioSamplingRate"]
            currentSegmentTemplate = parseSegmentTemplateAttributes(attributeDict)
            if currentSegmentTemplate != nil { inSegmentTemplate = true }
            currentSegmentList = nil
            currentSegmentBase = nil
            currentAudioChannelConfig = nil
            currentSupplementalProperties = []
            currentEssentialProperties = []
            currentRepresentations = []
            // Also check for segmentTemplate as child element (handled below)

        case "Representation":
            currentRepID = attributeDict["id"] ?? ""
            currentRepBaseURLs = []
            currentRepBandwidth = Int(attributeDict["bandwidth"] ?? "")
            currentRepCodecs = attributeDict["codecs"]
            currentRepMimeType = attributeDict["mimeType"]
            currentRepAudioSamplingRate = attributeDict["audioSamplingRate"]
            currentRepWidth = Int(attributeDict["width"] ?? "")
            currentRepHeight = Int(attributeDict["height"] ?? "")
            currentRepSegmentTemplate = parseSegmentTemplateAttributes(attributeDict)
            currentRepSegmentList = nil
            currentRepSegmentBase = nil
            currentRepAudioChannelConfig = nil
            currentRepSupplementalProperties = []
            currentRepEssentialProperties = []

        case "BaseURL":
            capturingBaseURL = true
            baseURLText = ""

        case "SegmentTemplate":
            inSegmentTemplate = true
            templateMedia = attributeDict["media"]
            templateInitialization = attributeDict["initialization"]
            templateTimescale = Double(attributeDict["timescale"] ?? "")
            templateDuration = Double(attributeDict["duration"] ?? "")
            templateStartNumber = Int(attributeDict["startNumber"] ?? "")
            templatePresentationTimeOffset = Double(attributeDict["presentationTimeOffset"] ?? "")
            templateTimeline = []
            // If we're inside a Representation, this is the rep-level template
            if elementStack.contains("Representation") {
                currentRepSegmentTemplate = DashSegmentTemplate(
                    media: templateMedia, initialization: templateInitialization,
                    timescale: templateTimescale, duration: templateDuration,
                    startNumber: templateStartNumber,
                    presentationTimeOffset: templatePresentationTimeOffset,
                    timeline: nil
                )
            } else if elementStack.contains("AdaptationSet") {
                currentSegmentTemplate = DashSegmentTemplate(
                    media: templateMedia, initialization: templateInitialization,
                    timescale: templateTimescale, duration: templateDuration,
                    startNumber: templateStartNumber,
                    presentationTimeOffset: templatePresentationTimeOffset,
                    timeline: nil
                )
            }

        case "SegmentTimeline":
            inSegmentTimeline = true

        case "S":
            if inSegmentTimeline {
                let t = Double(attributeDict["t"] ?? "")
                let d = Double(attributeDict["d"] ?? "") ?? 0
                let r = Int(attributeDict["r"] ?? "")
                templateTimeline.append(DashTimelineEntry(t: t, d: d, r: r))
            }

        case "SegmentList":
            inSegmentList = true
            segmentListTimescale = Double(attributeDict["timescale"] ?? "")
            segmentListDuration = Double(attributeDict["duration"] ?? "")
            segmentListStartNumber = Int(attributeDict["startNumber"] ?? "")
            segmentListURLs = []
            segmentListInitURL = nil

        case "Initialization":
            if inSegmentList {
                segmentListInitURL = attributeDict["sourceURL"]
            } else if inSegmentBase {
                // SegmentBase/Initialization uses @range for byte ranges
                segmentBaseInitRange = attributeDict["range"]
            }

        case "SegmentURL":
            if inSegmentList, let media = attributeDict["media"] {
                segmentListURLs.append(media)
            }

        case "SegmentBase":
            inSegmentBase = true
            segmentBaseTimescale = Double(attributeDict["timescale"] ?? "")
            segmentBasePTO = Double(attributeDict["presentationTimeOffset"] ?? "")
            segmentBaseIndexRange = attributeDict["indexRange"]
            segmentBaseInitRange = nil
            if let exact = attributeDict["indexRangeExact"] {
                segmentBaseIndexRangeExact = exact == "true"
            }

        case "AudioChannelConfiguration":
            let config = DashAudioChannelConfiguration(
                schemeIdUri: attributeDict["schemeIdUri"],
                value: attributeDict["value"]
            )
            if elementStack.contains("Representation") {
                currentRepAudioChannelConfig = config
            } else {
                currentAudioChannelConfig = config
            }

        case "SupplementalProperty":
            let desc = DashDescriptor(
                schemeIdUri: attributeDict["schemeIdUri"] ?? "",
                value: attributeDict["value"]
            )
            if elementStack.contains("Representation") {
                currentRepSupplementalProperties.append(desc)
            } else {
                currentSupplementalProperties.append(desc)
            }

        case "EssentialProperty":
            let desc = DashDescriptor(
                schemeIdUri: attributeDict["schemeIdUri"] ?? "",
                value: attributeDict["value"]
            )
            if elementStack.contains("Representation") {
                currentRepEssentialProperties.append(desc)
            } else {
                currentEssentialProperties.append(desc)
            }

        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if capturingBaseURL {
            baseURLText += string
        }
        currentText += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?) {
        defer {
            elementStack.removeLast()
            if let popped = baseURLStack.popLast() {
                currentBaseURLs = popped
            }
        }

        switch elementName {
        case "BaseURL":
            capturingBaseURL = false
            let trimmed = baseURLText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                // Determine which level this BaseURL belongs to
                if elementStack.contains("Representation") {
                    currentRepBaseURLs.append(trimmed)
                } else if elementStack.contains("AdaptationSet") {
                    currentAdaptationSetBaseURLs.append(trimmed)
                } else if elementStack.contains("Period") {
                    currentPeriodBaseURLs.append(trimmed)
                } else {
                    mpdBaseURLs.append(trimmed)
                }
            }

        case "SegmentTemplate":
            inSegmentTemplate = false
            let template = DashSegmentTemplate(
                media: templateMedia, initialization: templateInitialization,
                timescale: templateTimescale, duration: templateDuration,
                startNumber: templateStartNumber,
                presentationTimeOffset: templatePresentationTimeOffset,
                timeline: templateTimeline.isEmpty ? nil : templateTimeline
            )
            if elementStack.contains("Representation") {
                currentRepSegmentTemplate = template
            } else if elementStack.contains("AdaptationSet") {
                currentSegmentTemplate = template
            }

        case "SegmentTimeline":
            inSegmentTimeline = false

        case "SegmentList":
            inSegmentList = false
            let list = DashSegmentList(
                timescale: segmentListTimescale,
                duration: segmentListDuration,
                startNumber: segmentListStartNumber,
                initializationURL: segmentListInitURL,
                segmentURLs: segmentListURLs
            )
            if elementStack.contains("Representation") {
                currentRepSegmentList = list
            } else if elementStack.contains("AdaptationSet") {
                currentSegmentList = list
            }

        case "SegmentBase":
            inSegmentBase = false
            let base = DashSegmentBase(
                timescale: segmentBaseTimescale,
                presentationTimeOffset: segmentBasePTO,
                indexRange: segmentBaseIndexRange,
                indexRangeExact: segmentBaseIndexRangeExact,
                initializationRange: segmentBaseInitRange
            )
            if elementStack.contains("Representation") {
                currentRepSegmentBase = base
            } else if elementStack.contains("AdaptationSet") {
                currentSegmentBase = base
            }

        case "Representation":
            let rep = DashRepresentation(
                id: currentRepID ?? "",
                baseURLs: currentRepBaseURLs,
                bandwidth: currentRepBandwidth,
                codecs: currentRepCodecs,
                mimeType: currentRepMimeType,
                audioSamplingRate: currentRepAudioSamplingRate,
                width: currentRepWidth,
                height: currentRepHeight,
                segmentTemplate: currentRepSegmentTemplate,
                segmentList: currentRepSegmentList,
                segmentBase: currentRepSegmentBase,
                audioChannelConfiguration: currentRepAudioChannelConfig,
                supplementalProperties: currentRepSupplementalProperties,
                essentialProperties: currentRepEssentialProperties
            )
            currentRepresentations.append(rep)

        case "AdaptationSet":
            let adapt = DashAdaptationSet(
                id: currentAdaptationSetID,
                baseURLs: currentAdaptationSetBaseURLs,
                contentType: currentContentType,
                mimeType: currentMimeType,
                codecs: currentCodecs,
                audioSamplingRate: currentAudioSamplingRate,
                segmentTemplate: currentSegmentTemplate,
                segmentList: currentSegmentList,
                segmentBase: currentSegmentBase,
                audioChannelConfiguration: currentAudioChannelConfig,
                supplementalProperties: currentSupplementalProperties,
                essentialProperties: currentEssentialProperties,
                representations: currentRepresentations
            )
            currentAdaptationSets.append(adapt)

        case "Period":
            let period = DashPeriod(
                id: currentPeriodID,
                baseURLs: currentPeriodBaseURLs,
                duration: currentPeriodDuration,
                start: currentPeriodStart,
                adaptationSets: currentAdaptationSets
            )
            periods.append(period)

        case "MPD":
            manifest = DashManifest(
                baseURLs: mpdBaseURLs,
                mediaPresentationDuration: mpdDuration,
                minimumUpdatePeriod: mpdMinUpdatePeriod,
                type: mpdType,
                periods: periods
            )

        default:
            break
        }
    }

    func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
        self.parseError = parseError
    }

    // MARK: - Helpers

    private func parseSegmentTemplateAttributes(_ attrs: [String: String]) -> DashSegmentTemplate? {
        guard attrs["media"] != nil || attrs["initialization"] != nil else { return nil }
        return DashSegmentTemplate(
            media: attrs["media"],
            initialization: attrs["initialization"],
            timescale: Double(attrs["timescale"] ?? ""),
            duration: Double(attrs["duration"] ?? ""),
            startNumber: Int(attrs["startNumber"] ?? ""),
            presentationTimeOffset: Double(attrs["presentationTimeOffset"] ?? ""),
            timeline: nil
        )
    }

    /// Parse ISO 8601 duration (e.g. "PT1H30M15.5S") into TimeInterval.
    private func parseISO8601Duration(_ string: String?) -> TimeInterval? {
        guard let string, !string.isEmpty else { return nil }
        var remaining = string
        guard remaining.hasPrefix("P") else { return nil }
        remaining.removeFirst()

        var total: TimeInterval = 0
        var number = ""
        var inTime = false

        for char in remaining {
            if char == "T" {
                inTime = true
                continue
            }
            if char.isNumber || char == "." {
                number.append(char)
                continue
            }
            guard let value = Double(number) else { number = ""; continue }
            number = ""
            switch char {
            case "Y": total += value * 365.25 * 24 * 3600
            case "M": total += inTime ? value * 60 : value * 30 * 24 * 3600
            case "D": total += value * 24 * 3600
            case "H": total += value * 3600
            case "S": total += value
            default: break
            }
        }
        return total > 0 ? total : nil
    }
}

// MARK: - Public Parse Entry Point

extension DashManifest {
    /// Parse an MPD document from Data.
    static func parse(data: Data) throws -> DashManifest {
        let delegate = MPDParserDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse(), let manifest = delegate.manifest else {
            throw DashParseError.invalidXML("Failed to parse MPD document")
        }
        return manifest
    }

    /// Parse an MPD document from a String.
    static func parse(_ string: String) throws -> DashManifest {
        guard let data = string.data(using: .utf8) else {
            throw DashParseError.invalidXML("Could not encode MPD string as UTF-8")
        }
        return try parse(data: data)
    }
}

enum DashParseError: LocalizedError {
    case invalidXML(String)
    case noPeriods
    case noAudioAdaptationSet
    case noRepresentations

    var errorDescription: String? {
        switch self {
        case .invalidXML(let msg): "Invalid MPD XML: \(msg)"
        case .noPeriods: "MPD contains no Periods"
        case .noAudioAdaptationSet: "MPD contains no audio AdaptationSet"
        case .noRepresentations: "Audio AdaptationSet contains no Representations"
        }
    }
}

// MARK: - Resolved Segment Info

/// A single media segment with its resolved URL and optional byte range.
struct DashSegment: Sendable {
    let url: URL
    let durationSeconds: Double
    let byteRange: DashByteRange?
    let isInitialization: Bool
}

struct DashByteRange: Sendable {
    let lowerBound: Int64
    let upperBound: Int64? // nil means "to end of file"

    /// HLS EXT-X-BYTERANGE format: "length[@offset]"
    var hlsString: String {
        let length = (upperBound ?? -1) - lowerBound + 1
        if lowerBound > 0 {
            return "\(length)@\(lowerBound)"
        }
        return "\(length)"
    }
}

// MARK: - Resolved Representation

/// A Representation with all BaseURLs resolved and segment info computed.
struct ResolvedDashRepresentation: Sendable {
    let id: String
    let bandwidth: Int
    let codecs: String?
    let mimeType: String?
    let audioSamplingRate: Int?
    let channels: Int?
    let isDolbyAtmos: Bool // JOC declared
    let isDolbyDigitalPlus: Bool // ec-3 without JOC
    let isDolbyDigital: Bool // ac-3
    let isDolbyAC4: Bool // ac-4 — recognised, but no Apple decoder exists
    let isLossless: Bool // flac, alac, etc.
    let baseURL: URL
    let initializationSegment: DashSegment?
    let mediaSegments: [DashSegment]
    let totalDurationSeconds: Double

    /// Human-readable label for the source info UI.
    var displayLabel: String {
        if isDolbyAtmos { return "Dolby Atmos" }
        if isDolbyDigitalPlus { return "Dolby Digital Plus" }
        if isDolbyDigital { return "Dolby Digital" }
        if isDolbyAC4 { return "Dolby AC-4" }
        if isLossless {
            let rate = audioSamplingRate.map { "\($0 / 1000) kHz" } ?? ""
            return "Lossless \(rate)".trimmingCharacters(in: .whitespaces)
        }
        return codecs?.uppercased() ?? "Unknown"
    }

    /// HLS CODECS attribute value for the master playlist.
    var hlsCodecs: String {
        codecs ?? "mp4a.40.2"
    }

    /// HLS CHANNELS attribute value for the master playlist.
    var hlsChannels: String {
        guard let channels else { return "2" }
        // Map channel count to HLS channel spec
        switch channels {
        case 1: return "1"
        case 2: return "2"
        case 6: return "6"
        case 8: return "8"
        default: return "\(channels)"
        }
    }
}
