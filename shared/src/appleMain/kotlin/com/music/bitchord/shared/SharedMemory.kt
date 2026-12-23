package com.music.bitchord.shared

import kotlin.native.runtime.GC
import kotlin.native.runtime.NativeRuntimeApi

/** The Kotlin heap, for the host: how much is live, and a way to tidy it after a burst. */
@OptIn(NativeRuntimeApi::class, ExperimentalStdlibApi::class)
object SharedMemory {
    /**
     * Lets a burst use a little room before collecting. From the standard 5 MB,
     * reading one page of search results collected dozens of times over.
     */
    fun start() { GC.minHeapBytes = 20L * 1024 * 1024 }

    /** Collects now, on the calling thread. Never call it on the main thread. */
    fun trim() = GC.collect()

    /** Bytes still in use after the last collection, or 0 before the first. */
    fun liveBytes(): Long = GC.lastGCInfo?.memoryUsageAfter?.values?.sumOf { it.totalObjectsSizeBytes } ?: 0L
}
