import Foundation

// MARK: - DASH→HLS Self-Check
//
// Standalone executable tests for the DASH MPD parser and HLS generator.
// These are pure-Swift tests with no app dependencies — they compile and run
// with `swiftc` directly, following the same pattern as the other
// AppleApp/tests/*.swift files.
//
// Run with:
//   swiftc AppleApp/Sources/PlaybackSession/DashManifest.swift \
//          AppleApp/Sources/PlaybackSession/DashToHLS.swift \
//          AppleApp/tests/DashToHLS/main.swift \
//          -o /tmp/dash-test && /tmp/dash-test && rm /tmp/dash-test

@main
enum DashToHLSTests {
    static func main() throws {
        try testSegmentTemplateWithTimeline()
        try testSegmentTemplateNumberWithStartNumber()
        try testSegmentTemplateConstantDuration()
        try testSegmentList()
        try testSegmentBaseSingleFile()
        try testSegmentBaseWithByteRanges()
        try testMultiLevelBaseURL()
        try testJOCDetectionVsPlainEC3()
        try testPlainAC3IsNotAtmos()
        try testAC4Recognition()
        try testAC4IsNotAtmos()
        try testAC4ExcludedFromRenditionSelection()
        try testRenditionSelectionAtmosFirst()
        try testRenditionSelectionLosslessFirst()
        try testHLSMasterPlaylistGeneration()
        try testHLSMediaPlaylistGeneration()
        try testTemplateSubstitution()
        try testTemplateSubstitutionWithFormat()
        try testTimeSubstitutionWithoutTimeline()
        try testISODurationParsing()
        try testDashDetection()
        print("All DASH→HLS tests passed")
    }

    // MARK: - SegmentTemplate + Timeline

    static func testSegmentTemplateWithTimeline() throws {
        let mpd = """
        <?xml version="1.0" encoding="UTF-8"?>
        <MPD xmlns="urn:mpeg:dash:schema:mpd:2011"
             type="static"
             mediaPresentationDuration="PT60S">
          <Period>
            <AdaptationSet contentType="audio" mimeType="audio/mp4" codecs="mp4a.40.2">
              <SegmentTemplate timescale="48000" media="seg-$Number$.m4s" initialization="init.mp4">
                <SegmentTimeline>
                  <S t="0" d="96000" r="2"/>
                  <S d="48000"/>
                </SegmentTimeline>
              </SegmentTemplate>
              <Representation id="audio-128" bandwidth="128000" audioSamplingRate="48000">
                <AudioChannelConfiguration schemeIdUri="urn:mpeg:dash:23003:3:audio_channel_configuration:2011" value="2"/>
              </Representation>
            </AdaptationSet>
          </Period>
        </MPD>
        """

        let manifest = try DashManifest.parse(mpd)
        try expect(manifest.periods.count == 1, "Should have 1 period")
        try expect(manifest.periods[0].adaptationSets.count == 1, "Should have 1 adaptation set")

        let adaptSet = manifest.periods[0].adaptationSets[0]
        try expect(adaptSet.representations.count == 1, "Should have 1 representation")
        try expect(adaptSet.segmentTemplate != nil, "Should have SegmentTemplate")
        try expect(adaptSet.segmentTemplate?.timeline?.count == 2, "Should have 2 timeline entries")

        let docURL = URL(string: "https://example.com/manifest.mpd")!
        let renditions = try DashToHLS.resolveRenditions(manifest: manifest, documentURL: docURL)
        try expect(renditions.count == 1, "Should resolve 1 rendition")

        let r = renditions[0]
        // Timeline: S t=0 d=96000 r=2 → 3 segments of 2s each (96000/48000)
        //            S d=48000 → 1 segment of 1s (48000/48000), r=nil estimates from period duration
        // Total from explicit entries: 3*2s + 1s = 7s, but r=nil on last S means
        // "repeat until period end" — period is 60s, so many more segments.
        // The first 3 segments are at t=0, 96000, 192000 (2s each)
        // Then the last S has d=48000 (1s), r=nil → repeats until 60s
        try expect(r.mediaSegments.count >= 4, "Should have at least 4 segments from timeline, got \(r.mediaSegments.count)")
        try expect(r.initializationSegment != nil, "Should have init segment")
        try expect(r.initializationSegment?.url.absoluteString.contains("init.mp4") == true, "Init URL should contain init.mp4")
        try expect(r.mediaSegments[0].url.absoluteString.contains("seg-1.m4s"), "First segment should be seg-1.m4s, got \(r.mediaSegments[0].url)")
    }

    // MARK: - $Number$ with startNumber

