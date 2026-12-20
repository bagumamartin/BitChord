package com.music.bitchord.data.bestpart

import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.longOrNull

/**
 * "Best Part" — skip to the part of the song people replay most.
 *
 * The data source is YouTube's "Most replayed" heatmap, carried on the
 * InnerTube `next` (watch) response. Two shapes exist in the wild and both
 * are read defensively:
 *
 *  - **Current**: `frameworkUpdates.entityBatchUpdate.mutations[].payload.
 *    macroMarkersListEntity` where `markersList.markerType ==
 *    "MARKER_TYPE_HEATMAP"`. Each marker carries `startMillis`,
 *    `durationMillis` and `intensityScoreNormalized` (0..1).
 *
 *  - **Legacy**: `playerOverlays.playerOverlayRenderer.decoratedPlayerBarRenderer
 *    .decoratedPlayerBarRenderer.heatMarkerRenderer.heatMarkers[]` with
 *    `startTimeMillis` / `durationMillis` / `intensityScoreNormalized`.
 *
 * The selector below is pure: given the markers and the track duration it
 * returns the best-part start in milliseconds, or null when there is no
 * meaningful peak. No network, no storage — those live in [BestPartRepository].
 */

/** One heatmap marker: a time bucket and how intensely it was replayed. */
@Serializable
data class HeatmapMarker(
    val startMillis: Long,
    val durationMillis: Long,
    val intensityScoreNormalized: Double,
)

/** The result of picking a best part: where to start, in milliseconds. */
@Serializable
data class BestPartResult(
    val startMillis: Long,
    val peakMillis: Long,
    val peakIntensity: Double,
)

/**
 * Parses the "Most replayed" heatmap out of an InnerTube `next` response.
 * Returns null when the response carries no heatmap at all.
 */
object HeatmapParser {

    fun parse(response: JsonObject): List<HeatmapMarker>? {
        // Current shape: frameworkUpdates.entityBatchUpdate.mutations[].
        // payload.macroMarkersListEntity.markersList
        parseMacroMarkers(response)?.let { return it }
        // Legacy shape: playerOverlays...heatMarkerRenderer.heatMarkers
        parseLegacyHeatMarkers(response)?.let { return it }
        return null
    }

    private fun parseMacroMarkers(response: JsonObject): List<HeatmapMarker>? {
        val frameworkUpdates = response["frameworkUpdates"] as? JsonObject ?: return null
        val entityBatch = frameworkUpdates["entityBatchUpdate"] as? JsonObject ?: return null
        val mutations = entityBatch["mutations"] as? JsonArray ?: return null
        for (mutation in mutations) {
            val payload = (mutation as? JsonObject)?.get("payload") as? JsonObject ?: continue
            val entity = payload["macroMarkersListEntity"] as? JsonObject ?: continue
            val markersList = entity["markersList"] as? JsonObject ?: continue
            val markerType = (markersList["markerType"] as? JsonPrimitive)?.contentOrNull
            if (markerType != "MARKER_TYPE_HEATMAP") continue
            val markers = markersList["markers"] as? JsonArray ?: continue
            val parsed = markers.mapNotNull { marker ->
                val obj = marker as? JsonObject ?: return@mapNotNull null
                val start = (obj["startMillis"] as? JsonPrimitive)?.longOrNull
                    ?: (obj["startMillis"] as? JsonPrimitive)?.contentOrNull?.toLongOrNull()
                    ?: return@mapNotNull null
                val duration = (obj["durationMillis"] as? JsonPrimitive)?.longOrNull
                    ?: (obj["durationMillis"] as? JsonPrimitive)?.contentOrNull?.toLongOrNull()
                    ?: 0L
                val intensity = (obj["intensityScoreNormalized"] as? JsonPrimitive)?.doubleOrNull
                    ?: (obj["intensityScoreNormalized"] as? JsonPrimitive)?.contentOrNull?.toDoubleOrNull()
                    ?: return@mapNotNull null
                HeatmapMarker(start, duration, intensity)
            }
            if (parsed.isNotEmpty()) return parsed
        }
        return null
    }

