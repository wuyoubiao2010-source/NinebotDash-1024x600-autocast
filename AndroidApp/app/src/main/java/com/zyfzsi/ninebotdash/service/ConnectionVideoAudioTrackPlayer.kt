// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

package com.zyfzsi.ninebotdash.service

import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat

/**
 * V1.9.26: separates the imported video's audio track, decodes it to PCM and writes raw PCM
 * directly to `AudioTrack` — no MediaPlayer / audio focus request, so navigation speech is
 * never interrupted and the sound is not lost to Bluetooth routing quirks.
 */
internal class ConnectionVideoAudioTrackPlayer(
    private val path: String,
    private val onLog: ((String) -> Unit)? = null
) {
    private val lock = Any()
    @Volatile private var started = false
    @Volatile private var released = false
    private var worker: Thread? = null
    private var audioTrack: AudioTrack? = null

    fun start() {
        synchronized(lock) {
            if (started || released) return
            started = true
        }
        val thread = Thread({ decodeAndPlay() }, "NinebotDash-connectionVideoAudio")
        worker = thread
        thread.start()
    }

    fun stop() {
        synchronized(lock) { released = true }
        try { audioTrack?.pause() } catch (_: Exception) {}
        try { audioTrack?.flush() } catch (_: Exception) {}
        try { audioTrack?.release() } catch (_: Exception) {}
        audioTrack = null
        worker?.interrupt()
    }

    private fun decodeAndPlay() {
        val extractor = MediaExtractor()
        var codec: MediaCodec? = null
        var track: AudioTrack? = null
        try {
            extractor.setDataSource(path)
            val audioIndex = (0 until extractor.trackCount).firstOrNull { i ->
                extractor.getTrackFormat(i).getString(MediaFormat.KEY_MIME)?.startsWith("audio/") == true
            }
            if (audioIndex == null) {
                onLog?.invoke("投屏视频未分离出音轨，仅投画面")
                return
            }
            val format = extractor.getTrackFormat(audioIndex)
            val mime = format.getString(MediaFormat.KEY_MIME) ?: return
            val sampleRate = format.getInteger(MediaFormat.KEY_SAMPLE_RATE)
            val channelCount = format.getInteger(MediaFormat.KEY_CHANNEL_COUNT).coerceIn(1, 2)
            val channelMask = if (channelCount == 1) {
                AudioFormat.CHANNEL_OUT_MONO
            } else {
                AudioFormat.CHANNEL_OUT_STEREO
            }
            val encoding = AudioFormat.ENCODING_PCM_16BIT
            val minSize = AudioTrack.getMinBufferSize(sampleRate, channelMask, encoding)
            val bufferSize = maxOf(minSize, sampleRate * channelCount / 2)
            val at = AudioTrack.Builder()
                .setAudioAttributes(
                    AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_MEDIA)
                        .setContentType(AudioAttributes.CONTENT_TYPE_MOVIE)
                        .build()
                )
                .setAudioFormat(
                    AudioFormat.Builder()
                        .setEncoding(encoding)
                        .setSampleRate(sampleRate)
                        .setChannelMask(channelMask)
                        .build()
                )
                .setBufferSizeInBytes(bufferSize)
                .setTransferMode(AudioTrack.MODE_STREAM)
                .build()
            synchronized(lock) {
                if (released) {
                    at.release()
                    return
                }
                audioTrack = at
            }
            track = at
            at.play()

            extractor.selectTrack(audioIndex)
            val decoder = MediaCodec.createDecoderByType(mime)
            codec = decoder
            decoder.configure(format, null, null, 0)
            decoder.start()
            val info = MediaCodec.BufferInfo()
            val timeoutUs = 10_000L
            var inputDone = false
            var reported = false
            while (!released && !Thread.currentThread().isInterrupted) {
                if (!inputDone) {
                    val inputIndex = decoder.dequeueInputBuffer(timeoutUs)
                    if (inputIndex >= 0) {
                        val input = decoder.getInputBuffer(inputIndex) ?: break
                        val size = extractor.readSampleData(input, 0)
                        if (size < 0) {
                            decoder.queueInputBuffer(
                                inputIndex, 0, 0, 0L, MediaCodec.BUFFER_FLAG_END_OF_STREAM
                            )
                            inputDone = true
                        } else {
                            decoder.queueInputBuffer(
                                inputIndex, 0, size, extractor.sampleTime, extractor.sampleFlags
                            )
                            extractor.advance()
                        }
                    }
                }
                var outputIndex = decoder.dequeueOutputBuffer(info, timeoutUs)
                while (outputIndex == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED ||
                    outputIndex == MediaCodec.INFO_OUTPUT_BUFFERS_CHANGED
                ) {
                    outputIndex = decoder.dequeueOutputBuffer(info, timeoutUs)
                }
                if (outputIndex == MediaCodec.INFO_TRY_AGAIN_LATER) continue
                if (outputIndex < 0) break
                val output = decoder.getOutputBuffer(outputIndex)
                if (output != null && info.size > 0) {
                    if (!reported) {
                        reported = true
                        onLog?.invoke("投屏视频音轨已分离，由 AudioTrack 播放（${sampleRate}Hz · ${channelCount}声道）")
                    }
                    output.position(info.offset)
                    output.limit(info.offset + info.size)
                    val chunk = ByteArray(info.size)
                    output.get(chunk)
                    var offset = 0
                    while (offset < chunk.size && !released) {
                        val written = at.write(chunk, offset, chunk.size - offset)
                        if (written <= 0) break
                        offset += written
                    }
                }
                decoder.releaseOutputBuffer(outputIndex, false)
                if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) break
            }
        } catch (e: Exception) {
            onLog?.invoke("投屏视频音轨播放失败：${e.message ?: "未知错误"}")
        } finally {
            try { codec?.stop() } catch (_: Exception) {}
            try { codec?.release() } catch (_: Exception) {}
            try { extractor.release() } catch (_: Exception) {}
            synchronized(lock) { if (audioTrack === track) audioTrack = null }
            try { track?.pause() } catch (_: Exception) {}
            try { track?.flush() } catch (_: Exception) {}
            try { track?.release() } catch (_: Exception) {}
        }
    }
}