    static func testSegmentTemplateNumberWithStartNumber() throws {
        let mpd = """
        <?xml version="1.0" encoding="UTF-8"?>
        <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" mediaPresentationDuration="PT10S">
          <Period>
            <AdaptationSet contentType="audio" mimeType="audio/mp4" codecs="mp4a.40.2">
              <SegmentTemplate timescale="1" duration="2" startNumber="5"
                               media="chunk-$Number$.m4s" initialization="init-$Number$.mp4"/>
              <Representation id="a1" bandwidth="64000"/>
            </AdaptationSet>
          </Period>
        </MPD>
        """

        let manifest = try DashManifest.parse(mpd)
        let docURL = URL(string: "https://cdn.example.com/audio/manifest.mpd")!
        let renditions = try DashToHLS.resolveRenditions(manifest: manifest, documentURL: docURL)

        try expect(renditions.count == 1, "Should have 1 rendition")
        let r = renditions[0]

        // duration=2, timescale=1, period=10s → 5 segments, starting at number 5
        try expect(r.mediaSegments.count == 5, "Should have 5 segments, got \(r.mediaSegments.count)")
        try expect(r.mediaSegments[0].url.absoluteString.contains("chunk-5.m4s"), "First segment should be chunk-5.m4s, got \(r.mediaSegments[0].url)")
        try expect(r.mediaSegments[1].url.absoluteString.contains("chunk-6.m4s"), "Second segment should be chunk-6.m4s")
        try expect(r.mediaSegments[4].url.absoluteString.contains("chunk-9.m4s"), "Fifth segment should be chunk-9.m4s")
        try expect(r.initializationSegment?.url.absoluteString.contains("init-5.mp4") == true, "Init should be init-5.mp4")
    }

    // MARK: - SegmentTemplate constant duration

    static func testSegmentTemplateConstantDuration() throws {
        let mpd = """
        <?xml version="1.0" encoding="UTF-8"?>
        <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" mediaPresentationDuration="PT30S">
          <Period>
            <AdaptationSet contentType="audio" mimeType="audio/mp4" codecs="ec-3">
              <SegmentTemplate timescale="1000" duration="4000" media="seg-$Number$.m4s" initialization="init.mp4" startNumber="1"/>
              <Representation id="eac3" bandwidth="768000" audioSamplingRate="48000">
                <AudioChannelConfiguration schemeIdUri="urn:mpeg:dash:23003:3:audio_channel_configuration:2011" value="6"/>
              </Representation>
            </AdaptationSet>
          </Period>
        </MPD>
        """

        let manifest = try DashManifest.parse(mpd)
        let docURL = URL(string: "https://example.com/manifest.mpd")!
        let renditions = try DashToHLS.resolveRenditions(manifest: manifest, documentURL: docURL)

        let r = renditions[0]
        // duration=4000/1000=4s, period=30s → ceil(30/4) = 8 segments
        try expect(r.mediaSegments.count == 8, "Should have 8 segments (30s/4s), got \(r.mediaSegments.count)")
        try expect(abs(r.mediaSegments[0].durationSeconds - 4.0) < 0.01, "First segment should be 4s")
        // Last segment: 30 - 7*4 = 2s
        try expect(abs(r.mediaSegments[7].durationSeconds - 2.0) < 0.01, "Last segment should be 2s, got \(r.mediaSegments[7].durationSeconds)")
        try expect(r.channels == 6, "Should have 6 channels")
        try expect(r.isDolbyDigitalPlus, "ec-3 without JOC should be Digital Plus")
        try expect(!r.isDolbyAtmos, "ec-3 without JOC should NOT be Atmos")
    }

    // MARK: - SegmentList

    static func testSegmentList() throws {
        let mpd = """
        <?xml version="1.0" encoding="UTF-8"?>
        <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" mediaPresentationDuration="PT12S">
          <Period>
            <AdaptationSet contentType="audio" mimeType="audio/mp4" codecs="mp4a.40.2">
              <SegmentList timescale="1" duration="4">
                <Initialization sourceURL="init.mp4"/>
                <SegmentURL media="seg1.m4s"/>
                <SegmentURL media="seg2.m4s"/>
                <SegmentURL media="seg3.m4s"/>
              </SegmentList>
              <Representation id="aac" bandwidth="128000"/>
            </AdaptationSet>
          </Period>
        </MPD>
        """

        let manifest = try DashManifest.parse(mpd)
        let docURL = URL(string: "https://example.com/audio/manifest.mpd")!
        let renditions = try DashToHLS.resolveRenditions(manifest: manifest, documentURL: docURL)

        let r = renditions[0]
        try expect(r.mediaSegments.count == 3, "Should have 3 segments from SegmentList")
        try expect(r.mediaSegments[0].url.absoluteString == "https://example.com/audio/seg1.m4s", "First segment URL mismatch: \(r.mediaSegments[0].url)")
        try expect(r.mediaSegments[2].url.absoluteString == "https://example.com/audio/seg3.m4s", "Third segment URL mismatch")
        try expect(r.initializationSegment?.url.absoluteString == "https://example.com/audio/init.mp4", "Init URL mismatch")
        try expect(abs(r.mediaSegments[0].durationSeconds - 4.0) < 0.01, "Each segment should be 4s")
    }

    // MARK: - SegmentBase single file

    static func testSegmentBaseSingleFile() throws {
        let mpd = """
        <?xml version="1.0" encoding="UTF-8"?>
        <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" mediaPresentationDuration="PT180S">
          <Period>
            <AdaptationSet contentType="audio" mimeType="audio/mp4" codecs="flac">
              <Representation id="flac-24" bandwidth="1500000" audioSamplingRate="96000">
                <BaseURL>audio/flac-track.mp4</BaseURL>
                <SegmentBase indexRange="1000-5000"/>
              </Representation>
            </AdaptationSet>
          </Period>
        </MPD>
        """

        let manifest = try DashManifest.parse(mpd)
        let docURL = URL(string: "https://example.com/manifest.mpd")!
        let renditions = try DashToHLS.resolveRenditions(manifest: manifest, documentURL: docURL)

        let r = renditions[0]
        try expect(r.mediaSegments.count == 1, "SegmentBase should produce 1 segment")
        try expect(r.mediaSegments[0].url.absoluteString == "https://example.com/audio/flac-track.mp4", "Segment URL mismatch: \(r.mediaSegments[0].url)")
        try expect(r.mediaSegments[0].byteRange != nil, "Should have byte range from indexRange")
        try expect(r.mediaSegments[0].byteRange?.lowerBound == 1000, "Byte range lower bound should be 1000")
        try expect(r.mediaSegments[0].byteRange?.upperBound == 5000, "Byte range upper bound should be 5000")
        try expect(r.isLossless, "flac should be detected as lossless")
        try expect(r.audioSamplingRate == 96000, "Sample rate should be 96000")
    }

