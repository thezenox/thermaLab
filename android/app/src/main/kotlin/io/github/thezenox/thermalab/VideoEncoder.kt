package io.github.thezenox.thermalab

import android.annotation.SuppressLint
import android.content.Context
import android.media.AudioDeviceInfo
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.Image
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.media.MediaMuxer
import android.media.MediaRecorder
import android.util.Log
import java.nio.ByteBuffer
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

/**
 * Encodes RGBA frames handed over from Flutter into an H.264 MP4 file, with
 * an optional AAC microphone track.
 *
 * Frames are converted to YUV on the CPU and queued as input buffers; a
 * background thread drains the encoder into the muxer. (Drawing onto the
 * encoder's input surface instead let some MediaTek encoders read a buffer
 * before the GPU had filled it, which put garbage frames into the film.)
 * The conversion runs on its own thread. Timestamps are the times the
 * frames were captured, so a variable frame rate is recorded as it
 * happened; they are anchored to the monotonic clock the audio thread
 * stamps its samples with, so both tracks line up.
 */
class VideoEncoder(
    context: Context,
    private val path: String,
    private val width: Int,
    private val height: Int,
    fps: Int,
    withAudio: Boolean,
    audioDevice: AudioDeviceInfo?,
) {
    private val codec: MediaCodec = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
    private val audio: AudioTrackEncoder? =
        if (withAudio) AudioTrackEncoder.create(context, audioDevice) else null
    private val muxer = SyncedMuxer(path, if (audio != null) 2 else 1)
    private val drainThread: Thread
    @Volatile private var finished = false
    private val frameThread = Executors.newSingleThreadExecutor { Thread(it, "t2s-video-frames") }
    private val queuedFrames = AtomicInteger(0)
    private var firstFrameUs = -1L
    private var anchorUs = 0L
    private var lastPtsUs = -1L

    /** Whether the file gets a sound track (false if the microphone failed). */
    val hasAudio: Boolean get() = audio != null

    init {
        val format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, width, height).apply {
            setInteger(MediaFormat.KEY_COLOR_FORMAT,
                MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Flexible)
            setInteger(MediaFormat.KEY_COLOR_STANDARD, MediaFormat.COLOR_STANDARD_BT601_NTSC)
            setInteger(MediaFormat.KEY_COLOR_RANGE, MediaFormat.COLOR_RANGE_LIMITED)
            setInteger(MediaFormat.KEY_COLOR_TRANSFER, MediaFormat.COLOR_TRANSFER_SDR_VIDEO)
            setInteger(MediaFormat.KEY_BIT_RATE, width * height * 6)
            setInteger(MediaFormat.KEY_FRAME_RATE, fps)
            setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 1)
        }
        codec.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
        codec.start()
        drainThread = Thread({ drain() }, "t2s-video-drain").apply { start() }
        audio?.start(muxer)
    }

    /**
     * Queues one RGBA frame (width * height * 4 bytes) captured at [frameUs]
     * on the caller's clock. Returns at once; a frame is dropped if two are
     * still waiting.
     */
    fun addFrame(rgba: ByteArray, frameUs: Long) {
        if (finished || rgba.size < width * height * 4) return
        if (firstFrameUs < 0) {
            firstFrameUs = frameUs
            anchorUs = System.nanoTime() / 1000
        }
        val ptsUs = anchorUs + (frameUs - firstFrameUs)
        if (ptsUs <= lastPtsUs) return // the muxer needs rising timestamps
        if (queuedFrames.get() >= 2) {
            Log.w(TAG, "encoder behind, frame dropped")
            return
        }
        lastPtsUs = ptsUs
        queuedFrames.incrementAndGet()
        frameThread.execute {
            try {
                encodeFrame(rgba, ptsUs)
            } catch (e: Exception) {
                Log.w(TAG, "video frame", e)
            } finally {
                queuedFrames.decrementAndGet()
            }
        }
    }

    private fun encodeFrame(rgba: ByteArray, ptsUs: Long) {
        val index = codec.dequeueInputBuffer(50_000)
        if (index < 0) {
            Log.w(TAG, "encoder busy, frame dropped")
            return
        }
        val image = codec.getInputImage(index)
        if (image == null) {
            codec.queueInputBuffer(index, 0, 0, ptsUs, 0)
            return
        }
        rgbaToYuv(rgba, image)
        val size = codec.getInputBuffer(index)?.capacity() ?: 0
        codec.queueInputBuffer(index, 0, size, ptsUs, 0)
    }

    /** BT.601 limited range, chroma averaged over 2x2 pixels. */
    private fun rgbaToYuv(rgba: ByteArray, image: Image) {
        val yPlane = image.planes[0]
        val uPlane = image.planes[1]
        val vPlane = image.planes[2]
        val yBuf = yPlane.buffer
        val uBuf = uPlane.buffer
        val vBuf = vPlane.buffer
        val yRow = yPlane.rowStride
        val yPix = yPlane.pixelStride
        val cRow = uPlane.rowStride
        val cPix = uPlane.pixelStride
        val vRow = vPlane.rowStride
        val vPix = vPlane.pixelStride
        for (y in 0 until height) {
            var i = y * width * 4
            var o = y * yRow
            for (x in 0 until width) {
                val r = rgba[i].toInt() and 0xff
                val g = rgba[i + 1].toInt() and 0xff
                val b = rgba[i + 2].toInt() and 0xff
                yBuf.put(o, (((66 * r + 129 * g + 25 * b + 128) shr 8) + 16).toByte())
                i += 4
                o += yPix
            }
        }
        for (cy in 0 until height / 2) {
            for (cx in 0 until width / 2) {
                val i0 = ((cy * 2) * width + cx * 2) * 4
                val i1 = i0 + width * 4
                val r = (rgba[i0].toInt() and 0xff) + (rgba[i0 + 4].toInt() and 0xff) +
                    (rgba[i1].toInt() and 0xff) + (rgba[i1 + 4].toInt() and 0xff)
                val g = (rgba[i0 + 1].toInt() and 0xff) + (rgba[i0 + 5].toInt() and 0xff) +
                    (rgba[i1 + 1].toInt() and 0xff) + (rgba[i1 + 5].toInt() and 0xff)
                val b = (rgba[i0 + 2].toInt() and 0xff) + (rgba[i0 + 6].toInt() and 0xff) +
                    (rgba[i1 + 2].toInt() and 0xff) + (rgba[i1 + 6].toInt() and 0xff)
                // Sums of four pixels: shift by 2 more than for one pixel.
                val u = ((-38 * r - 74 * g + 112 * b + 512) shr 10) + 128
                val v = ((112 * r - 94 * g - 18 * b + 512) shr 10) + 128
                uBuf.put(cy * cRow + cx * cPix, u.toByte())
                vBuf.put(cy * vRow + cx * vPix, v.toByte())
            }
        }
    }

    /** Finishes the file. Blocks until the encoders have flushed. */
    fun finish(): String {
        if (!finished) {
            finished = true
            frameThread.shutdown()
            frameThread.awaitTermination(2, TimeUnit.SECONDS)
            val index = codec.dequeueInputBuffer(500_000)
            if (index >= 0) {
                codec.queueInputBuffer(index, 0, 0, System.nanoTime() / 1000,
                    MediaCodec.BUFFER_FLAG_END_OF_STREAM)
            }
            drainThread.join(5000)
            audio?.finish()
            try { codec.stop() } catch (e: Exception) { Log.w(TAG, "codec stop", e) }
            codec.release()
            muxer.finish()
        }
        return path
    }

    private fun drain() {
        val info = MediaCodec.BufferInfo()
        while (true) {
            val index = try {
                codec.dequeueOutputBuffer(info, 10_000)
            } catch (e: IllegalStateException) {
                return
            }
            when {
                index == MediaCodec.INFO_TRY_AGAIN_LATER -> continue
                index == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED ->
                    muxer.addTrack(codec.outputFormat, video = true)
                index >= 0 -> {
                    val buffer = codec.getOutputBuffer(index)
                    // Plain SPS/PPS: the muxer has them from the output format.
                    // Some encoders hand them over together with the first
                    // keyframe, which must not be thrown away.
                    val config = info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG != 0
                    val key = info.flags and MediaCodec.BUFFER_FLAG_KEY_FRAME != 0
                    if (config && !key) info.size = 0
                    if (info.size > 0 && buffer != null) {
                        muxer.write(video = true, buffer, info)
                    }
                    codec.releaseOutputBuffer(index, false)
                    if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) return
                }
            }
        }
    }

    companion object {
        const val TAG = "T2sVideoEncoder"
    }
}

