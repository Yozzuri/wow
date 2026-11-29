package com.toastp.langlearn

import android.media.AudioFormat
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.concurrent.thread

class OfflineAsrPlugin(
    messenger: BinaryMessenger,
) : MethodChannel.MethodCallHandler {
    private val channel = MethodChannel(messenger, CHANNEL)
    private val mainHandler = Handler(Looper.getMainLooper())

    init {
        channel.setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "decodeToWav" -> {
                val inputPath = call.argument<String>("inputPath")
                val outputPath = call.argument<String>("outputPath")
                if (inputPath == null || outputPath == null) {
                    result.error("bad_args", "inputPath/outputPath required", null)
                    return
                }
                thread {
                    try {
                        decodeToWav(inputPath, outputPath)
                        postSuccess(result, outputPath)
                    } catch (error: Throwable) {
                        postError(result, error)
                    }
                }
            }
            "voskTranscribe" -> {
                val modelPath = call.argument<String>("modelPath")
                val wavPath = call.argument<String>("wavPath")
                if (modelPath == null || wavPath == null) {
                    result.error("bad_args", "modelPath/wavPath required", null)
                    return
                }
                thread {
                    try {
                        val utterances = voskTranscribe(modelPath, wavPath)
                        mainHandler.post { result.success(utterances) }
                    } catch (error: Throwable) {
                        postError(result, error)
                    }
                }
            }
            else -> result.notImplemented()
        }
    }

    private fun postSuccess(result: MethodChannel.Result, value: Any?) {
        mainHandler.post { result.success(value) }
    }

    private fun postError(result: MethodChannel.Result, error: Throwable) {
        mainHandler.post {
            result.error(
                "offline_asr_error",
                error.message ?: error.javaClass.simpleName,
                null,
            )
        }
    }

    private fun decodeToWav(inputPath: String, outputPath: String) {
        val extractor = MediaExtractor()
        var codec: MediaCodec? = null
        var output: RandomAccessFile? = null
        try {
            extractor.setDataSource(inputPath)
            var trackIndex = -1
            var format: MediaFormat? = null
            for (index in 0 until extractor.trackCount) {
                val candidate = extractor.getTrackFormat(index)
                val mime = candidate.getString(MediaFormat.KEY_MIME) ?: ""
                if (mime.startsWith("audio/")) {
                    trackIndex = index
                    format = candidate
                    break
                }
            }
            require(trackIndex >= 0 && format != null) {
                "视频中没有可用的音频轨道"
            }
            extractor.selectTrack(trackIndex)
            val mime = format.getString(MediaFormat.KEY_MIME) ?: ""
            val inputSampleRate = format.getInteger(MediaFormat.KEY_SAMPLE_RATE)
            val inputChannels = format.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
            try {
                if (android.os.Build.VERSION.SDK_INT >= 24) {
                    format.setInteger(
                        MediaFormat.KEY_PCM_ENCODING,
                        AudioFormat.ENCODING_PCM_16BIT,
                    )
                }
            } catch (_: Throwable) {
            }
            codec = MediaCodec.createDecoderByType(mime)
            codec.configure(format, null, null, 0)
            codec.start()
            val resampler = LinearResampler(inputSampleRate, SAMPLE_RATE)
            val target = File(outputPath)
            target.parentFile?.mkdirs()
            output = RandomAccessFile(target, "rw")
            output.setLength(0)
            output.write(ByteArray(44))
            var dataBytes = 0L
            val info = MediaCodec.BufferInfo()
            var inputDone = false
            var outputDone = false
            while (!outputDone) {
                if (!inputDone) {
                    val inputIndex = codec.dequeueInputBuffer(10000)
                    if (inputIndex >= 0) {
                        val inputBuffer = codec.getInputBuffer(inputIndex)
                        if (inputBuffer == null) {
                            codec.queueInputBuffer(
                                inputIndex,
                                0,
                                0,
                                0,
                                MediaCodec.BUFFER_FLAG_END_OF_STREAM,
                            )
                            inputDone = true
                        } else {
                            val sampleSize = extractor.readSampleData(inputBuffer, 0)
                            if (sampleSize < 0) {
                                codec.queueInputBuffer(
                                    inputIndex,
                                    0,
                                    0,
                                    0,
                                    MediaCodec.BUFFER_FLAG_END_OF_STREAM,
                                )
                                inputDone = true
                            } else {
                                codec.queueInputBuffer(
                                    inputIndex,
                                    0,
                                    sampleSize,
                                    extractor.sampleTime,
                                    0,
                                )
                                extractor.advance()
                            }
                        }
                    }
                }
                val outputIndex = codec.dequeueOutputBuffer(info, 10000)
                if (outputIndex >= 0) {
                    val outputBuffer = codec.getOutputBuffer(outputIndex)
                    if (outputBuffer != null && info.size > 0) {
                        outputBuffer.position(info.offset)
                        outputBuffer.limit(info.offset + info.size)
                        val shorts = outputBuffer
                            .order(ByteOrder.nativeOrder())
                            .asShortBuffer()
                        val pcm = ShortArray(shorts.remaining())
                        shorts.get(pcm)
                        val bytes = resampler.process(pcm, inputChannels)
                        if (bytes.isNotEmpty()) {
                            output.write(bytes)
                            dataBytes += bytes.size
                        }
                    }
                    codec.releaseOutputBuffer(outputIndex, false)
                    if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) {
                        outputDone = true
                    }
                }
            }
            output.seek(0)
            output.write(wavHeader(dataBytes))
        } finally {
            try {
                codec?.stop()
            } catch (_: Throwable) {
            }
            try {
                codec?.release()
            } catch (_: Throwable) {
            }
            try {
                output?.close()
            } catch (_: Throwable) {
            }
            extractor.release()
        }
    }

    private fun voskTranscribe(modelPath: String, wavPath: String): List<String> {
        val model = org.vosk.Model(modelPath)
        val recognizer = org.vosk.Recognizer(model, SAMPLE_RATE.toFloat())
        recognizer.setWords(true)
        val results = mutableListOf<String>()
        try {
            RandomAccessFile(wavPath, "r").use { file ->
                file.seek(44)
                val buffer = ByteArray(8192)
                while (true) {
                    val count = file.read(buffer)
                    if (count <= 0) {
                        break
                    }
                    if (recognizer.acceptWaveForm(buffer, count)) {
                        results.add(recognizer.result)
                    }
                }
            }
            results.add(recognizer.finalResult)
        } finally {
            try {
                recognizer.close()
            } catch (_: Throwable) {
            }
            try {
                model.close()
            } catch (_: Throwable) {
            }
        }
        return results
    }

    private fun wavHeader(dataBytes: Long): ByteArray {
        val buffer = ByteBuffer.allocate(44).order(ByteOrder.LITTLE_ENDIAN)
        buffer.put("RIFF".toByteArray())
        buffer.putInt((36 + dataBytes).toInt())
        buffer.put("WAVE".toByteArray())
        buffer.put("fmt ".toByteArray())
        buffer.putInt(16)
        buffer.putShort(1)
        buffer.putShort(1)
        buffer.putInt(SAMPLE_RATE)
        buffer.putInt(SAMPLE_RATE * 2)
        buffer.putShort(2)
        buffer.putShort(16)
        buffer.put("data".toByteArray())
        buffer.putInt(dataBytes.toInt())
        return buffer.array()
    }

    private class LinearResampler(
        private val inputRate: Int,
        private val outputRate: Int,
    ) {
        private val step = inputRate.toDouble() / outputRate.toDouble()
        private var nextOutputPosition = 0.0
        private var previousIndex = -1L
        private var previousValue = 0.0
        private var inputIndex = 0L

        fun process(pcm: ShortArray, channels: Int): ByteArray {
            val out = ByteArrayOutputStream()
            val output = ByteBuffer.allocate(2).order(ByteOrder.LITTLE_ENDIAN)
            fun emit(value: Double) {
                val sample = (value.coerceIn(-1.0, 1.0) * 32767.0).toInt()
                output.clear()
                output.putShort(sample.toShort())
                out.write(output.array())
            }
            var frame = 0
            while (frame + channels <= pcm.size) {
                var sum = 0.0
                for (channel in 0 until channels) {
                    sum += pcm[frame + channel] / 32768.0
                }
                val value = sum / channels
                if (previousIndex < 0) {
                    previousIndex = inputIndex
                    previousValue = value
                    while (nextOutputPosition <= inputIndex) {
                        emit(previousValue)
                        nextOutputPosition += step
                    }
                } else {
                    while (nextOutputPosition <= inputIndex) {
                        val fraction = nextOutputPosition - previousIndex
                        val interpolated =
                            previousValue + (value - previousValue) * fraction
                        emit(interpolated)
                        nextOutputPosition += step
                    }
                    previousIndex = inputIndex
                    previousValue = value
                }
                inputIndex++
                frame += channels
            }
            return out.toByteArray()
        }
    }

    companion object {
        private const val CHANNEL = "langlearn/offline_asr"
        private const val SAMPLE_RATE = 16000
    }
}