    // MARK: - SegmentBase with byte ranges

    static func testSegmentBaseWithByteRanges() throws {
        let mpd = """
        <?xml version="1.0" encoding="UTF-8"?>
        <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" mediaPresentationDuration="PT240S">
          <Period>
            <AdaptationSet contentType="audio" mimeType="audio/mp4" codecs="ec-3">
              <Representation id="atmos" bandwidth="768000">
                <BaseURL>dolby/atmos-track.mp4</BaseURL>
                <SegmentBase indexRange="500-2000" indexRangeExact="true">
                  <Initialization range="0-499"/>
                </SegmentBase>
                <SupplementalProperty schemeIdUri="urn:dolby:das:2018:complexity_index" value="16"/>
              </Representation>
            </AdaptationSet>
          </Period>
        </MPD>
        """

        let manifest = try DashManifest.parse(mpd)
        let docURL = URL(string: "https://example.com/manifest.mpd")!
        let renditions = try DashToHLS.resolveRenditions(manifest: manifest, documentURL: docURL)

        let r = renditions[0]
        try expect(r.isDolbyAtmos, "Should detect Atmos from JOC SupplementalProperty")
        try expect(r.initializationSegment != nil, "Should have init segment from Initialization range")
        try expect(r.initializationSegment?.byteRange?.lowerBound == 0, "Init range lower bound should be 0")
        try expect(r.initializationSegment?.byteRange?.upperBound == 499, "Init range upper bound should be 499")
    }

    // MARK: - Multi-level BaseURL

    static func testMultiLevelBaseURL() throws {
        let mpd = """
        <?xml version="1.0" encoding="UTF-8"?>
        <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" mediaPresentationDuration="PT60S">
          <BaseURL>https://cdn1.example.com/root/</BaseURL>
          <Period>
            <BaseURL>period1/</BaseURL>
            <AdaptationSet contentType="audio" mimeType="audio/mp4" codecs="mp4a.40.2">
              <BaseURL>audio/</BaseURL>
              <SegmentTemplate timescale="1" duration="10" media="seg-$Number$.m4s" initialization="init.mp4"/>
              <Representation id="a1" bandwidth="128000">
                <BaseURL>high/</BaseURL>
              </Representation>
              <Representation id="a2" bandwidth="64000"/>
            </AdaptationSet>
          </Period>
        </MPD>
        """

        let manifest = try DashManifest.parse(mpd)
        let docURL = URL(string: "https://origin.example.com/manifest.mpd")!
        let renditions = try DashToHLS.resolveRenditions(manifest: manifest, documentURL: docURL)

        try expect(renditions.count == 2, "Should have 2 renditions")

        // a1 has its own BaseURL: cdn1.example.com/root/ + period1/ + audio/ + high/
        let r1 = renditions.first { $0.id == "a1" }!
        try expect(
            r1.mediaSegments[0].url.absoluteString == "https://cdn1.example.com/root/period1/audio/high/seg-1.m4s",
            "a1 segment URL should include all BaseURL levels, got \(r1.mediaSegments[0].url)"
        )

        // a2 inherits AdaptationSet BaseURL: cdn1.example.com/root/ + period1/ + audio/
        let r2 = renditions.first { $0.id == "a2" }!
        try expect(
            r2.mediaSegments[0].url.absoluteString == "https://cdn1.example.com/root/period1/audio/seg-1.m4s",
            "a2 segment URL should skip Representation BaseURL, got \(r2.mediaSegments[0].url)"
        )
    }

    // MARK: - JOC Detection vs Plain ec-3