    private fun parseLegacyHeatMarkers(response: JsonObject): List<HeatmapMarker>? {
        // Walk playerOverlays defensively — the path has shifted between
        // clients, so search for heatMarkerRenderer anywhere under it.
        val overlays = response["playerOverlays"] as? JsonObject ?: return null
        val renderer = findHeatMarkerRenderer(overlays) ?: return null
        val markers = renderer["heatMarkers"] as? JsonArray ?: return null
        val parsed = markers.mapNotNull { marker ->
            val obj = marker as? JsonObject ?: return@mapNotNull null
            // Legacy used `heatMarkerRenderer` with `startTimeMillis` on the
            // marker itself, or `heatMarker` with `startMillis`.
            val start = (obj["startTimeMillis"] as? JsonPrimitive)?.longOrNull
                ?: (obj["startTimeMillis"] as? JsonPrimitive)?.contentOrNull?.toLongOrNull()
                ?: (obj["startMillis"] as? JsonPrimitive)?.longOrNull
                ?: (obj["startMillis"] as? JsonPrimitive)?.contentOrNull?.toLongOrNull()
                ?: return@mapNotNull null
            val duration = (obj["durationMillis"] as? JsonPrimitive)?.longOrNull
                ?: (obj["durationMillis"] as? JsonPrimitive)?.contentOrNull?.toLongOrNull()
                ?: 0L
            val intensity = (obj["intensityScoreNormalized"] as? JsonPrimitive)?.doubleOrNull
                ?: (obj["intensityScoreNormalized"] as? JsonPrimitive)?.contentOrNull?.toDoubleOrNull()
                ?: return@mapNotNull null
            HeatmapMarker(start, duration, intensity)
        }
        return parsed.ifEmpty { null }
    }

    /** Depth-first search for a `heatMarkerRenderer` object anywhere in the tree. */
    private fun findHeatMarkerRenderer(element: JsonElement): JsonObject? = when (element) {
        is JsonObject -> {
            (element["heatMarkerRenderer"] as? JsonObject)
                ?: element.values.firstNotNullOfOrNull { findHeatMarkerRenderer(it) }
        }
        is JsonArray -> element.firstNotNullOfOrNull { findHeatMarkerRenderer(it) }
        else -> null
    }
}

/**
 * Picks the best part of a track from its heatmap.
 *
 * The algorithm, in order:
 *
 *  1. **Reject short tracks** — under ~45 s there is not enough curve to
 *     read a peak from.
 *  2. **Smooth** the intensity curve with a small moving average so a single
 *     noisy marker cannot become "the best part".
 *  3. **Trim the edges** — ignore the first ~8 s (intros are rarely the most
 *     replayed) and the last ~10 s (outros fade out).
 *  4. **Reject flat curves** — when the peak is not meaningfully above the
 *     median, every part is equally replayed and there is no "best" part.
 *  5. **Find the peak window** — the marker with the highest smoothed
 *     intensity inside the trimmed range.
 *  6. **Walk backwards** from the peak to where intensity first exceeds ~85%
 *     of the peak, then back off ~1 s more, so the skip lands slightly
 *     before the peak rise rather than on top of it.
 *  7. **Snap to a boundary** — when synced lyric lines or analyzer
 *     downbeats are supplied, snap the start to the nearest preceding
 *     boundary within ~4 s, so the skip lands on a musical or lyric line
 *     rather than mid-word.
 */
object BestPartSelector {

    /** Tracks shorter than this have no meaningful "most replayed" section. */
    const val MIN_TRACK_MILLIS = 45_000L

    /** Ignore the first this many ms — intros are rarely the hook. */
    const val LEAD_IN_MILLIS = 8_000L

    /** Ignore the last this many ms — outros fade out. */
    const val TAIL_OUT_MILLIS = 10_000L

    /** Moving-average window size for smoothing the intensity curve. */
    const val SMOOTHING_WINDOW = 5

    /** A peak must exceed the median by at least this ratio to count. */
    const val FLAT_CURVE_THRESHOLD = 1.15

    /** Walk back from the peak to where intensity first exceeds this fraction of it. */
    const val RISE_THRESHOLD = 0.85

    /** Additional lead-in before the rise point, in ms. */
    const val PRE_ROLL_MILLIS = 1_000L

    /** How far a lyric/downbeat boundary may be from the computed start to snap to it. */
    const val SNAP_WINDOW_MILLIS = 4_000L

