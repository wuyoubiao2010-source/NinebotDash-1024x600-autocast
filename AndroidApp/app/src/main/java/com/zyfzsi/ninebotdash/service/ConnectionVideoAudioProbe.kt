// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

package com.zyfzsi.ninebotdash.service

import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.os.SystemClock
import java.io.File
import java.nio.ByteOrder
import kotlin.math.abs

/**
 * V1.9.25: detects whether an imported connection video really carries *audible* audio.
 * Checking only for an `audio/` MIME track reports false positives on exported MP4s that contain
 * an empty or all-silent audio track, so decode a short window and require non-silent PCM.
 */
internal object ConnectionVideoAudioProbe {
    private val lock = Any()
    private val cache = HashMap<String, Boolean>()

    fun hasAudibleAudio(path: String): Boolean {
        val file = File(path)
        val key = "$path|${file.length()}|${file.lastModified()}"
        synchronized(lock) {
            cache[key]?.let { return it }
            if (cache.size > 32) cache.clear()
        }
        val result = probe(path)
        synchronized(lock) { cache[key] = result }
        return result
    }

    private fun probe(path: String): Boolean {
        val extractor = MediaExtractor()
        var codec: MediaCodec? = null
        try {
            extractor.setDataSource(path)
            val audioIndex = (0 until extractor.trackCount).firstOrNull { i ->
                extractor.getTrackFormat(i).getString(MediaFormat.KEY_MIME)?.startsWith("audio/") == true
            } ?: return false
            val format = extractor.getTrackFormat(audioIndex)
            val mime = format.getString(MediaFormat.KEY_MIME) ?: return true
            extractor.selectTrack(audioIndex)
            val decoder = MediaCodec.createDecoderByType(mime)
            codec = decoder
            decoder.configure(format, null, null, 0)
            decoder.start()
            val info = MediaCodec.BufferInfo()
            val deadline = SystemClock.elapsedRealtime() + 2000L
            var buffers = 0
            while (buffers < 2000 && SystemClock.elapsedRealtime() < deadline) {
                val inputIndex = decoder.dequeueInputBuffer(10_000L)
                if (inputIndex >= 0) {
                    val input = decoder.getInputBuffer(inputIndex) ?: break
                    val size = extractor.readSampleData(input, 0)
                    if (size < 0) {
                        decoder.queueInputBuffer(inputIndex, 0, 0, 0L, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                    } else {
                        decoder.queueInputBuffer(inputIndex, 0, size, extractor.sampleTime, extractor.sampleFlags)
                        extractor.advance()
                    }
                }
                var outputIndex = decoder.dequeueOutputBuffer(info, 10_000L)
                while (outputIndex == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED ||
                    outputIndex == MediaCodec.INFO_OUTPUT_BUFFERS_CHANGED
                ) {
                    outputIndex = decoder.dequeueOutputBuffer(info, 10_000L)
                }
                if (outputIndex == MediaCodec.INFO_TRY_AGAIN_LATER) continue
                if (outputIndex < 0) break
                val output = decoder.getOutputBuffer(outputIndex)
                if (output != null && info.size >= 2) {
                    output.order(ByteOrder.LITTLE_ENDIAN)
                    output.position(info.offset)
                    output.limit(minOf(output.capacity(), info.offset + info.size))
                    while (output.position() + 1 < output.limit()) {
                        if (abs(output.short.toInt()) > 64) { // 约 -48 dBFS，过滤静音底噪
                            decoder.releaseOutputBuffer(outputIndex, false)
                            return true
                        }
                    }
                }
                decoder.releaseOutputBuffer(outputIndex, false)
                buffers++
                if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) break
            }
            return false
        } catch (_: Exception) {
            return true // 无法解码验证时保守视为有音轨，避免误判用户视频
        } finally {
            try { codec?.stop() } catch (_: Exception) {}
            try { codec?.release() } catch (_: Exception) {}
            try { extractor.release() } catch (_: Exception) {}
        }
    }
}