    static func testJOCDetectionVsPlainEC3() throws {
        // Plain ec-3 — NO JOC signalling
        let plainEC3 = """
        <?xml version="1.0" encoding="UTF-8"?>
        <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" mediaPresentationDuration="PT60S">
          <Period>
            <AdaptationSet contentType="audio" mimeType="audio/mp4" codecs="ec-3">
              <Representation id="ddp" bandwidth="768000" audioSamplingRate="48000">
                <BaseURL>ddp.mp4</BaseURL>
                <SegmentBase indexRange="0-1000"/>
                <AudioChannelConfiguration schemeIdUri="urn:mpeg:dash:23003:3:audio_channel_configuration:2011" value="6"/>
              </Representation>
            </AdaptationSet>
          </Period>
        </MPD>
        """

        let manifest1 = try DashManifest.parse(plainEC3)
        let docURL = URL(string: "https://example.com/manifest.mpd")!
        let renditions1 = try DashToHLS.resolveRenditions(manifest: manifest1, documentURL: docURL)

        try expect(renditions1[0].isDolbyDigitalPlus, "Plain ec-3 should be Dolby Digital Plus")
        try expect(!renditions1[0].isDolbyAtmos, "Plain ec-3 must NOT be labelled Atmos")
        try expect(renditions1[0].displayLabel == "Dolby Digital Plus", "Label should be 'Dolby Digital Plus', got '\(renditions1[0].displayLabel)'")

        // ec-3 WITH JOC signalling via SupplementalProperty
        let jocEC3 = """
        <?xml version="1.0" encoding="UTF-8"?>
        <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" mediaPresentationDuration="PT60S">
          <Period>
            <AdaptationSet contentType="audio" mimeType="audio/mp4" codecs="ec-3">
              <Representation id="atmos" bandwidth="768000" audioSamplingRate="48000">
                <BaseURL>atmos.mp4</BaseURL>
                <SegmentBase indexRange="0-1000"/>
                <SupplementalProperty schemeIdUri="urn:dolby:das:2018:complexity_index" value="16"/>
                <AudioChannelConfiguration schemeIdUri="urn:mpeg:dash:23003:3:audio_channel_configuration:2011" value="6"/>
              </Representation>
            </AdaptationSet>
          </Period>
        </MPD>
        """

        let manifest2 = try DashManifest.parse(jocEC3)
        let renditions2 = try DashToHLS.resolveRenditions(manifest: manifest2, documentURL: docURL)

        try expect(renditions2[0].isDolbyAtmos, "ec-3 with JOC property should be Atmos")
        try expect(!renditions2[0].isDolbyDigitalPlus, "Atmos should not also be labelled Digital Plus")
        try expect(renditions2[0].displayLabel == "Dolby Atmos", "Label should be 'Dolby Atmos'")

        // ec-3 WITH JOC via EssentialProperty
        let jocEssential = """
        <?xml version="1.0" encoding="UTF-8"?>
        <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" mediaPresentationDuration="PT60S">
          <Period>
            <AdaptationSet contentType="audio" mimeType="audio/mp4" codecs="ec-3">
              <Representation id="atmos2" bandwidth="768000">
                <BaseURL>atmos2.mp4</BaseURL>
                <SegmentBase indexRange="0-1000"/>
                <EssentialProperty schemeIdUri="urn:dolby:das:2018:complexity_index" value="16"/>
              </Representation>
            </AdaptationSet>
          </Period>
        </MPD>
        """

        let manifest3 = try DashManifest.parse(jocEssential)
        let renditions3 = try DashToHLS.resolveRenditions(manifest: manifest3, documentURL: docURL)

        try expect(renditions3[0].isDolbyAtmos, "ec-3 with JOC EssentialProperty should be Atmos")

        // Codec-level JOC signalling (eac3-joc in codecs attribute)
        let codecJOC = """
        <?xml version="1.0" encoding="UTF-8"?>
        <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" mediaPresentationDuration="PT60S">
          <Period>
            <AdaptationSet contentType="audio" mimeType="audio/mp4" codecs="eac3-joc">
              <Representation id="atmos3" bandwidth="768000">
                <BaseURL>atmos3.mp4</BaseURL>
                <SegmentBase indexRange="0-1000"/>
              </Representation>
            </AdaptationSet>
          </Period>
        </MPD>
        """

        let manifest4 = try DashManifest.parse(codecJOC)
        let renditions4 = try DashToHLS.resolveRenditions(manifest: manifest4, documentURL: docURL)

        try expect(renditions4[0].isDolbyAtmos, "eac3-joc codec string should be Atmos")
    }

    // MARK: - Plain ac-3 is not Atmos

    static func testPlainAC3IsNotAtmos() throws {
        let mpd = """
        <?xml version="1.0" encoding="UTF-8"?>
        <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" mediaPresentationDuration="PT60S">
          <Period>
            <AdaptationSet contentType="audio" mimeType="audio/mp4" codecs="ac-3">
              <Representation id="dd" bandwidth="448000" audioSamplingRate="48000">
                <BaseURL>dd.mp4</BaseURL>
                <SegmentBase indexRange="0-1000"/>
                <AudioChannelConfiguration schemeIdUri="urn:mpeg:dash:23003:3:audio_channel_configuration:2011" value="6"/>
              </Representation>
            </AdaptationSet>
          </Period>
        </MPD>
        """

        let manifest = try DashManifest.parse(mpd)
        let docURL = URL(string: "https://example.com/manifest.mpd")!
        let renditions = try DashToHLS.resolveRenditions(manifest: manifest, documentURL: docURL)

        try expect(renditions[0].isDolbyDigital, "ac-3 should be Dolby Digital")
        try expect(!renditions[0].isDolbyDigitalPlus, "ac-3 should NOT be Digital Plus")
        try expect(!renditions[0].isDolbyAtmos, "ac-3 must NOT be Atmos")
        try expect(renditions[0].displayLabel == "Dolby Digital", "Label should be 'Dolby Digital'")
    }

    // MARK: - AC-4 Recognition

