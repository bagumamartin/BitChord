import Foundation
import CryptoKit
import Observation
import AppleArchive
import CoreML
import os
import System

/// A compiled beat model and the digest of the archive it came from. The digest
/// joins the native analysis cache key, so the accelerator's grids never alias
/// the rten ones.
struct AutomixAccelerator: Sendable {
    let modelURL: URL
    let identity: String
}

private let automixModelLog = OSLog(
    subsystem: Bundle.main.bundleIdentifier ?? "com.bitchord.app",
    category: "Automix"
)

/// The three Automix model downloads.
///
/// All are *downloads*: 46.7 MB of ONNX graphs plus the Core ML archive in every
/// app bundle would be paid for by every listener, and Automix works without
/// them on the tempo and DSP fallbacks. The beat graph is what unlocks real
/// beat/downbeat grids; the vocals graph is optional and only decides how much
/// singing is in a moment. The Core ML archive is the same Beat This! checkpoint
/// compiled for the Neural Engine, so it accelerates the beat model rather than
/// replacing it — the ONNX graph stays required as the fallback and for short
/// tracks.
///
/// Every download is pinned to a revision and verified against a SHA-256 that
/// was read off the repository before it was written down here. A redirect to a
/// CDN is followed by the system, but the bytes are only ever trusted after the
/// hash is recomputed on this device, so neither a moved tag nor a truncated
/// transfer can put a bad graph in the analyzer.
///
/// Deliberately free of `BitChordShared` and SwiftUI:
/// `scripts/check-models.sh` compiles this file alone with the real network and
/// real hashing, and a file that can only be exercised from inside the app is a
/// file whose download logic is only ever tested by hand. Policy that belongs to
/// the app — whether a metered connection is acceptable, whether the sheet has
/// been dismissed — is passed in or handled by the call site.
@MainActor
@Observable
final class AutomixModelStore {

    // MARK: - Identity

    enum ModelID: String, Identifiable {
        case beat
        case beatCoreML
        case vocals
        case stems
        /// Fits lyric words to the singing. Offered in Lyrics settings.
        case lyrics

        var id: String { rawValue }

        /// The models the launch offer, the models sheet and automatic updates
        /// cover. Karaoke's stems graph is deliberately not among them: it is
        /// downloaded only when Karaoke is switched on, so adding it here
        /// would change what the other models do.
        ///
        /// Intel Macs have no Neural Engine, so the graph compiled for it is not
        /// offered there; the standard beat graph finds the same beats.
        static var allCases: [ModelID] {
            #if arch(x86_64) && os(macOS)
            [.beat, .vocals]
            #else
            [.beat, .beatCoreML, .vocals]
            #endif
        }

        /// Every model, including the on-demand stems graph. Used where the
        /// store reconciles or accounts for what is on disk.
        static var everyCase: [ModelID] { [.beat, .beatCoreML, .vocals, .stems, .lyrics] }
    }

    /// One pinned graph: where it comes from, how big it is, and what it must hash to.
    struct ModelSpec {
        let id: ModelID
        let fileName: String
        let displayName: String
        let detail: String
        let byteCount: Int64
        let sha256: String
        let url: URL

        var sizeText: String {
            ByteCountFormatter.string(fromByteCount: byteCount, countStyle: .file)
        }

        // Beat This! final0 (CPJKU, MIT). Dynamic int8 quantization of the
        // official final0 checkpoint (81,058,141 B, sha256 8c328b45…), converted
        // to zero-copy mmap-compatible .rten format via rten-convert. 20.25M
        // parameters, 21.7 MB.
        // Provenance: https://github.com/CPJKU/beat_this (final0 checkpoint).
        static let beat = ModelSpec(
            id: .beat,
            fileName: "beat_this.rten",
            displayName: String(localized: "Beat Detection"),
            detail: String(localized: "Lands transitions on the beat."),
            byteCount: 21_683_648,
            sha256: "e3a8e727849cb05228dfbe59994c6e947e4f818df5fec29d77fd57e66ccf237a",
            // The owner's release asset; the tag is the pin, not a branch.
            url: URL(string: "https://github.com/bagumamartin/BitChord/releases/download/model-rten-v1/beat_this.rten")!
        )

        // Core ML compilation of the same Beat This! final0 checkpoint (CPJKU,
        // MIT), shipped as an Apple Archive containing BeatThisFinal0.mlpackage.
        // The ONNX graph above stays required: it is the fallback, and short
        // tracks use it because the compiled model has a fixed 1500-frame input.
        static let beatCoreML = ModelSpec(
            id: .beatCoreML,
            fileName: "beat_this_final0_coreml.aar",
            displayName: String(localized: "Faster Beat Detection"),
            detail: String(localized: "Runs beat detection on the Neural Engine. Needs the beat model."),
            // v2: the same weights with attention computed in 150-row query
            // blocks, so the Neural Engine holds about 90 MB of working buffers
            // instead of about 460 MB. Same beats on every parity track.
            byteCount: 18_826_124,
            sha256: "cd00f20bd602f4d1532f0b683fe418f278affead3494f954032039d902b5b88f",
            // The owner's release asset; the tag is the pin, not a branch.
            url: URL(string: "https://github.com/bagumamartin/BitChord/releases/download/model-beat-this-final0-coreml-v2/beat_this_final0_coreml.aar")!
        )

        /// The compiled bundle this archive yields. Kept next to the archive so
        /// an OS update that invalidates it can be repaired from the verified
        /// bytes rather than a second download.
        static let coreMLCompiledName = "BeatThisFinal0.mlmodelc"
        static let coreMLPackageName = "BeatThisFinal0.mlpackage"

        // open-unmix umxhq (SigSep/Inria, MIT). The official vocals checkpoint
        // (vocals-b62c91ce.pth, Zenodo record 3370489) exported to ONNX with
        // dynamic int8 on MatMul/Gemm only (BiLSTMs stay float), then converted
        // to zero-copy mmap-compatible .rten format via rten-convert; 23.2 MB.
        // Contract: [1, 2, 2049, 960] magnitude spectrogram -> vocals magnitude.
        static let vocals = ModelSpec(
            id: .vocals,
            fileName: "vocals_umxhq_int8.rten",
            displayName: String(localized: "Vocal Detection"),
            detail: String(localized: "Keeps two singers from overlapping."),
            byteCount: 23_212_224,
            sha256: "4a61caa41aa8427be876333d928c57df1c9e4105b5a67beace8d2d866e00b504",
            // The owner's release asset; the tag is the pin, not a branch.
            url: URL(string: "https://github.com/bagumamartin/BitChord/releases/download/model-rten-v1/vocals_umxhq_int8.rten")!
        )

        // SCNet (MIT, github.com/starrytong/SCNet) as exported by
        // demixr/scnet-executorch v0.1.2, dynamic int8. Splits a ~7.8 s segment
        // into drums, bass, other and vocals for Karaoke. Downloaded only when
        // Karaoke is switched on, and removable like the other graphs.
        static let stems = ModelSpec(
            id: .stems,
            fileName: "model_stems_scnet_q8.onnx",
            displayName: String(localized: "Karaoke Stems"),
            detail: String(localized: "Splits a song into vocals, drums, bass and other."),
            byteCount: 26_844_182,
            sha256: "2b7ea1b451dc18a4c51d25ffbd4e4b3d4570bd9a1798425ba421f05b29abede5",
            url: URL(string: "https://github.com/bagumamartin/BitChord/releases/download/model-scnet-stems-v1/model_stems_scnet_q8.onnx")!
        )