    /**
     * @param markers the raw heatmap markers, sorted by startMillis
     * @param trackDurationMillis the full track duration
     * @param lyricLineStartsMillis start times of synced lyric lines, if loaded
     * @param downbeatMillis downbeat/section start times from the analyzer, if available
     * @return the best-part start, or null when the curve has no meaningful peak
     */
    fun select(
        markers: List<HeatmapMarker>,
        trackDurationMillis: Long,
        lyricLineStartsMillis: List<Long> = emptyList(),
        downbeatMillis: List<Long> = emptyList(),
    ): BestPartResult? {
        if (markers.size < 3) return null

        val sorted = markers.sortedBy { it.startMillis }
        val effectiveDuration = if (trackDurationMillis > 0L) {
            trackDurationMillis
        } else {
            sorted.last().let { it.startMillis + it.durationMillis }
        }
        if (effectiveDuration < MIN_TRACK_MILLIS) return null

        // Build a uniform time→intensity curve from the markers. Markers are
        // buckets; we sample the curve at each marker's centre.
        val centres = sorted.map { it.startMillis + it.durationMillis / 2 }
        val intensities = sorted.map { it.intensityScoreNormalized.coerceIn(0.0, 1.0) }

        // Smooth with a centred moving average.
        val smoothed = smooth(intensities, SMOOTHING_WINDOW)

        // Trim edges: drop markers whose centre falls in the lead-in or tail-out.
        val trimStart = LEAD_IN_MILLIS
        val trimEnd = effectiveDuration - TAIL_OUT_MILLIS
        val trimmed = centres.indices.filter { centres[it] in trimStart..trimEnd }
        if (trimmed.size < 3) return null

        val trimmedIntensities = trimmed.map { smoothed[it] }
        val peakIdx = trimmed.maxByOrNull { trimmedIntensities[trimmed.indexOf(it)] }
            ?: return null
        val peakIntensity = smoothed[peakIdx]
        val medianIntensity = median(trimmedIntensities)

        // Reject flat curves: the peak must stand meaningfully above the median.
        if (medianIntensity > 0 && peakIntensity < medianIntensity * FLAT_CURVE_THRESHOLD) {
            return null
        }
        if (peakIntensity <= 0.0) return null

        val peakMillis = centres[peakIdx]

        // Walk backwards from the peak to where intensity first drops below
        // RISE_THRESHOLD of the peak — that is where the rise begins.
        val riseThreshold = peakIntensity * RISE_THRESHOLD
        var riseIdx = peakIdx
        for (i in peakIdx downTo 0) {
            if (smoothed[i] < riseThreshold) break
            riseIdx = i
        }
        var startMillis = centres[riseIdx] - PRE_ROLL_MILLIS
        startMillis = startMillis.coerceAtLeast(0L)

        // Snap to the nearest preceding lyric line or downbeat within the window,
        // or a slightly-ahead boundary if it still lands strictly before the peak.
        val boundaries = (lyricLineStartsMillis + downbeatMillis).sorted()
        if (boundaries.isNotEmpty()) {
            val preceding = boundaries.lastOrNull { it <= startMillis && startMillis - it <= SNAP_WINDOW_MILLIS }
            val nearbyAhead = boundaries.firstOrNull { it > startMillis && it < peakMillis && it - startMillis <= SNAP_WINDOW_MILLIS }
            val snapped = preceding ?: nearbyAhead
            if (snapped != null) {
                startMillis = snapped
            }
        }

        // Final sanity: the start must be inside the track and before the peak.
        if (startMillis >= effectiveDuration) return null
        if (startMillis >= peakMillis) return null

        return BestPartResult(
            startMillis = startMillis,
            peakMillis = peakMillis,
            peakIntensity = peakIntensity,
        )
    }

    /** Centred moving average with clamped edges. */
    private fun smooth(values: List<Double>, window: Int): List<Double> {
        if (values.isEmpty()) return emptyList()
        val half = window / 2
        return values.indices.map { i ->
            val from = (i - half).coerceAtLeast(0)
            val to = (i + half).coerceAtMost(values.lastIndex)
            values.subList(from, to + 1).average()
        }
    }

    private fun median(values: List<Double>): Double {
        if (values.isEmpty()) return 0.0
        val sorted = values.sorted()
        val mid = sorted.size / 2
        return if (sorted.size % 2 == 0) {
            (sorted[mid - 1] + sorted[mid]) / 2.0
        } else {
            sorted[mid]
        }
    }
}
