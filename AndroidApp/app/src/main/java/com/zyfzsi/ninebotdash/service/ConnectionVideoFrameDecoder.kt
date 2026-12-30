// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

package com.zyfzsi.ninebotdash.service

import android.graphics.Bitmap
import android.media.AudioAttributes
import android.media.Image
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaPlayer
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import kotlin.math.max

/**
 * V1.9.22: decodes the album-imported connection video into dashboard-sized ARGB_8888 frames
 * using MediaExtractor + MediaCodec with no UI and no Surface. Frames are center-cropped to
 * the vehicle screen profile and paced by the video's own presentation timestamps, then handed
 * to `AndroidNinebotStreamer.submitFrame` by DashboardRuntime.
 * V1.9.23: optionally plays the original audio track on the phone (no audio focus request, so
 * navigation speech is never interrupted) in sync with the first cast frame.
 *
 * Triple-buffered so the render thread can safely consume a frame while the decoder writes
 * the next ones without allocating a new 1024x600 bitmap on every frame.
 */
class ConnectionVideoFrameDecoder(
    private val path: String,
    private val targetWidth: Int,
    private val targetHeight: Int,
    private val playSound: Boolean = true,
    private val onLog: ((String) -> Unit)? = null,
    private val onFinish: () -> Unit
) {
    @Volatile private var stopped = false
    @Volatile private var latestFrame: Bitmap? = null
    private var slot = 0
    private val bitmaps = arrayOfNulls<Bitmap>(3)
    private val pixelBuffers = arrayOfNulls<IntArray>(3)
    private val mainHandler = Handler(Looper.getMainLooper())
    private val worker = Thread({ decodeLoop() }, "NinebotDash-connectionVideo")
    private val audioLock = Any()
    @Volatile private var audioPlayer: MediaPlayer? = null
    @Volatile private var audioPrepared = false
    @Volatile private var audioStartRequested = false

    fun start() {
        if (playSound) prepareAudio()
        worker.start()
    }

    fun stop() {
        stopped = true
        releaseAudio()
        worker.interrupt()
    }

    /** Prepares the audio-only playback of the imported file; failures (video without audio)
     *  simply leave the cast silent. No surface is attached, so only the audio track is heard. */
    private fun log(message: String) {
        mainHandler.post { onLog?.invoke(message) }
    }

    private fun prepareAudio() {
        if (stopped) return
        var mp: MediaPlayer? = null
        try {
            mp = MediaPlayer().apply {
                setAudioAttributes(
                    AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_MEDIA)
                        .setContentType(AudioAttributes.CONTENT_TYPE_MOVIE)
                        .build()
                )
                setOnPreparedListener { prepared ->
                    synchronized(audioLock) {
                        audioPrepared = true
                        if (audioStartRequested && !stopped) {
                            try {
                                prepared.start()
                                log("投屏视频声音已启动（手机扬声器外放）")
                            } catch (e: Exception) {
                                log("投屏视频声音播放失败：${e.message ?: "未知错误"}")
                            }
                        }
                    }
                }
                setOnErrorListener { _, what, extra ->
                    log("投屏视频音轨播放错误（what=$what, extra=$extra）")
                    true
                }
                setDataSource(path)
                prepareAsync()
            }
            synchronized(audioLock) { audioPlayer = mp }
        } catch (e: Exception) {
            log("投屏视频音轨初始化失败：${e.message ?: "未知错误"}")
            try { mp?.release() } catch (_: Exception) {}
        }
    }

    /** Called when the first video frame is emitted so audio and cast frames start together. */
    private fun requestAudioStart() {
        synchronized(audioLock) {
            audioStartRequested = true
            if (audioPrepared && !stopped) {
                try {
                    audioPlayer?.start()
                    log("投屏视频声音已启动（手机扬声器外放）")
                } catch (e: Exception) {
                    log("投屏视频声音播放失败：${e.message ?: "未知错误"}")
                }
            }
        }
    }

    private fun releaseAudio() {
        val mp = synchronized(audioLock) {
            audioStartRequested = false
            audioPrepared = false
            val current = audioPlayer
            audioPlayer = null
            current
        }
        try { mp?.stop() } catch (_: Exception) {}
        try { mp?.release() } catch (_: Exception) {}
    }

    /** Returns the newest unconsumed frame once; `null` when no new frame is ready. */
    @Synchronized
    fun takeLatestFrame(): Bitmap? {
        val frame = latestFrame
        latestFrame = null
        return frame
    }

    private fun publish(bitmap: Bitmap) {
        if (stopped) return
        synchronized(this) { latestFrame = bitmap }
    }

    private fun decodeLoop() {
        val extractor = MediaExtractor()
        var codec: MediaCodec? = null
        try {
            extractor.setDataSource(path)
            if (playSound) {
                val hasAudio = (0 until extractor.trackCount).any { i ->
                    extractor.getTrackFormat(i).getString(MediaFormat.KEY_MIME)?.startsWith("audio/") == true
                }
                if (!hasAudio) log("投屏视频未检测到音轨，仅投画面（请换用有声视频）")
            }
            val trackIndex = (0 until extractor.trackCount).firstOrNull { i ->
                extractor.getTrackFormat(i).getString(MediaFormat.KEY_MIME)?.startsWith("video/") == true
            } ?: -1
            if (trackIndex < 0 || stopped) {
                finish()
                return
            }
            val format = extractor.getTrackFormat(trackIndex)
            val mime = format.getString(MediaFormat.KEY_MIME) ?: run { finish(); return }
            extractor.selectTrack(trackIndex)
            format.setInteger(
                MediaFormat.KEY_COLOR_FORMAT,
                MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Flexible
            )
            val decoder = MediaCodec.createDecoderByType(mime)
            codec = decoder
            decoder.configure(format, null, null, 0)
            decoder.start()

            val info = MediaCodec.BufferInfo()
            val timeoutUs = 10_000L
            var inputDone = false
            var firstPtsUs = -1L
            var startWallMs = 0L

            while (!stopped) {
                if (!inputDone) {
                    val inputIndex = decoder.dequeueInputBuffer(timeoutUs)
                    if (inputIndex >= 0) {
                        val inputBuffer = decoder.getInputBuffer(inputIndex)
                        if (inputBuffer == null) break
                        val size = extractor.readSampleData(inputBuffer, 0)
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

                when (val outputIndex = decoder.dequeueOutputBuffer(info, timeoutUs)) {
                    MediaCodec.INFO_TRY_AGAIN_LATER,
                    MediaCodec.INFO_OUTPUT_FORMAT_CHANGED,
                    MediaCodec.INFO_OUTPUT_BUFFERS_CHANGED -> continue
                    else -> if (outputIndex >= 0) {
                        val isEos = (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0
                        if (!isEos && info.size > 0) {
                            val image = decoder.getOutputImage(outputIndex)
                            if (image != null) {
                                try {
                                    if (firstPtsUs < 0L) {
                                        firstPtsUs = info.presentationTimeUs
                                        startWallMs = SystemClock.elapsedRealtime()
                                        requestAudioStart()
                                    }
                                    val targetWallMs =
                                        startWallMs + (info.presentationTimeUs - firstPtsUs) / 1000L
                                    val delay = targetWallMs - SystemClock.elapsedRealtime()
                                    if (delay > 0L) {
                                        SystemClock.sleep(minOf(delay, 250L))
                                    }
                                    val frame = convertYuvToBitmap(image)
                                    if (frame != null) publish(frame)
                                } finally {
                                    image.close()
                                }
                            }
                        }
                        decoder.releaseOutputBuffer(outputIndex, false)
                        if (isEos) break
                    }
                }
            }
        } catch (_: Exception) {
            // Decoding failure or interruption: restore the normal dashboard cast.
        } finally {
            try {
                codec?.stop()
            } catch (_: Exception) {
            }
            try {
                codec?.release()
            } catch (_: Exception) {
            }
            try {
                extractor.release()
            } catch (_: Exception) {
            }
            releaseAudio()
            finish()
        }
    }

    private fun finish() {
        releaseAudio()
        if (!stopped) {
            stopped = true
            mainHandler.post(onFinish)
        }
    }

    /** Center-crops the YUV_420_888 frame and converts it directly to target-sized ARGB pixels. */
    private fun convertYuvToBitmap(image: Image): Bitmap? {
        val planes = image.planes
        if (planes.size < 3) return null
        val srcW = image.width
        val srcH = image.height
        if (srcW <= 0 || srcH <= 0) return null

        val idx = slot
        slot = (slot + 1) % bitmaps.size
        val bitmap = bitmaps[idx] ?: Bitmap.createBitmap(targetWidth, targetHeight, Bitmap.Config.ARGB_8888)
            .also { bitmaps[idx] = it }
        val pixels = pixelBuffers[idx] ?: IntArray(targetWidth * targetHeight)
            .also { pixelBuffers[idx] = it }

        val yPlane = planes[0]
        val uPlane = planes[1]
        val vPlane = planes[2]
        val yBuf = yPlane.buffer
        val uBuf = uPlane.buffer
        val vBuf = vPlane.buffer
        val yRow = yPlane.rowStride
        val uRow = uPlane.rowStride
        val vRow = vPlane.rowStride
        val yPix = yPlane.pixelStride
        val uPix = uPlane.pixelStride
        val vPix = vPlane.pixelStride
        val yBase = yBuf.position()
        val uBase = uBuf.position()
        val vBase = vBuf.position()

        val scale = max(targetWidth.toFloat() / srcW, targetHeight.toFloat() / srcH)
        val cropW = targetWidth / scale
        val cropH = targetHeight / scale
        val left = (srcW - cropW) / 2f
        val top = (srcH - cropH) / 2f
        val uvMaxX = (srcW + 1) / 2 - 1
        val uvMaxY = (srcH + 1) / 2 - 1

        var out = 0
        for (dy in 0 until targetHeight) {
            val sy = (top + (dy + 0.5f) * cropH / targetHeight).toInt().coerceIn(0, srcH - 1)
            val yRowBase = yBase + sy * yRow
            val uvY = (sy / 2).coerceIn(0, uvMaxY)
            val uRowBase = uBase + uvY * uRow
            val vRowBase = vBase + uvY * vRow
            for (dx in 0 until targetWidth) {
                val sx = (left + (dx + 0.5f) * cropW / targetWidth).toInt().coerceIn(0, srcW - 1)
                val yValue = (yBuf.get(yRowBase + sx * yPix).toInt() and 0xff) - 16
                val uvX = (sx / 2).coerceIn(0, uvMaxX)
                val uValue = (uBuf.get(uRowBase + uvX * uPix).toInt() and 0xff) - 128
                val vValue = (vBuf.get(vRowBase + uvX * vPix).toInt() and 0xff) - 128
                val r = (1.164f * yValue + 1.596f * vValue).toInt().coerceIn(0, 255)
                val g = (1.164f * yValue - 0.391f * uValue - 0.813f * vValue).toInt().coerceIn(0, 255)
                val b = (1.164f * yValue + 2.018f * uValue).toInt().coerceIn(0, 255)
                pixels[out++] = (0xff000000.toInt() or (r shl 16) or (g shl 8) or b)
            }
        }
        bitmap.setPixels(pixels, 0, targetWidth, 0, 0, targetWidth, targetHeight)
        return bitmap
    }
}