        // Meta's Omnilingual ASR CTC 300M v2 (Apache-2.0), converted to
        // zero-copy mmap-compatible GGUF Q4_0 by scripts/lyrics-model/convert_gguf.py.
        // Scores how well each letter of a lyric fits each 20 ms of singing in
        // over 1,600 languages, running on Metal/CPU via ggml (~55 MiB peak
        // footprint, zero on-device compilation).
        static let lyrics = ModelSpec(
            id: .lyrics,
            fileName: "lyric_timing_q4_0.gguf",
            displayName: String(localized: "Word Timing Model"),
            detail: String(localized: "Works in most languages."),
            byteCount: 202_740_448,
            sha256: "42bfe528adfabb0917154352f3c0a23fb7e0dbc2cd2c4194f283f926b29daa38",
            url: URL(string: "https://github.com/bagumamartin/BitChord/releases/download/model-lyric-timing-v2/lyric_timing_q4_0.gguf")!
        )
        static let lyricsCompiledName = "LyricTiming.mlmodelc"
    }

    struct Record: Codable {
        var sha256: String
        var bytes: Int64
        var installedAt: Date
    }

    // MARK: - State

    enum Status: Equatable {
        case notInstalled
        /// A partial transfer on disk, with the byte count it reached.
        case paused(Int64)
        case downloading(Double)
        case verifying
        case installed
        /// The pinned graph is not installed, but the graph this store verified under
        /// the previous manifest is on disk as `.prev` and is what the analyser loads.
        /// The update is offered; the old graph stays in use until the new one verifies.
        case outdated
        /// Refused because the connection is metered and the caller did not allow it.
        case blockedByWifi
        case failed(String)

        var isBusy: Bool {
            switch self {
            case .downloading, .verifying: return true
            default: return false
            }
        }

        var isInstalled: Bool { self == .installed }
    }

    /// User-visible progress/completion for automatic background model updates
    /// triggered by ``updateOutdated()``.
    enum AutoUpdateNotice: Equatable {
        case updating(Int)
        case completed(Int64)
    }

    static let shared = AutomixModelStore()

    private(set) var status: [ModelID: Status] = [:]
    private(set) var autoUpdateNotice: AutoUpdateNotice?

    private var autoUpdatingIDs: Set<ModelID> = []
    private var autoUpdateFailed = false
    private var autoUpdateFreedBytes: Int64 = 0

    func clearAutoUpdateNotice() {
        autoUpdateNotice = nil
    }

    /// Fired on the main actor after any install or removal, so the app can reload
    /// the analyzer and let the player use what is now on disk.
    var onChanged: (() -> Void)?

    let directory: URL

    /// The manifest in use. Injectable so the download path can be exercised end to
    /// end against a fixture server — `scripts/check-models.sh` — rather than only
    /// against the real graph, which is 23.5 MB and somebody else's uptime.
    private let specs: [ModelID: ModelSpec]
    /// Turns a verified archive into a `.mlmodelc`. Injectable for the download
    /// checker, whose fixture archive is deliberately not a Core ML model.
    private let compileCoreML: @Sendable (URL, URL) -> Bool
    private var records: [String: Record] = [:]
    private var tasks: [ModelID: Task<Void, Never>] = [:]
    /// Models removed while a transfer was still winding down. A cancelled task still
    /// reaches its own catch block, and that catch must not report "paused" over the
    /// removal that caused it.
    private var discarded: Set<ModelID> = []
    /// One compile per destination. A caller that asks for a bundle already being
    /// built joins that task instead of unpacking and compiling the archive twice.
    private var compiles: [String: CompileJob] = [:]
    /// Bumped by ``remove(_:)``. A compile captures it and refuses to move its
    /// finished bundle into place once it has changed, so a removal that ran while
    /// the compiler was busy is not undone by the result.
    private var compileEpochs: [ModelID: Int] = [:]

    private struct CompileJob {
        let token: UUID
        let task: Task<CompileOutcome, Never>
    }

    private enum CompileOutcome {
        case installed
        case failed
        /// The model was removed while the compile ran; its bundle was discarded
        /// rather than moved back into the cleared directory.
        case discarded
    }

    init(
        directory: URL? = nil,
        specs: [ModelSpec]? = nil,
        compileCoreML: @escaping @Sendable (URL, URL) -> Bool = { archive, destination in
            AutomixModelStore.compileCoreMLArchive(from: archive, to: destination)
        }
    ) {
        self.directory = directory ?? Self.defaultDirectory
        self.specs = Dictionary(
            (specs ?? [ModelSpec.beat, .beatCoreML, .vocals, .stems, .lyrics]).map { ($0.id, $0) },
            uniquingKeysWith: { _, last in last }
        )
        self.compileCoreML = compileCoreML
        for id in ModelID.everyCase {
            status[id] = .notInstalled
        }
    }

    /// Application Support, not Caches: a 23.5 MB graph that the system may purge at
    /// any moment is a graph the listener downloads twice. Excluded from backup for
    /// the same reason — it is reproducible, and iCloud backup is not the place to
    /// put it.
    static var defaultDirectory: URL {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return root.appendingPathComponent("BitChord/Models", isDirectory: true)
    }