    /// AC-4 must be recognised as a distinct Dolby codec — labelled "Dolby
    /// AC-4" — but never as Atmos and never as a playable rendition.
    static func testAC4Recognition() throws {
        let mpd = """
        <?xml version="1.0" encoding="UTF-8"?>
        <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" mediaPresentationDuration="PT60S">
          <Period>
            <AdaptationSet contentType="audio" mimeType="audio/mp4" codecs="ac-4">
              <Representation id="ac4" bandwidth="256000" audioSamplingRate="48000">
                <BaseURL>ac4.mp4</BaseURL>
                <SegmentBase indexRange="0-1000"/>
                <AudioChannelConfiguration schemeIdUri="urn:mpeg:dash:23003:3:audio_channel_configuration:2011" value="2"/>
              </Representation>
            </AdaptationSet>
          </Period>
        </MPD>
        """

        let manifest = try DashManifest.parse(mpd)
        let docURL = URL(string: "https://example.com/manifest.mpd")!
        let renditions = try DashToHLS.resolveRenditions(manifest: manifest, documentURL: docURL)

        try expect(renditions.count == 1, "Should have 1 rendition")
        try expect(renditions[0].isDolbyAC4, "ac-4 should be detected as AC-4")
        try expect(!renditions[0].isDolbyAtmos, "ac-4 must NOT be labelled Atmos")
        try expect(!renditions[0].isDolbyDigitalPlus, "ac-4 must NOT be labelled Digital Plus")
        try expect(!renditions[0].isDolbyDigital, "ac-4 must NOT be labelled Digital (ac-3)")
        try expect(renditions[0].displayLabel == "Dolby AC-4", "Label should be 'Dolby AC-4', got '\(renditions[0].displayLabel)'")

        // Also test the "ac4" variant without hyphen
        let mpdNoHyphen = """
        <?xml version="1.0" encoding="UTF-8"?>
        <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" mediaPresentationDuration="PT60S">
          <Period>
            <AdaptationSet contentType="audio" mimeType="audio/mp4" codecs="ac4">
              <Representation id="ac4b" bandwidth="256000">
                <BaseURL>ac4b.mp4</BaseURL>
                <SegmentBase indexRange="0-1000"/>
              </Representation>
            </AdaptationSet>
          </Period>
        </MPD>
        """

        let manifest2 = try DashManifest.parse(mpdNoHyphen)
        let renditions2 = try DashToHLS.resolveRenditions(manifest: manifest2, documentURL: docURL)
        try expect(renditions2[0].isDolbyAC4, "ac4 (no hyphen) should also be detected as AC-4")
    }

    /// AC-4 must never be labelled Atmos, even when Dolby descriptors are
    /// present — AVFoundation has no AC-4 decoder and Atmos over AC-4 cannot
    /// be honoured.
    static func testAC4IsNotAtmos() throws {
        let mpd = """
        <?xml version="1.0" encoding="UTF-8"?>
        <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" mediaPresentationDuration="PT60S">
          <Period>
            <AdaptationSet contentType="audio" mimeType="audio/mp4" codecs="ac-4">
              <Representation id="ac4-atmos" bandwidth="256000">
                <BaseURL>ac4-atmos.mp4</BaseURL>
                <SegmentBase indexRange="0-1000"/>
                <SupplementalProperty schemeIdUri="urn:dolby:das:2018:complexity_index" value="16"/>
              </Representation>
            </AdaptationSet>
          </Period>
        </MPD>
        """

        let manifest = try DashManifest.parse(mpd)
        let docURL = URL(string: "https://example.com/manifest.mpd")!
        let renditions = try DashToHLS.resolveRenditions(manifest: manifest, documentURL: docURL)

        try expect(renditions[0].isDolbyAC4, "Should still be detected as AC-4")
        try expect(!renditions[0].isDolbyAtmos, "AC-4 with Dolby descriptors must NOT be labelled Atmos — no decoder exists")
    }

    /// AC-4 renditions must be excluded from selection so the renderer never
    /// receives a stream it cannot decode. When a playable alternative exists
    /// it wins; when AC-4 is the only option the selection falls back so the
    /// caller can surface an error.
    static func testAC4ExcludedFromRenditionSelection() throws {
        let mpd = """
        <?xml version="1.0" encoding="UTF-8"?>
        <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" mediaPresentationDuration="PT60S">
          <Period>
            <AdaptationSet contentType="audio" mimeType="audio/mp4">
              <Representation id="ac4" bandwidth="256000" codecs="ac-4">
                <BaseURL>ac4.mp4</BaseURL><SegmentBase indexRange="0-100"/>
              </Representation>
              <Representation id="aac" bandwidth="128000" codecs="mp4a.40.2">
                <BaseURL>aac.mp4</BaseURL><SegmentBase indexRange="0-100"/>
              </Representation>
              <Representation id="eac3" bandwidth="768000" codecs="ec-3">
                <BaseURL>eac3.mp4</BaseURL><SegmentBase indexRange="0-100"/>
              </Representation>
            </AdaptationSet>
          </Period>
        </MPD>
        """

        let manifest = try DashManifest.parse(mpd)
        let docURL = URL(string: "https://example.com/manifest.mpd")!

        // atmosFirst: AC-4 must not win even though it appears first
        let resultAtmos = try DashToHLS.convert(manifest: manifest, documentURL: docURL, preference: .atmosFirst)
        try expect(!resultAtmos.selectedRendition.isDolbyAC4, "atmosFirst must not select AC-4")
        try expect(resultAtmos.selectedRendition.id == "eac3", "atmosFirst should select ec-3 over AC-4, got \(resultAtmos.selectedRendition.id)")

        // bandwidthFirst: AC-4 has lower bandwidth than ec-3 here, but even
        // if it had the highest bandwidth it must still be excluded.
        let resultBW = try DashToHLS.convert(manifest: manifest, documentURL: docURL, preference: .bandwidthFirst)
        try expect(!resultBW.selectedRendition.isDolbyAC4, "bandwidthFirst must not select AC-4")

        // When AC-4 is the ONLY rendition, selection still returns something
        // (so the caller can throw a clear error) but it is flagged as AC-4.
        let onlyAC4 = """
        <?xml version="1.0" encoding="UTF-8"?>
        <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" mediaPresentationDuration="PT60S">
          <Period>
            <AdaptationSet contentType="audio" mimeType="audio/mp4" codecs="ac-4">
              <Representation id="ac4-only" bandwidth="256000">
                <BaseURL>ac4.mp4</BaseURL><SegmentBase indexRange="0-100"/>
              </Representation>
            </AdaptationSet>
          </Period>
        </MPD>
        """
        let manifestOnly = try DashManifest.parse(onlyAC4)
        let resultOnly = try DashToHLS.convert(manifest: manifestOnly, documentURL: docURL)
        try expect(resultOnly.selectedRendition.isDolbyAC4, "When AC-4 is the only rendition it is returned so the caller can reject it")
    }