/**
 * MediaMuxer that starts once every track has its format and holds back
 * samples until then. The picture starts at the first keyframe (frames
 * before it cannot be decoded), and sound recorded before that frame is
 * dropped, so the film starts with picture and sound together.
 */
private class SyncedMuxer(path: String, private var trackCount: Int) {
    private class Sample(val video: Boolean, val data: ByteBuffer, val info: MediaCodec.BufferInfo)

    private val muxer = MediaMuxer(path, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
    private var videoTrack = -1
    private var audioTrack = -1
    private var added = 0
    private var started = false
    private var stopped = false
    private var firstVideoUs = -1L
    private val pending = ArrayList<Sample>()

    @Synchronized
    fun addTrack(format: MediaFormat, video: Boolean) {
        if (stopped) return
        val track = muxer.addTrack(format)
        if (video) videoTrack = track else audioTrack = track
        if (++added == trackCount) {
            muxer.start()
            started = true
            flush()
        }
    }

    /** The sound track failed before it had a format: record picture only. */
    @Synchronized
    fun dropAudio() {
        if (stopped || started || audioTrack >= 0) return
        trackCount--
        pending.removeAll { !it.video }
        if (added == trackCount) {
            muxer.start()
            started = true
            flush()
        }
    }

    @Synchronized
    fun write(video: Boolean, buffer: ByteBuffer, info: MediaCodec.BufferInfo) {
        if (stopped) return
        if (video && firstVideoUs < 0) {
            if (info.flags and MediaCodec.BUFFER_FLAG_KEY_FRAME == 0) return
            firstVideoUs = info.presentationTimeUs
        }
        if (!started || (!video && firstVideoUs < 0)) {
            // Keep a copy: the codec reuses its buffer.
            buffer.position(info.offset)
            buffer.limit(info.offset + info.size)
            val copy = ByteBuffer.allocate(info.size).put(buffer)
            copy.flip()
            val i = MediaCodec.BufferInfo().apply {
                set(0, info.size, info.presentationTimeUs, info.flags)
            }
            pending.add(Sample(video, copy, i))
            if (started) flush()
            return
        }
        flush()
        writeNow(video, buffer, info)
    }

    private fun flush() {
        if (!started || pending.isEmpty()) return
        val keep = ArrayList<Sample>()
        for (s in pending) {
            if (!s.video && firstVideoUs < 0) keep.add(s) else writeNow(s.video, s.data, s.info)
        }
        pending.clear()
        pending.addAll(keep)
    }

    private fun writeNow(video: Boolean, buffer: ByteBuffer, info: MediaCodec.BufferInfo) {
        if (!video && info.presentationTimeUs < firstVideoUs) return
        buffer.position(info.offset)
        buffer.limit(info.offset + info.size)
        muxer.writeSampleData(if (video) videoTrack else audioTrack, buffer, info)
    }

    @Synchronized
    fun finish() {
        if (stopped) return
        stopped = true
        if (started) {
            try { muxer.stop() } catch (e: Exception) { Log.w(VideoEncoder.TAG, "muxer stop", e) }
        }
        muxer.release()
    }
}

/** Microphone → AAC on its own thread. */
private class AudioTrackEncoder private constructor(
    private val record: AudioRecord,
    private val codec: MediaCodec,
    private val undoRouting: () -> Unit,
) {
    @Volatile private var stopping = false
    private var thread: Thread? = null

    fun start(muxer: SyncedMuxer) {
        record.startRecording()
        codec.start()
        thread = Thread({ loop(muxer) }, "t2s-audio").apply { start() }
    }

    fun finish() {
        stopping = true
        thread?.join(3000)
        try { record.stop() } catch (e: Exception) { Log.w(VideoEncoder.TAG, "audio stop", e) }
        record.release()
        try { codec.stop() } catch (e: Exception) { Log.w(VideoEncoder.TAG, "audio codec stop", e) }
        codec.release()
        undoRouting()
    }

    private fun loop(muxer: SyncedMuxer) {
        val info = MediaCodec.BufferInfo()
        var startUs = -1L
        var frames = 0L
        var eosSent = false
        try {
            while (true) {
                if (!eosSent) {
                    val inIndex = codec.dequeueInputBuffer(10_000)
                    if (inIndex >= 0) {
                        val buf = codec.getInputBuffer(inIndex)!!
                        buf.clear()
                        val read = record.read(buf, minOf(buf.capacity(), 4096))
                        if (read < 0) throw IllegalStateException("microphone read $read")
                        if (startUs < 0) {
                            // First read: the samples ended just now.
                            startUs = System.nanoTime() / 1000 -
                                (read.coerceAtLeast(0) / BYTES_PER_FRAME) * 1_000_000L / SAMPLE_RATE
                        }
                        val pts = startUs + frames * 1_000_000L / SAMPLE_RATE
                        if (read > 0) frames += read / BYTES_PER_FRAME
                        if (stopping) {
                            codec.queueInputBuffer(inIndex, 0, read.coerceAtLeast(0), pts,
                                MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                            eosSent = true
                        } else {
                            codec.queueInputBuffer(inIndex, 0, read.coerceAtLeast(0), pts, 0)
                        }
                    }
                }
                while (true) {
                    val outIndex = codec.dequeueOutputBuffer(info, if (eosSent) 10_000 else 0)
                    if (outIndex == MediaCodec.INFO_TRY_AGAIN_LATER) break
                    if (outIndex == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                        muxer.addTrack(codec.outputFormat, video = false)
                        continue
                    }
                    if (outIndex < 0) continue
                    val out = codec.getOutputBuffer(outIndex)
                    if (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG != 0) info.size = 0
                    if (info.size > 0 && out != null) muxer.write(video = false, out, info)
                    codec.releaseOutputBuffer(outIndex, false)
                    if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) return
                }
            }
        } catch (e: Exception) {
            Log.w(VideoEncoder.TAG, "audio", e)
            muxer.dropAudio()
        }
    }

    companion object {
        private const val SAMPLE_RATE = 44_100
        private const val BYTES_PER_FRAME = 2 // 16-bit mono

        /**
         * Null when the microphone or the encoder cannot be opened. [device]
         * picks a microphone (null: the phone's default); Bluetooth ones are
         * routed as a call device while recording.
         */
        @SuppressLint("MissingPermission") // checked by MainActivity
        fun create(context: Context, device: AudioDeviceInfo?): AudioTrackEncoder? {
            var record: AudioRecord? = null
            val bluetooth = device != null && AudioInputs.isBluetooth(device)
            val undoRouting = if (bluetooth) AudioInputs.routeTo(context, device!!) else ({})
            return try {
                val min = AudioRecord.getMinBufferSize(
                    SAMPLE_RATE, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
                record = AudioRecord(
                    if (bluetooth) MediaRecorder.AudioSource.VOICE_COMMUNICATION
                    else MediaRecorder.AudioSource.CAMCORDER,
                    SAMPLE_RATE,
                    AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT,
                    maxOf(min, 8192) * 2)
                if (record.state != AudioRecord.STATE_INITIALIZED) {
                    record.release()
                    undoRouting()
                    return null
                }
                if (device != null) record.preferredDevice = device
                val format = MediaFormat.createAudioFormat(
                    MediaFormat.MIMETYPE_AUDIO_AAC, SAMPLE_RATE, 1).apply {
                    setInteger(MediaFormat.KEY_AAC_PROFILE, MediaCodecInfo.CodecProfileLevel.AACObjectLC)
                    setInteger(MediaFormat.KEY_BIT_RATE, 96_000)
                    setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 8192)
                }
                val codec = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_AUDIO_AAC)
                codec.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
                AudioTrackEncoder(record, codec, undoRouting)
            } catch (e: Exception) {
                Log.w(VideoEncoder.TAG, "no microphone", e)
                record?.release()
                undoRouting()
                null
            }
        }
    }
}