    /// One session per transfer, because a `URLSessionDataTask` takes its delegate
    /// from the session rather than from the task, and the delegate is what turns
    /// the response into writes on the part file. Two downloads at most, one session
    /// each, invalidated when the transfer ends.
    private static func makeSession(delegate: URLSessionDataDelegate) -> URLSession {
        let configuration = URLSessionConfiguration.default
        // A 23.5 MB fetch over a slow connection is minutes, not seconds; the default
        // per-request timeout would abandon it halfway and turn a slow download into
        // a failed one.
        configuration.timeoutIntervalForRequest = 120
        configuration.timeoutIntervalForResource = 60 * 60
        configuration.waitsForConnectivity = true
        // A cached 200 would answer a Range request with the whole file and silently
        // undo a resume, so nothing about this transfer may come from a cache.
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        return URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    // MARK: - Queries

    func spec(_ id: ModelID) -> ModelSpec {
        if let injected = specs[id] { return injected }
        switch id {
        case .beat: return .beat
        case .beatCoreML: return .beatCoreML
        case .vocals: return .vocals
        case .stems: return .stems
        case .lyrics: return .lyrics
        }
    }

    func status(of id: ModelID) -> Status { status[id] ?? .notInstalled }

    /// All pinned models are installed. The launch offer uses this meaning: a
    /// fallback is usable but still an update waiting to happen, so it keeps
    /// offering.
    var allInstalled: Bool { ModelID.allCases.allSatisfy { status(of: $0).isInstalled } }

    /// A graph the analyser can load — the pinned one, or the previous manifest's.
    var beatAvailable: Bool { status(of: .beat).isInstalled || isUsingPreviousGraph(.beat) }

    /// True when the pinned graph is missing but the previous manifest's verified
    /// graph is on disk and is what `analyzerPaths` returns.
    func isUsingPreviousGraph(_ id: ModelID) -> Bool {
        guard !status(of: id).isInstalled else { return false }
        let previous = directory.appendingPathComponent(previousName(for: spec(id)), isDirectory: false)
        return FileManager.default.fileExists(atPath: previous.path)
    }

    var anyBusy: Bool { ModelID.allCases.contains { status(of: $0).isBusy } }

    func bytesOnDisk(_ ids: [ModelID]) -> Int64 {
        ids.reduce(0) { total, id in
            var bytes = total + sizeOnDisk(of: spec(id).fileName) + sizeOnDisk(of: previousName(for: spec(id)))
            if id == .beatCoreML {
                bytes += sizeOnDisk(of: ModelSpec.coreMLCompiledName)
                bytes += sizeOnDisk(of: ModelSpec.coreMLCompiledName + ".prev")
            }
            if id == .lyrics { bytes += sizeOnDisk(of: ModelSpec.lyricsCompiledName) }
            return bytes
        }
    }

    func installedPath(_ id: ModelID) -> String? {
        guard status(of: id).isInstalled else { return nil }
        return fileURL(for: spec(id)).path
    }

    /// Where the analyzer should load from.
    ///
    /// Each entry is the downloaded copy, then the previous manifest's copy, then
    /// nothing. An empty string is what `configureAnalyzer` already means by
    /// "unload" — so a listener with no beat graph gets the tempo fallback, and
    /// one with no vocals graph gets the DSP vocal heuristic. The vocals graph is
    /// optional: the beat graph alone still plans transitions.
    ///
    /// A **previous** graph wins over the pinned name: when the manifest moves to
    /// a new model, the old file is kept as `.prev` and stays in use until the
    /// new download hashes correctly. Losing a working graph for the length of a
    /// download is worse than any transition it plans.
    var analyzerPaths: (beat: String, vocal: String) {
        (analyzerPath(for: .beat), analyzerPath(for: .vocals))
    }

    private func analyzerPath(for id: ModelID) -> String {
        if let downloaded = installedPath(id) { return downloaded }
        let previous = directory.appendingPathComponent(previousName(for: spec(id)), isDirectory: false)
        if FileManager.default.fileExists(atPath: previous.path) { return previous.path }
        return ""
    }

    /// The compiled Core ML model the planner may use, with the digest of the
    /// archive it came from. Nil until both the archive and its `.mlmodelc`
    /// exist; the ONNX beat graph is unaffected either way.
    var beatCoreML: AutomixAccelerator? {
        let spec = spec(.beatCoreML)
        if status(of: .beatCoreML).isInstalled,
           let model = compiledModelURL(previous: false) {
            return AutomixAccelerator(modelURL: model, identity: spec.sha256)
        }
        let previousArchive = directory.appendingPathComponent(previousName(for: spec), isDirectory: false)
        if FileManager.default.fileExists(atPath: previousArchive.path),
           let model = compiledModelURL(previous: true),
           let identity = records[previousName(for: spec)]?.sha256 {
            return AutomixAccelerator(modelURL: model, identity: identity)
        }
        return nil
    }

    // MARK: - Refresh

    /// Reconcile the directory with the manifest.
    ///
    /// A file whose size is right and whose sidecar record matches is trusted: the
    /// hash was checked when it was installed, and re-reading 23.5 MB on every launch
    /// to rediscover that is a launch cost with no answer behind it. A file with no
    /// record — copied in by hand, say — is hashed once and recorded, because the
    /// alternative is either trusting it blindly or deleting something the listener
    /// put there.
    func refresh() async {
        ensureDirectory()
        records = loadRecords()
        // The old 113 MB vocals download used a different graph and file name.
        // Removing its file, resume and fallback is the migration; it runs before
        // the reconcile so a launch after the update frees the space even when a
        // current graph is missing.
        var changed = removeLegacyVocals()

        for id in ModelID.everyCase where !status(of: id).isBusy {
            let spec = spec(id)
            let file = fileURL(for: spec)
            let part = partURL(for: spec)
            let fallback = directory.appendingPathComponent(previousName(for: spec), isDirectory: false)
            var hasPrevious = FileManager.default.fileExists(atPath: fallback.path)

            if id == .lyrics, !spec.fileName.hasSuffix(".gguf") {
                hasPrevious = FileManager.default.fileExists(atPath: lyricsCompiled.path)
                if hasPrevious, records[spec.fileName]?.sha256 == spec.sha256 {
                    status[id] = .installed
                    continue
                }
                // An archive in place was never compiled: it goes through the
                // same check and compile as one that has just arrived.
                if FileManager.default.fileExists(atPath: file.path) {
                    try? FileManager.default.removeItem(at: part)
                    try? FileManager.default.moveItem(at: file, to: part)
                }
            } else if id == .lyrics, FileManager.default.fileExists(atPath: lyricsCompiled.path) {
                // Legacy 236 MB Core ML bundle from v1: keep it usable while
                // the zero-copy GGUF downloads automatically, then remove it.
                hasPrevious = true
            }

            if FileManager.default.fileExists(atPath: file.path) {
                let size = sizeOnDisk(of: spec.fileName)
                if size == spec.byteCount, records[spec.fileName]?.sha256 == spec.sha256 {
                    // The new graph is in place; the fallback and any superseded
                    // filename from an older format are dead weight.
                    if hasPrevious {
                        try? FileManager.default.removeItem(at: fallback)
                        hasPrevious = false
                        changed = true
                    }
                    if removeSupersededFiles(for: spec) > 0 { changed = true }
                    if id == .beatCoreML { discardCoreMLPrevious() }
                    status[id] = .installed
                    continue
                }
                if size == spec.byteCount, hashMatches(file, spec: spec) {
                    records[spec.fileName] = Record(sha256: spec.sha256, bytes: spec.byteCount, installedAt: Date())
                    saveRecords()
                    if hasPrevious {
                        try? FileManager.default.removeItem(at: fallback)
                        hasPrevious = false
                    }
                    _ = removeSupersededFiles(for: spec)
                    if id == .beatCoreML { discardCoreMLPrevious() }
                    status[id] = .installed
                    changed = true
                    continue
                }
                // Not the current graph. If it is the graph this store verified
                // under the previous manifest, keep it as the fallback — the
                // analyser keeps working while the replacement downloads. An
                // unverified file (a hand copy, a truncated transfer) is still
                // removed: only "usable" and "absent" are safe.
                if let previous = records[spec.fileName],
                   previous.bytes == size,
                   hashMatches(file, sha256: previous.sha256) {
                    do {
                        // Whatever is already parked cannot be more recent than the
                        // graph that was just verified; the move replaces it.
                        try? FileManager.default.removeItem(at: fallback)
                        try FileManager.default.moveItem(at: file, to: fallback)
                        if id == .beatCoreML {
                            records[previousName(for: spec)] = records[spec.fileName]
                            moveCompiledModel(previous: true)
                        }
                        records[spec.fileName] = nil
                        saveRecords()
                        hasPrevious = true
                        changed = true
                    } catch {
                        // The verified old graph could not be parked. Leave it and
                        // its record alone; deleting a working graph because a rename
                        // failed is worse than retrying the move next launch.
                    }
                } else {
                    try? FileManager.default.removeItem(at: file)
                    records[spec.fileName] = nil
                    saveRecords()
                    changed = true
                }
            } else if !hasPrevious, migrateSupersededToFallback(for: spec, fallback: fallback) {
                hasPrevious = true
                changed = true
            }

            let partSize = sizeOnDisk(of: spec.fileName + ".part")
            if partSize > 0 {
                // A part that already carries the whole file is finished except for
                // the check; anything else is a resume point.
                if partSize == spec.byteCount {
                    status[id] = .verifying
                    let outcome = await installVerified(part: part, spec: spec)
                    status[id] = outcome
                    if case .installed = outcome { changed = true }
                } else if partSize > spec.byteCount {
                    try? FileManager.default.removeItem(at: part)
                    status[id] = hasPrevious ? .outdated : .notInstalled
                } else {
                    status[id] = .paused(partSize)
                }
            } else {
                status[id] = hasPrevious ? .outdated : .notInstalled
            }
        }

        if await reconcileCoreML() { changed = true }
        if changed { onChanged?() }
    }

    // MARK: - Core ML bundle

    private func compiledModelURL(previous: Bool) -> URL? {
        let url = compiledDestination(previous: previous)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    private func compiledDestination(previous: Bool) -> URL {
        directory.appendingPathComponent(
            ModelSpec.coreMLCompiledName + (previous ? ".prev" : ""),
            isDirectory: true
        )
    }

    /// Parks the compiled bundle next to the archive it came from.
    private func moveCompiledModel(previous: Bool) {
        let source = compiledDestination(previous: false)
        let destination = compiledDestination(previous: true)
        // The parked bundle is only ever the one for the archive just parked.
        // A stale compiled model from an older archive must not inherit the
        // new archive's digest, so the slot is cleared even when there is
        // nothing to move into it.
        try? FileManager.default.removeItem(at: destination)
        guard FileManager.default.fileExists(atPath: source.path) else { return }
        try? FileManager.default.moveItem(at: source, to: destination)
    }

    private func discardCoreMLPrevious() {
        let spec = spec(.beatCoreML)
        try? FileManager.default.removeItem(at: compiledDestination(previous: true))
        if records[previousName(for: spec)] != nil {
            records[previousName(for: spec)] = nil
            saveRecords()
        }
    }

    /// Bring the compiled bundle in line with what refresh found on disk.
    ///
    /// A `.mlmodelc` can disappear or be invalidated by an OS update while the
    /// verified archive is intact, so it is rebuilt from that archive rather
    /// than downloaded again. If that fails the archive stays, status reports
    /// the failure, and Automix uses rten.
    @discardableResult
    private func reconcileCoreML() async -> Bool {
        let spec = spec(.beatCoreML)
        var changed = false
        let previousArchive = directory.appendingPathComponent(previousName(for: spec), isDirectory: false)
        if FileManager.default.fileExists(atPath: previousArchive.path) {
            let name = previousName(for: spec)
            if records[name] == nil {
                let digest = Self.hash(of: previousArchive)
                if !digest.isEmpty {
                    records[name] = Record(sha256: digest, bytes: sizeOnDisk(of: name), installedAt: Date())
                    saveRecords()
                    changed = true
                }
            }
            if compiledModelURL(previous: true) == nil {
                // The pinned model may not be the one in use, so this compile only
                // decides whether the fallback is accelerated; restore whatever the
                // reconcile found instead of claiming an install. A status that is
                // already busy belongs to another compile and is left alone.
                let prior = status(of: .beatCoreML)
                let showingProgress = !prior.isBusy
                if showingProgress { status[.beatCoreML] = .verifying }
                let epoch = compileEpochs[.beatCoreML, default: 0]
                switch await compileCoreMLArchiveAsync(previousArchive, to: compiledDestination(previous: true)) {
                case .installed:
                    // A removal that landed just before this continuation owns the
                    // status now; restoring the old one would resurrect the model.
                    guard compileEpochs[.beatCoreML, default: 0] == epoch else { return changed }
                    if showingProgress { status[.beatCoreML] = prior }
                    changed = true
                case .failed:
                    guard compileEpochs[.beatCoreML, default: 0] == epoch else { return changed }
                    if showingProgress { status[.beatCoreML] = prior }
                case .discarded:
                    return changed
                }
            }
        }
        if status(of: .beatCoreML).isInstalled, compiledModelURL(previous: false) == nil {
            status[.beatCoreML] = .verifying
            let epoch = compileEpochs[.beatCoreML, default: 0]
            switch await compileCoreMLArchiveAsync(fileURL(for: spec), to: compiledDestination(previous: false)) {
            case .installed:
                guard compileEpochs[.beatCoreML, default: 0] == epoch else { return changed }
                status[.beatCoreML] = .installed
                changed = true
            case .failed:
                guard compileEpochs[.beatCoreML, default: 0] == epoch else { return changed }
                status[.beatCoreML] = .failed(String(localized: "The beat model downloaded but could not be prepared for Core ML."))
                return true
            case .discarded:
                return changed
            }
        }
        return changed
    }

    /// Rebuild the compiled model from the verified archive, once. Called when
    /// loading fails after an OS update invalidated the `.mlmodelc`; a second
    /// failure leaves Automix on rten.
    @discardableResult
    func recompileBeatCoreML() async -> AutomixAccelerator? {
        let spec = spec(.beatCoreML)
        if status(of: .beatCoreML).isInstalled {
            let destination = compiledDestination(previous: false)
            try? FileManager.default.removeItem(at: destination)
            status[.beatCoreML] = .verifying
            let epoch = compileEpochs[.beatCoreML, default: 0]
            switch await compileCoreMLArchiveAsync(fileURL(for: spec), to: destination) {
            case .installed:
                guard compileEpochs[.beatCoreML, default: 0] == epoch else { return nil }
                status[.beatCoreML] = .installed
                return AutomixAccelerator(modelURL: destination, identity: spec.sha256)
            case .failed:
                guard compileEpochs[.beatCoreML, default: 0] == epoch else { return nil }
                status[.beatCoreML] = .failed(String(localized: "The beat model could not be prepared for Core ML."))
                return nil
            case .discarded:
                return nil
            }
        }
        let previousArchive = directory.appendingPathComponent(previousName(for: spec), isDirectory: false)
        if FileManager.default.fileExists(atPath: previousArchive.path),
           let identity = records[previousName(for: spec)]?.sha256 {
            let destination = compiledDestination(previous: true)
            try? FileManager.default.removeItem(at: destination)
            let prior = status(of: .beatCoreML)
            let showingProgress = !prior.isBusy
            if showingProgress { status[.beatCoreML] = .verifying }
            let epoch = compileEpochs[.beatCoreML, default: 0]
            switch await compileCoreMLArchiveAsync(previousArchive, to: destination) {
            case .installed:
                guard compileEpochs[.beatCoreML, default: 0] == epoch else { return nil }
                if showingProgress { status[.beatCoreML] = prior }
                return AutomixAccelerator(modelURL: destination, identity: identity)
            case .failed:
                guard compileEpochs[.beatCoreML, default: 0] == epoch else { return nil }
                if showingProgress { status[.beatCoreML] = prior }
                return nil
            case .discarded:
                return nil
            }
        }
        return nil
    }

    /// Compile a verified archive for Core ML away from the main actor.
    ///
    /// Extraction and `MLModel.compileModel` take seconds on a phone; only the
    /// final rename happens back on the main actor. One job per destination: a
    /// caller that arrives mid-compile awaits the same task. The epoch check runs
    /// after the compile, so a ``remove(_:)`` that happened while it ran wins and
    /// the finished bundle is deleted instead of moved back into place.
    private func compileCoreMLArchiveAsync(
        _ archive: URL, to destination: URL, for id: ModelID = .beatCoreML
    ) async -> CompileOutcome {
        let key = destination.path
        if let running = compiles[key] { return await running.task.value }
        let token = UUID()
        let epoch = compileEpochs[id, default: 0]
        let compiler = compileCoreML
        let scratch = destination.deletingLastPathComponent()
            .appendingPathComponent(".compile-\(token.uuidString)", isDirectory: true)
        let task = Task { @MainActor () -> CompileOutcome in
            let compiled = await Task.detached(priority: .utility) {
                compiler(archive, scratch)
            }.value
            // Back on the main actor: the directory the bundle belongs in is only
            // touched after the compiler is done, so the rename is a quick one.
            guard compileEpochs[id, default: 0] == epoch else {
                try? FileManager.default.removeItem(at: scratch)
                return .discarded
            }
            guard compiled else {
                try? FileManager.default.removeItem(at: scratch)
                return .failed
            }
            do {
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.moveItem(at: scratch, to: destination)
                return .installed
            } catch {
                try? FileManager.default.removeItem(at: scratch)
                return .failed
            }
        }
        compiles[key] = CompileJob(token: token, task: task)
        let outcome = await task.value
        if compiles[key]?.token == token { compiles[key] = nil }
        return outcome
    }

    // MARK: - Download

    /// Fetches the replacement for every model the listener already installed
    /// whose pinned version has moved on.
    ///
    /// The listener chose these models; a new pin is a better build of the same
    /// thing (the Core ML beat model's v2 holds about 370 MB less on the Neural
    /// Engine), so waiting for a tap in Settings would keep most people on the
    /// old one indefinitely. The previous graph stays in use until the new one
    /// verifies, and the usual network rule applies: on a metered connection
    /// with Wi-Fi-only downloads on, nothing starts and the row still offers
    /// Update.
    func updateOutdated() {
        guard AutomixModelsPolicy.allowMetered else { return }
        let outdated = ModelID.everyCase.filter {
            switch status(of: $0) {
            case .outdated: return true
            // An update cut short by a quit or a dropped connection. A first
            // download that was paused stays with the listener.
            case .paused: return hasOlderGraph($0)
            default: return false
            }
        }
        guard !outdated.isEmpty else { return }
        autoUpdatingIDs.formUnion(outdated)
        autoUpdateFailed = false
        autoUpdateFreedBytes = 0
        autoUpdateNotice = .updating(autoUpdatingIDs.count)
        for id in outdated {
            start(id, allowMetered: true)
        }
    }

    /// Whether an earlier build of this model is installed and in use.
    private func hasOlderGraph(_ id: ModelID) -> Bool {
        if isUsingPreviousGraph(id) { return true }
        // Turning word timing off cancels its download, so it is not resumed
        // until it is wanted again.
        return id == .lyrics
            && LyricModelFile.wanted
            && FileManager.default.fileExists(atPath: lyricsCompiled.path)
    }

    /// Nobody is watching an automatic update to press Try Again, so a dropped
    /// connection is retried from the bytes already kept.
    private func retryAutoUpdate(_ id: ModelID, allowMetered: Bool) async {
        for delay in [5, 30, 120] {
            guard autoUpdatingIDs.contains(id), case .failed = status(of: id),
                  sizeOnDisk(of: spec(id).fileName + ".part") > 0 else { return }
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, AutomixModelsPolicy.allowMetered else { return }
            await download(id, allowMetered: allowMetered)
        }
    }

    private func finishAutoUpdate(_ id: ModelID) {
        guard autoUpdatingIDs.remove(id) != nil else { return }
        if !status(of: id).isInstalled { autoUpdateFailed = true }
        if autoUpdatingIDs.isEmpty {
            // "Updated" only when every model is; the rest resume next launch.
            autoUpdateNotice = autoUpdateFailed ? nil : .completed(autoUpdateFreedBytes)
            autoUpdateFailed = false
            autoUpdateFreedBytes = 0
        }
    }

    /// Download in the background, cancelable through ``cancel(_:)``.
    func start(_ id: ModelID, allowMetered: Bool) {
        guard !status(of: id).isBusy, !status(of: id).isInstalled else { return }
        if case .failed = status(of: id) {
            // Try Again, while an automatic retry is still waiting its turn.
            cancel(id)
        }
        guard tasks[id] == nil else { return }
        tasks[id] = Task { [weak self] in
            await self?.download(id, allowMetered: allowMetered)
            await self?.retryAutoUpdate(id, allowMetered: allowMetered)
            // A cancelled task may already have been replaced by a new one.
            if !Task.isCancelled { self?.tasks[id] = nil }
            self?.finishAutoUpdate(id)
        }
    }

    /// The download itself.
    ///
    /// Bytes are written to the part file as they arrive rather than assembled in a
    /// system temporary file, which is what makes a dropped connection resumable:
    /// the truncated transfer is the part file, and the next attempt asks for
    /// `bytes=<n>-` and carries on. Waiting for the whole body and only then writing
    /// it would mean a 23.5 MB download that fails at 23 MB starts over.
    func download(_ id: ModelID, allowMetered: Bool) async {
        let spec = spec(id)
        guard !status(of: id).isInstalled else { return }
        guard !status(of: id).isBusy else { return }
        // A new attempt supersedes an earlier removal, which may still have a task
        // winding down. Clearing here means the winding-down task's own catch cannot
        // resurrect it as "paused" over the removal's "not installed".
        discarded.remove(id)

        guard allowMetered else {
            status[id] = .blockedByWifi
            return
        }

        ensureDirectory()
        // A verified archive whose compilation failed leaves the download done:
        // retry the compile instead of transferring the archive again.
        if id == .beatCoreML, spec.byteCount > 0,
           sizeOnDisk(of: spec.fileName) == spec.byteCount,
           records[spec.fileName]?.sha256 == spec.sha256 {
            status[id] = .verifying
            let destination = compiledDestination(previous: false)
            try? FileManager.default.removeItem(at: destination)
            let epoch = compileEpochs[.beatCoreML, default: 0]
            switch await compileCoreMLArchiveAsync(fileURL(for: spec), to: destination) {
            case .installed:
                guard compileEpochs[.beatCoreML, default: 0] == epoch else { return }
                status[id] = .installed
                onChanged?()
            case .failed:
                guard compileEpochs[.beatCoreML, default: 0] == epoch else { return }
                status[id] = .failed(String(localized: "The beat model could not be prepared for Core ML."))
            case .discarded:
                return
            }
            return
        }
        let part = partURL(for: spec)
        var existing = sizeOnDisk(of: spec.fileName + ".part")

        if existing > spec.byteCount {
            try? FileManager.default.removeItem(at: part)
            existing = 0
        }
        if existing == spec.byteCount {
            status[id] = .verifying
            let outcome = await installVerified(part: part, spec: spec)
            guard !discarded.contains(id) else { return }
            status[id] = outcome
            if case .installed = outcome { onChanged?() }
            return
        }

        status[id] = .downloading(spec.byteCount > 0 ? Double(existing) / Double(spec.byteCount) : 0)

        var request = URLRequest(url: spec.url)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if existing > 0 {
            request.setValue("bytes=\(existing)-", forHTTPHeaderField: "Range")
        }

        let delegate = PartWriter(
            part: part,
            append: existing > 0,
            initial: existing,
            onProgress: { [weak self] reached in
                Task { @MainActor in self?.noteProgress(id, bytes: reached) }
            }
        )
        let session = Self.makeSession(delegate: delegate)
        defer { session.finishTasksAndInvalidate() }
        let task = session.dataTask(with: request)

        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    delegate.attach(continuation)
                    task.resume()
                }
            } onCancel: {
                task.cancel()
            }

            status[id] = .verifying
            let outcome = await installVerified(part: part, spec: spec)
            guard !discarded.contains(id) else { return }
            status[id] = outcome
            if case .installed = outcome { onChanged?() }
        } catch is CancellationError {
            guard !discarded.contains(id) else { return }
            let reached = sizeOnDisk(of: spec.fileName + ".part")
            status[id] = reached > 0 ? .paused(reached) : .notInstalled
        } catch let error as URLError where error.code == .cancelled {
            guard !discarded.contains(id) else { return }
            let reached = sizeOnDisk(of: spec.fileName + ".part")
            status[id] = reached > 0 ? .paused(reached) : .notInstalled
        } catch {
            guard !discarded.contains(id) else { return }
            let reached = sizeOnDisk(of: spec.fileName + ".part")
            status[id] = .failed(
                reached > 0
                    ? "\(error.localizedDescription) · \(Self.bytes(reached)) kept, try again to resume"
                    : error.localizedDescription
            )
        }
    }

    func cancel(_ id: ModelID) {
        tasks[id]?.cancel()
        tasks[id] = nil
    }

    func cancelAll() {
        for id in ModelID.everyCase { cancel(id) }
    }

    // MARK: - Manage

    /// Delete the installed graph (and any partial transfer) for one model.
    func remove(_ id: ModelID) {
        // Marked before cancelling: the task winding down must not write a status
        // over the removal once it notices, and `discarded` is what tells it so.
        discarded.insert(id)
        cancel(id)
        let spec = spec(id)
        try? FileManager.default.removeItem(at: fileURL(for: spec))
        try? FileManager.default.removeItem(at: partURL(for: spec))
        try? FileManager.default.removeItem(
            at: directory.appendingPathComponent(previousName(for: spec), isDirectory: false)
        )
        if id == .beatCoreML {
            // A compile still running was started from bytes the listener just
            // removed. Bump the epoch so its result is discarded, and drop the
            // in-flight entries so a later install compiles the new archive
            // instead of joining a job the removal has already invalidated.
            compileEpochs[id, default: 0] += 1
            compiles[compiledDestination(previous: false).path] = nil
            compiles[compiledDestination(previous: true).path] = nil
            try? FileManager.default.removeItem(at: compiledDestination(previous: false))
            try? FileManager.default.removeItem(at: compiledDestination(previous: true))
            records[previousName(for: spec)] = nil
        }
        if id == .lyrics {
            compileEpochs[id, default: 0] += 1
            compiles[lyricsCompiled.path] = nil
            try? FileManager.default.removeItem(at: lyricsCompiled)
        }
        records[spec.fileName] = nil
        saveRecords()
        status[id] = .notInstalled
        onChanged?()
    }

    /// Recompute the hash from disk. `false` means the file was not usable and has
    /// been removed, so nothing downstream should be pointed at it.
    @discardableResult
    func verify(_ id: ModelID) async -> Bool {
        let spec = spec(id)
        let file = fileURL(for: spec)
        if id == .lyrics, !spec.fileName.hasSuffix(".gguf") {
            // The archive is gone, so the check is whether the model opens.
            status[id] = .verifying
            let model = lyricsCompiled
            let opens = await Task.detached(priority: .utility) {
                let configuration = MLModelConfiguration()
                configuration.computeUnits = .cpuOnly
                return (try? MLModel(contentsOf: model, configuration: configuration)) != nil
            }.value
            if opens { status[id] = .installed; return true }
            remove(id)
            status[id] = .failed(String(localized: "The model was damaged and was removed."))
            return false
        }
        guard FileManager.default.fileExists(atPath: file.path) else {
            let hasPrevious = isUsingPreviousGraph(id)
            status[id] = hasPrevious ? .outdated : .notInstalled
            return hasPrevious
        }
        status[id] = .verifying
        if sizeOnDisk(of: spec.fileName) == spec.byteCount, hashMatches(file, spec: spec) {
            records[spec.fileName] = Record(sha256: spec.sha256, bytes: spec.byteCount, installedAt: Date())
            saveRecords()
            // The pinned graph is verified; a fallback, if any, is dead weight.
            try? FileManager.default.removeItem(
                at: directory.appendingPathComponent(previousName(for: spec), isDirectory: false)
            )
            records[previousName(for: spec)] = nil
            if id == .beatCoreML, compiledModelURL(previous: false) == nil {
                let epoch = compileEpochs[.beatCoreML, default: 0]
                switch await compileCoreMLArchiveAsync(file, to: compiledDestination(previous: false)) {
                case .installed:
                    guard compileEpochs[.beatCoreML, default: 0] == epoch else { return false }
                    try? FileManager.default.removeItem(at: compiledDestination(previous: true))
                case .failed:
                    guard compileEpochs[.beatCoreML, default: 0] == epoch else { return false }
                    status[id] = .failed(String(localized: "The beat model could not be prepared for Core ML."))
                    return false
                case .discarded:
                    return false
                }
            }
            status[id] = .installed
            return true
        }
        try? FileManager.default.removeItem(at: file)
        if id == .beatCoreML {
            try? FileManager.default.removeItem(at: compiledDestination(previous: false))
        }
        records[spec.fileName] = nil
        saveRecords()
        // A verified old graph is not "not usable"; the analyser can stay on it.
        if isUsingPreviousGraph(id) {
            status[id] = .outdated
            onChanged?()
            return true
        }
        status[id] = .failed(String(localized: "The downloaded file did not match its checksum and was removed."))
        onChanged?()
        return false
    }

    // MARK: - Progress

    fileprivate func noteProgress(_ id: ModelID, bytes: Int64) {
        guard status(of: id).isBusy else { return }
        let total = spec(id).byteCount
        guard total > 0 else { return }
        status[id] = .downloading(min(1, max(0, Double(bytes) / Double(total))))
    }

    // MARK: - Files

    private func fileURL(for spec: ModelSpec) -> URL {
        directory.appendingPathComponent(spec.fileName, isDirectory: false)
    }

    private func partURL(for spec: ModelSpec) -> URL {
        directory.appendingPathComponent(spec.fileName + ".part", isDirectory: false)
    }

    /// The graph this store used under a previous manifest; it stays in use until
    /// the current graph hashes correctly.
    private func previousName(for spec: ModelSpec) -> String {
        spec.fileName + ".prev"
    }

    /// The filename a model used under an earlier format (`.onnx` before the
    /// zero-copy `.rten` migration). Parked into `.prev` so Automix stays active
    /// while the replacement downloads, then removed once the new file verifies.
    private func supersededFileName(for spec: ModelSpec) -> String? {
        let legacy: String? = switch spec.id {
        case .beat: "beat_this.onnx"
        case .vocals: "vocals_umxhq_int8.onnx"
        case .lyrics: "lyric_timing.aar"
        default: nil
        }
        guard let legacy, legacy != spec.fileName else { return nil }
        return legacy
    }

    /// Parks a verified graph from an earlier filename into `fallback` so
    /// ``refresh()`` reports `.outdated` and ``updateOutdated()`` replaces it
    /// automatically without interrupting Automix.
    private func migrateSupersededToFallback(for spec: ModelSpec, fallback: URL) -> Bool {
        guard let oldName = supersededFileName(for: spec) else { return false }
        let oldURL = directory.appendingPathComponent(oldName, isDirectory: false)
        guard FileManager.default.fileExists(atPath: oldURL.path) else { return false }
        let size = sizeOnDisk(of: oldName)
        guard size > 0,
              let previous = records[oldName],
              previous.bytes == size,
              hashMatches(oldURL, sha256: previous.sha256)
        else {
            _ = removeSupersededFiles(for: spec)
            return false
        }
        do {
            try? FileManager.default.removeItem(at: fallback)
            try FileManager.default.moveItem(at: oldURL, to: fallback)
            for suffix in [".part", ".prev"] {
                let extra = directory.appendingPathComponent(oldName + suffix, isDirectory: false)
                try? FileManager.default.removeItem(at: extra)
                records[oldName + suffix] = nil
            }
            records[oldName] = nil
            saveRecords()
            return true
        } catch {
            return false
        }
    }

    /// Removes any leftover files from an earlier filename once the new file is
    /// installed, returning the bytes freed.
    private func removeSupersededFiles(for spec: ModelSpec) -> Int64 {
        var freed: Int64 = 0
        var changed = false
        if spec.id == .lyrics, spec.fileName.hasSuffix(".gguf") {
            let legacyBundle = lyricsCompiled
            if FileManager.default.fileExists(atPath: legacyBundle.path) {
                freed += sizeOnDisk(of: ModelSpec.lyricsCompiledName)
                try? FileManager.default.removeItem(at: legacyBundle)
                changed = true
            }
        }
        if let oldName = supersededFileName(for: spec) {
            for suffix in ["", ".part", ".prev"] {
                let name = oldName + suffix
                let url = directory.appendingPathComponent(name, isDirectory: false)
                if FileManager.default.fileExists(atPath: url.path) {
                    freed += sizeOnDisk(of: name)
                    try? FileManager.default.removeItem(at: url)
                    changed = true
                }
                if records[name] != nil {
                    records[name] = nil
                    changed = true
                }
            }
        }
        if changed { saveRecords() }
        return freed
    }

    /// The vocals graph this store used to download (113 MB, UMX-L). It is gone:
    /// the current graph is `vocals_umxhq_int8.rten`, so this suffix loop cannot
    /// touch it. The old download, its resume file, its fallback and its record
    /// are removed once, freeing the space.
    static let legacyVocalsFileName = "vocals_umxhq.onnx"

    @discardableResult
    private func removeLegacyVocals() -> Bool {
        var changed = false
        for suffix in ["", ".part", ".prev"] {
            let name = Self.legacyVocalsFileName + suffix
            let url = directory.appendingPathComponent(name, isDirectory: false)
            if FileManager.default.fileExists(atPath: url.path) {
                try? FileManager.default.removeItem(at: url)
                changed = true
            }
            if records[name] != nil {
                records[name] = nil
                changed = true
            }
        }
        if changed { saveRecords() }
        return changed
    }

    private func ensureDirectory() {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var url = directory
        try? url.setResourceValues(values)
    }

    private func sizeOnDisk(of name: String) -> Int64 {
        let url = directory.appendingPathComponent(name, isDirectory: false)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            return 0
        }
        if isDirectory.boolValue {
            // A compiled model is a directory of weights; its own metadata size
            // says nothing about what it occupies.
            guard let enumerator = FileManager.default.enumerator(
                at: url,
                includingPropertiesForKeys: [.fileSizeKey]
            ) else { return 0 }
            var total: Int64 = 0
            while let entry = enumerator.nextObject() as? URL {
                let size = (try? entry.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                total += Int64(size)
            }
            return total
        }
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// Move a verified part into place, record it, and report the resulting status.
    private func installVerified(part: URL, spec: ModelSpec) async -> Status {
        guard sizeOnDisk(of: spec.fileName + ".part") == spec.byteCount else {
            return .failed(String(localized: "The download was incomplete."))
        }
        // Off the main actor: the lyric model is hundreds of megabytes.
        let digest = await Task.detached(priority: .utility) { Self.hash(of: part) }.value
        guard digest == spec.sha256 else {
            try? FileManager.default.removeItem(at: part)
            return .failed(String(localized: "The downloaded file did not match its checksum and was removed."))
        }
        if spec.id == .lyrics, !spec.fileName.hasSuffix(".gguf") { return await installLyrics(part: part, spec: spec) }
        let destination = fileURL(for: spec)
        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                // One filesystem operation: the pinned name never disappears, so a
                // running analyser cannot look up a path that does not exist.
                _ = try FileManager.default.replaceItemAt(destination, withItemAt: part)
            } else {
                // The migration case: the old graph was parked as `.prev` during
                // refresh, so this is a plain rename on the same volume.
                try FileManager.default.moveItem(at: part, to: destination)
            }
        } catch {
            return .failed(error.localizedDescription)
        }
        // Only now is the fallback spent: the verified pinned graph is in place.
        let prevName = previousName(for: spec)
        var freed = sizeOnDisk(of: prevName)
        try? FileManager.default.removeItem(
            at: directory.appendingPathComponent(prevName, isDirectory: false)
        )
        records[prevName] = nil
        freed += removeSupersededFiles(for: spec)
        if spec.id == .beatCoreML {
            // The archive is verified, but the planner needs the compiled
            // bundle. Rebuild it here so an install is usable in this session.
            freed += sizeOnDisk(of: ModelSpec.coreMLCompiledName + ".prev")
            try? FileManager.default.removeItem(at: compiledDestination(previous: true))
            let epoch = compileEpochs[.beatCoreML, default: 0]
            switch await compileCoreMLArchiveAsync(destination, to: compiledDestination(previous: false)) {
            case .installed:
                guard compileEpochs[.beatCoreML, default: 0] == epoch else { return .notInstalled }
            case .discarded:
                // remove() already cleared the archive and its record; this
                // install must not put either back.
                return .notInstalled
            case .failed:
                guard compileEpochs[.beatCoreML, default: 0] == epoch else { return .notInstalled }
                records[spec.fileName] = Record(sha256: spec.sha256, bytes: spec.byteCount, installedAt: Date())
                saveRecords()
                return .failed(String(localized: "The beat model downloaded but could not be prepared for Core ML."))
            }
        }
        if autoUpdatingIDs.contains(spec.id) {
            autoUpdateFreedBytes += freed
        }
        records[spec.fileName] = Record(sha256: spec.sha256, bytes: spec.byteCount, installedAt: Date())
        saveRecords()
        return .installed
    }

    private var lyricsCompiled: URL {
        directory.appendingPathComponent(ModelSpec.lyricsCompiledName, isDirectory: true)
    }

    /// Compiles the verified archive and drops it: keeping both would double
    /// what the largest download here takes.
    private func installLyrics(part: URL, spec: ModelSpec) async -> Status {
        switch await compileCoreMLArchiveAsync(part, to: lyricsCompiled, for: .lyrics) {
        case .installed:
            try? FileManager.default.removeItem(at: part)
            records[spec.fileName] = Record(sha256: spec.sha256, bytes: spec.byteCount, installedAt: Date())
            saveRecords()
            return .installed
        case .discarded:
            return .notInstalled
        case .failed:
            return .failed(String(localized: "The model downloaded but could not be prepared for this device."))
        }
    }

    private func hashMatches(_ url: URL, spec: ModelSpec) -> Bool {
        hashMatches(url, sha256: spec.sha256)
    }

    private func hashMatches(_ url: URL, sha256 expected: String) -> Bool {
        Self.hash(of: url) == expected
    }

    nonisolated private static func hash(of url: URL) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try? handle.read(upToCount: 4 * 1024 * 1024), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Core ML compiler

    /// Extract the archive in a private directory, compile its package, and
    /// move the result into place. The archive itself stays: an OS update can
    /// invalidate the compiled model, and the verified bytes are the repair.
    nonisolated static func compileCoreMLArchive(from archive: URL, to destination: URL) -> Bool {
        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("bitchord-coreml-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: work) }
        do {
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            try extractAppleArchive(archive, into: work)
            guard let package = coreMLPackage(in: work) else {
                throw AutomixModelError.noModelInArchive
            }
            let compiled = try MLModel.compileModel(at: package)
            defer { try? FileManager.default.removeItem(at: compiled.deletingLastPathComponent()) }
            try moveIntoPlace(compiled, destination)
            return true
        } catch {
            os_log(.error, log: automixModelLog, "Automix Core ML: %{public}@", error.localizedDescription)
            return false
        }
    }

    /// `aa archive` compresses by default and the release asset may be plain;
    /// try the plain read first, then the compressed one from an empty
    /// directory so a partial attempt cannot leak into the retry.
    nonisolated static func extractAppleArchive(_ archive: URL, into directory: URL) throws {
        do {
            try extractArchive(archive, into: directory, compressed: false)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try extractArchive(archive, into: directory, compressed: true)
        }
    }

    nonisolated private static func extractArchive(
        _ archive: URL,
        into directory: URL,
        compressed: Bool
    ) throws {
        guard let bytes = ArchiveByteStream.fileStream(
            path: FilePath(archive.path),
            mode: .readOnly,
            options: [],
            permissions: FilePermissions(rawValue: 0o644)
        ) else {
            throw AutomixModelError.extractionFailed
        }
        defer { try? bytes.close() }

        let source: ArchiveByteStream
        if compressed {
            guard let decompressed = ArchiveByteStream.decompressionStream(readingFrom: bytes) else {
                throw AutomixModelError.extractionFailed
            }
            source = decompressed
        } else {
            source = bytes
        }
        defer { if compressed { try? source.close() } }

        guard let archiveStream = ArchiveStream.decodeStream(readingFrom: source) else {
            throw AutomixModelError.extractionFailed
        }
        defer { try? archiveStream.close() }
        guard let extractStream = ArchiveStream.extractStream(
            extractingTo: FilePath(directory.path),
            flags: [.ignoreOperationNotPermitted]
        ) else {
            throw AutomixModelError.extractionFailed
        }
        defer { try? extractStream.close() }
        _ = try ArchiveStream.process(readingFrom: archiveStream, writingTo: extractStream)
    }

    nonisolated private static func coreMLPackage(in directory: URL) -> URL? {
        let expected = directory.appendingPathComponent(ModelSpec.coreMLPackageName, isDirectory: true)
        if FileManager.default.fileExists(atPath: expected.path) { return expected }
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: nil
        ) else { return nil }
        while let entry = enumerator.nextObject() as? URL {
            if entry.pathExtension == "mlpackage" { return entry }
        }
        return nil
    }

    nonisolated private static func moveIntoPlace(_ source: URL, _ destination: URL) throws {
        if FileManager.default.fileExists(atPath: destination.path) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: source)
        } else {
            try FileManager.default.moveItem(at: source, to: destination)
        }
    }

    // MARK: - Sidecar

    private var recordsURL: URL {
        directory.appendingPathComponent("installed.json", isDirectory: false)
    }

    private func loadRecords() -> [String: Record] {
        guard let data = try? Data(contentsOf: recordsURL) else { return [:] }
        return (try? JSONDecoder().decode([String: Record].self, from: data)) ?? [:]
    }

    private func saveRecords() {
        guard let data = try? JSONEncoder().encode(records) else { return }
        try? data.write(to: recordsURL, options: .atomic)
    }

    // MARK: - Formatting

    static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }
}