    // MARK: - Rendition Selection

    static func testRenditionSelectionAtmosFirst() throws {
        let mpd = """
        <?xml version="1.0" encoding="UTF-8"?>
        <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" mediaPresentationDuration="PT60S">
          <Period>
            <AdaptationSet contentType="audio" mimeType="audio/mp4">
              <Representation id="aac" bandwidth="128000" codecs="mp4a.40.2">
                <BaseURL>aac.mp4</BaseURL><SegmentBase indexRange="0-100"/>
              </Representation>
              <Representation id="flac" bandwidth="1500000" codecs="flac" audioSamplingRate="96000">
                <BaseURL>flac.mp4</BaseURL><SegmentBase indexRange="0-100"/>
              </Representation>
              <Representation id="ddp" bandwidth="768000" codecs="ec-3">
                <BaseURL>ddp.mp4</BaseURL><SegmentBase indexRange="0-100"/>
              </Representation>
              <Representation id="atmos" bandwidth="768000" codecs="ec-3">
                <BaseURL>atmos.mp4</BaseURL><SegmentBase indexRange="0-100"/>
                <SupplementalProperty schemeIdUri="urn:dolby:das:2018:complexity_index" value="16"/>
              </Representation>
            </AdaptationSet>
          </Period>
        </MPD>
        """

        let manifest = try DashManifest.parse(mpd)
        let docURL = URL(string: "https://example.com/manifest.mpd")!
        let result = try DashToHLS.convert(
            manifest: manifest,
            documentURL: docURL,
            preference: .atmosFirst
        )

        try expect(result.selectedRendition.isDolbyAtmos, "atmosFirst should select the Atmos rendition")
        try expect(result.selectedRendition.id == "atmos", "Should select 'atmos' rendition")
        try expect(result.allRenditions.count == 4, "Should have 4 renditions")
    }

    static func testRenditionSelectionLosslessFirst() throws {
        let mpd = """
        <?xml version="1.0" encoding="UTF-8"?>
        <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" mediaPresentationDuration="PT60S">
          <Period>
            <AdaptationSet contentType="audio" mimeType="audio/mp4">
              <Representation id="aac" bandwidth="128000" codecs="mp4a.40.2">
                <BaseURL>aac.mp4</BaseURL><SegmentBase indexRange="0-100"/>
              </Representation>
              <Representation id="flac-48" bandwidth="900000" codecs="flac" audioSamplingRate="48000">
                <BaseURL>flac48.mp4</BaseURL><SegmentBase indexRange="0-100"/>
              </Representation>
              <Representation id="flac-96" bandwidth="1500000" codecs="flac" audioSamplingRate="96000">
                <BaseURL>flac96.mp4</BaseURL><SegmentBase indexRange="0-100"/>
              </Representation>
              <Representation id="atmos" bandwidth="768000" codecs="ec-3">
                <BaseURL>atmos.mp4</BaseURL><SegmentBase indexRange="0-100"/>
                <SupplementalProperty schemeIdUri="urn:dolby:das:2018:complexity_index" value="16"/>
              </Representation>
            </AdaptationSet>
          </Period>
        </MPD>
        """

        let manifest = try DashManifest.parse(mpd)
        let docURL = URL(string: "https://example.com/manifest.mpd")!
        let result = try DashToHLS.convert(
            manifest: manifest,
            documentURL: docURL,
            preference: .losslessFirst
        )

        try expect(result.selectedRendition.isLossless, "losslessFirst should select a lossless rendition")
        try expect(result.selectedRendition.id == "flac-96", "Should select highest sample rate FLAC (96kHz), got \(result.selectedRendition.id)")
    }

    // MARK: - HLS Playlist Generation