enum AutomixModelError: LocalizedError {
    case badStatus(Int)
    case extractionFailed
    case noModelInArchive

    var errorDescription: String? {
        switch self {
        case .badStatus(let code):
            return String(localized: "The model server answered \(code). Try again in a moment.")
        case .extractionFailed:
            return String(localized: "The Core ML archive could not be opened.")
        case .noModelInArchive:
            return String(localized: "The Core ML archive did not contain a model.")
        }
    }
}

/// Writes a response body onto the part file as it arrives, and reports progress.
///
/// A `URLSessionDataDelegate` rather than `URLSession.download(for:)` for one
/// reason: the download API only hands over a file once the body is complete, so an
/// interrupted transfer leaves nothing behind to resume from. Here every chunk is on
/// disk the moment it is received, which is what makes "Try again" continue a
/// 23.5 MB download instead of restarting it.
///
/// The response decides the file's fate: `206` appends to what is already there, and
/// `200` — a server that ignored the range — means the bytes on disk are the wrong
/// bytes and the file starts again from zero.
private final class PartWriter: NSObject, URLSessionDataDelegate {
    private let part: URL
    private let append: Bool
    private let onProgress: (Int64) -> Void

    private let lock = NSLock()
    private var handle: FileHandle?
    private var opened = false
    private var written: Int64 = 0
    private var base: Int64
    private var continuation: CheckedContinuation<Void, Error>?
    private var finished: Result<Void, Error>?