    static func testHLSMasterPlaylistGeneration() throws {
        let mpd = """
        <?xml version="1.0" encoding="UTF-8"?>
        <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" mediaPresentationDuration="PT60S">
          <Period>
            <AdaptationSet contentType="audio" mimeType="audio/mp4">
              <Representation id="aac" bandwidth="128000" codecs="mp4a.40.2">
                <BaseURL>aac.mp4</BaseURL><SegmentBase indexRange="0-100"/>
                <AudioChannelConfiguration schemeIdUri="urn:mpeg:dash:23003:3:audio_channel_configuration:2011" value="2"/>
              </Representation>
              <Representation id="atmos" bandwidth="768000" codecs="ec-3">
                <BaseURL>atmos.mp4</BaseURL><SegmentBase indexRange="0-100"/>
                <SupplementalProperty schemeIdUri="urn:dolby:das:2018:complexity_index" value="16"/>
                <AudioChannelConfiguration schemeIdUri="urn:mpeg:dash:23003:3:audio_channel_configuration:2011" value="6"/>
              </Representation>
            </AdaptationSet>
          </Period>
        </MPD>
        """

        let manifest = try DashManifest.parse(mpd)
        let docURL = URL(string: "https://example.com/manifest.mpd")!
        let result = try DashToHLS.convert(manifest: manifest, documentURL: docURL)

        let master = result.masterPlaylist
        try expect(master.contains("#EXTM3U"), "Master should have EXTM3U")
        try expect(master.contains("#EXT-X-VERSION:7"), "Master should have VERSION:7")
        try expect(master.contains("#EXT-X-STREAM-INF:"), "Master should have STREAM-INF")
        try expect(master.contains("BANDWIDTH=128000"), "Master should have AAC bandwidth")
        try expect(master.contains("BANDWIDTH=768000"), "Master should have Atmos bandwidth")
        try expect(master.contains("CODECS=\"mp4a.40.2\""), "Master should have AAC codecs")
        try expect(master.contains("CODECS=\"ec-3\""), "Master should have ec-3 codecs")
        try expect(master.contains("dash-hls://media/aac.m3u8"), "Master should reference aac media playlist")
        try expect(master.contains("dash-hls://media/atmos.m3u8"), "Master should reference atmos media playlist")
    }

    static func testHLSMediaPlaylistGeneration() throws {
        let mpd = """
        <?xml version="1.0" encoding="UTF-8"?>
        <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" mediaPresentationDuration="PT12S">
          <Period>
            <AdaptationSet contentType="audio" mimeType="audio/mp4" codecs="mp4a.40.2">
              <SegmentTemplate timescale="1" duration="4" media="seg-$Number$.m4s" initialization="init.mp4" startNumber="1"/>
              <Representation id="aac" bandwidth="128000"/>
            </AdaptationSet>
          </Period>
        </MPD>
        """

        let manifest = try DashManifest.parse(mpd)
        let docURL = URL(string: "https://example.com/manifest.mpd")!
        let result = try DashToHLS.convert(manifest: manifest, documentURL: docURL)

        let media = result.mediaPlaylists["aac"]!
        try expect(media.contains("#EXTM3U"), "Media should have EXTM3U")
        try expect(media.contains("#EXT-X-VERSION:7"), "Media should have VERSION:7")
        try expect(media.contains("#EXT-X-TARGETDURATION:4"), "Media should have TARGETDURATION:4")
        try expect(media.contains("#EXT-X-MAP:URI="), "Media should have EXT-X-MAP for init")
        try expect(media.contains("init.mp4"), "Media should reference init.mp4")
        try expect(media.contains("#EXTINF:4.000"), "Media should have EXTINF:4.000")
        try expect(media.contains("seg-1.m4s"), "Media should reference seg-1.m4s")
        try expect(media.contains("#EXT-X-ENDLIST"), "Static MPD should have ENDLIST")

        // Verify segment URLs are absolute https (original remote URLs)
        try expect(media.contains("https://example.com/seg-1.m4s"), "Segment URLs should be absolute https")
    }

    // MARK: - Template Substitution

    static func testTemplateSubstitution() throws {
        let result = DashToHLS.substituteTemplate(
            "seg-$RepresentationID$-$Number$-$Bandwidth$.m4s",
            representationID: "audio-hi",
            bandwidth: 192000,
            number: 42,
            time: nil
        )
        try expect(result == "seg-audio-hi-42-192000.m4s", "Template substitution failed: \(result)")

        let timeResult = DashToHLS.substituteTemplate(
            "seg-$Time$.m4s",
            representationID: "a",
            bandwidth: 0,
            number: nil,
            time: 96000
        )
        try expect(timeResult == "seg-96000.m4s", "Time substitution failed: \(timeResult)")
    }

    static func testTemplateSubstitutionWithFormat() throws {
        // $Number%05d$ → zero-padded to 5 digits
        let result = DashToHLS.substituteTemplate(
            "seg-$Number%05d$.m4s",
            representationID: "a",
            bandwidth: 0,
            number: 42,
            time: nil
        )
        try expect(result == "seg-00042.m4s", "Formatted number substitution failed: \(result)")

        // $$ escape → literal $
        let escaped = DashToHLS.substituteTemplate(
            "seg-$$Number$$-$$.m4s",
            representationID: "a",
            bandwidth: 0,
            number: 1,
            time: nil
        )
        try expect(escaped == "seg-$Number$–$.m4s" || escaped == "seg-$Number$-$.m4s", "Escape substitution failed: \(escaped)")
    }

    // MARK: - $Time$ without SegmentTimeline

    static func testTimeSubstitutionWithoutTimeline() throws {
        // Constant-duration SegmentTemplate with $Time$ in the media URL.
        // time = (number - startNumber) * duration + presentationTimeOffset
        let mpd = """
        <?xml version="1.0" encoding="UTF-8"?>
        <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" mediaPresentationDuration="PT12S">
          <Period>
            <AdaptationSet contentType="audio" mimeType="audio/mp4" codecs="mp4a.40.2">
              <SegmentTemplate timescale="1000" duration="4000" startNumber="1"
                               presentationTimeOffset="500"
                               media="seg-$Time$.m4s" initialization="init-$Time$.mp4"/>
              <Representation id="aac" bandwidth="128000"/>
            </AdaptationSet>
          </Period>
        </MPD>
        """

        let manifest = try DashManifest.parse(mpd)
        let docURL = URL(string: "https://example.com/manifest.mpd")!
        let renditions = try DashToHLS.resolveRenditions(manifest: manifest, documentURL: docURL)

        let r = renditions[0]
        // duration=4000, timescale=1000, startNumber=1, PTO=500
        // Segment 1 (number=1): time = (1-1)*4000 + 500 = 500
        // Segment 2 (number=2): time = (2-1)*4000 + 500 = 4500
        // Segment 3 (number=3): time = (3-1)*4000 + 500 = 8500
        try expect(r.mediaSegments.count == 3, "Should have 3 segments (12s/4s), got \(r.mediaSegments.count)")
        try expect(r.mediaSegments[0].url.absoluteString.contains("seg-500.m4s"),
                   "Segment 1 time should be 500, got \(r.mediaSegments[0].url)")
        try expect(r.mediaSegments[1].url.absoluteString.contains("seg-4500.m4s"),
                   "Segment 2 time should be 4500, got \(r.mediaSegments[1].url)")
        try expect(r.mediaSegments[2].url.absoluteString.contains("seg-8500.m4s"),
                   "Segment 3 time should be 8500, got \(r.mediaSegments[2].url)")
        // Init segment: $Time$ = presentationTimeOffset = 500
        try expect(r.initializationSegment?.url.absoluteString.contains("init-500.mp4") == true,
                   "Init time should be PTO=500, got \(r.initializationSegment?.url.absoluteString ?? "nil")")

        // Without presentationTimeOffset, time starts at 0
        let mpdNoPTO = """
        <?xml version="1.0" encoding="UTF-8"?>
        <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" mediaPresentationDuration="PT8S">
          <Period>
            <AdaptationSet contentType="audio" mimeType="audio/mp4" codecs="mp4a.40.2">
              <SegmentTemplate timescale="1000" duration="4000" startNumber="1"
                               media="seg-$Time$.m4s" initialization="init.mp4"/>
              <Representation id="aac" bandwidth="128000"/>
            </AdaptationSet>
          </Period>
        </MPD>
        """

        let manifest2 = try DashManifest.parse(mpdNoPTO)
        let renditions2 = try DashToHLS.resolveRenditions(manifest: manifest2, documentURL: docURL)
        let r2 = renditions2[0]
        try expect(r2.mediaSegments[0].url.absoluteString.contains("seg-0.m4s"),
                   "Segment 1 time should be 0 without PTO, got \(r2.mediaSegments[0].url)")
        try expect(r2.mediaSegments[1].url.absoluteString.contains("seg-4000.m4s"),
                   "Segment 2 time should be 4000 without PTO, got \(r2.mediaSegments[1].url)")
    }

    // MARK: - ISO 8601 Duration Parsing

    static func testISODurationParsing() throws {
        let mpd = """
        <?xml version="1.0" encoding="UTF-8"?>
        <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static"
             mediaPresentationDuration="PT3M30S">
          <Period duration="PT1H">
            <AdaptationSet contentType="audio" mimeType="audio/mp4" codecs="mp4a.40.2">
              <Representation id="a" bandwidth="128000">
                <BaseURL>a.mp4</BaseURL><SegmentBase indexRange="0-100"/>
              </Representation>
            </AdaptationSet>
          </Period>
        </MPD>
        """

        let manifest = try DashManifest.parse(mpd)
        try expect(abs(manifest.mediaPresentationDuration! - 210.0) < 0.01, "PT3M30S should be 210s, got \(manifest.mediaPresentationDuration!)")
        try expect(abs(manifest.periods[0].duration! - 3600.0) < 0.01, "PT1H should be 3600s, got \(manifest.periods[0].duration!)")
    }

    // MARK: - DASH Detection

    static func testDashDetection() throws {
        // Extension-based
        try expect(
            DashToHLS.isDashManifest(
                url: URL(string: "https://example.com/manifest.mpd"),
                mimeType: nil,
                contentPrefix: nil
            ),
            ".mpd extension should be detected as DASH"
        )

        // MIME-type-based
        try expect(
            DashToHLS.isDashManifest(
                url: URL(string: "https://example.com/manifest"),
                mimeType: "application/dash+xml",
                contentPrefix: nil
            ),
            "application/dash+xml MIME should be detected as DASH"
        )

        // Content sniffing
        let mpdContent = "<?xml version=\"1.0\"?><MPD xmlns=\"urn:mpeg:dash:schema:mpd:2011\">".data(using: .utf8)!
        try expect(
            DashToHLS.isDashManifest(
                url: URL(string: "https://example.com/manifest"),
                mimeType: nil,
                contentPrefix: mpdContent
            ),
            "Content starting with <MPD should be detected as DASH"
        )

        // Non-DASH content
        let hlsContent = "#EXTM3U\n#EXT-X-VERSION:3".data(using: .utf8)!
        try expect(
            !DashToHLS.isDashManifest(
                url: URL(string: "https://example.com/playlist.m3u8"),
                mimeType: "application/vnd.apple.mpegurl",
                contentPrefix: hlsContent
            ),
            "HLS content should NOT be detected as DASH"
        )
    }

    // MARK: - Helpers

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        guard condition() else { throw DashTestFailure.failed(message) }
    }
}

private enum DashTestFailure: Error {
    case failed(String)
}