    init(part: URL, append: Bool, initial: Int64, onProgress: @escaping (Int64) -> Void) {
        self.part = part
        self.append = append
        self.base = initial
        self.onProgress = onProgress
    }

    /// Hand the delegate the continuation the transfer will resolve. A delegate can
    /// finish before this is called — a refused request does exactly that — so the
    /// result is parked and delivered on attach rather than dropped.
    func attach(_ continuation: CheckedContinuation<Void, Error>) {
        lock.lock()
        if let finished {
            lock.unlock()
            continuation.resume(with: finished)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    private func finish(_ result: Result<Void, Error>) {
        lock.lock()
        if let continuation {
            self.continuation = nil
            lock.unlock()
            continuation.resume(with: result)
        } else if finished == nil {
            // Parked for a continuation that has not been attached yet. A second
            // result — the task's own completion after a cancelled 416 — is dropped
            // rather than replacing the first.
            finished = result
            lock.unlock()
        } else {
            lock.unlock()
        }
    }

    // MARK: URLSessionDataDelegate

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 || code == 206 || code == 416 else {
            completionHandler(.cancel)
            finish(.failure(AutomixModelError.badStatus(code)))
            return
        }

        lock.lock()
        if code == 416 {
            // Nothing more to send: whatever is on disk is what there is, and the
            // checksum is the only thing that gets to judge it.
            lock.unlock()
            completionHandler(.cancel)
            finish(.success(()))
            return
        }
        if code == 200 {
            // A full body where a range was asked for: start the file over.
            base = 0
            written = 0
            openHandle(truncate: true)
        } else {
            openHandle(truncate: !append)
        }
        lock.unlock()

        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        let target = handle
        written += Int64(data.count)
        let reached = base + written
        lock.unlock()

        guard let target else { return }
        do {
            try target.write(contentsOf: data)
        } catch {
            finish(.failure(error))
            return
        }
        onProgress(reached)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        closeHandle()
        if let error {
            finish(.failure(error))
        } else {
            finish(.success(()))
        }
    }

    /// Caller holds ``lock``.
    private func openHandle(truncate: Bool) {
        guard !opened else { return }
        opened = true
        if truncate {
            FileManager.default.createFile(atPath: part.path, contents: nil)
            base = 0
        }
        guard let file = try? FileHandle(forWritingTo: part) else { return }
        if !truncate {
            _ = try? file.seekToEnd()
        }
        handle = file
    }

    private func closeHandle() {
        lock.lock()
        let file = handle
        handle = nil
        lock.unlock()
        try? file?.close()
    }
}
