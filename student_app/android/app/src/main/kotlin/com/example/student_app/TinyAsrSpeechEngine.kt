package com.example.student_app

import android.content.Context
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaRecorder
import android.os.Handler
import android.os.Looper
import org.json.JSONArray
import org.json.JSONObject
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicLong

/**
 * On-device speech-to-text using the bundled TinyASR INT4 model and Silero VAD.
 *
 * Audio never leaves the phone: AudioRecord captures 16 kHz mono PCM, the
 * worker thread feeds it to TinyASR, and only the transcript text is passed to
 * the Flutter layer. One model is loaded at a time straight from the APK's
 * uncompressed assets and released when the voice sheet closes.
 */
class TinyAsrSpeechEngine(
    context: Context,
    private val events: Events,
) {
    interface Events {
        fun onPartial(text: String)
        fun onDone(text: String)
        fun onError(code: String)
    }

    private data class Word(val text: String, val join: Boolean)

    private val appContext = context.applicationContext
    private val mainHandler = Handler(Looper.getMainLooper())
    private val executor = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "tinyasr-worker").apply { isDaemon = true }
    }

    // A new start bumps the generation and cancels the previous one; stop and
    // cancel target the generation that was current when they were requested.
    // Old tasks can never affect a newer capture because both the flags and
    // the event forwarding are generation checked.
    private val generation = AtomicLong(0)
    @Volatile private var stopGeneration = 0L
    @Volatile private var cancelGeneration = 0L
    @Volatile private var availableCache: Boolean? = null

    // Only touched on the single worker thread.
    private var loadedModels = 0L
    private var loadedLanguage: String? = null

    fun isAvailable(): Boolean {
        availableCache?.let { return it }
        val available = try {
            TinyAsrNative.nativeVersion() >= MIN_LIBRARY_VERSION && hasBundledAssets()
        } catch (_: Throwable) {
            false
        }
        availableCache = available
        return available
    }

    private fun hasBundledAssets(): Boolean {
        val names = appContext.assets.list("tinyasr")?.toSet() ?: return false
        return names.containsAll(ASSET_NAMES)
    }

    /**
     * Starts one capture on the worker thread. [result] is called once on the
     * main thread: null on success, otherwise an error code for the UI.
     */
    fun start(language: String, result: (String?) -> Unit) {
        val lang = if (language.lowercase().startsWith("hi")) "hi" else "en"
        val previous = generation.get()
        cancelGeneration = previous
        val gen = generation.incrementAndGet()
        try {
            executor.execute { runSession(gen, lang, result) }
        } catch (_: Throwable) {
            mainHandler.post { result("engine_error") }
        }
    }

    fun stop() {
        stopGeneration = generation.get()
    }

    fun cancel() {
        cancelGeneration = generation.get()
    }

    fun release() {
        cancel()
        if (!executor.isShutdown) {
            try {
                executor.execute { releaseModel() }
            } catch (_: Throwable) {
                // Executor already shut down: shutdown() releases the model.
            }
        }
    }

    fun shutdown() {
        cancel()
        if (!executor.isShutdown) {
            try {
                executor.execute { releaseModel() }
            } catch (_: Throwable) {
                // Nothing left to release.
            }
            executor.shutdown()
        }
    }

    private fun isCancelled(gen: Long): Boolean = cancelGeneration == gen

    private fun isStopRequested(gen: Long): Boolean = stopGeneration == gen

    private fun isCurrent(gen: Long): Boolean = generation.get() == gen && cancelGeneration != gen

    private fun runSession(gen: Long, language: String, result: (String?) -> Unit) {
        var resultDelivered = false

        fun deliverResult(errorCode: String?) {
            if (resultDelivered) return
            resultDelivered = true
            mainHandler.post { result(errorCode) }
        }

        fun postError(code: String) {
            mainHandler.post {
                if (isCurrent(gen)) events.onError(code)
            }
        }

        var record: AudioRecord? = null
        var session = 0L
        try {
            if (isCancelled(gen)) {
                deliverResult("cancelled")
                return
            }

            val models = try {
                ensureModel(language)
            } catch (_: Throwable) {
                deliverResult("model_unavailable")
                return
            }
            if (isCancelled(gen)) {
                deliverResult("cancelled")
                return
            }
            if (isStopRequested(gen)) {
                deliverResult("cancelled")
                return
            }

            session = try {
                TinyAsrNative.nativeSessionNew(models, language)
            } catch (_: Throwable) {
                deliverResult("engine_error")
                return
            }

            record = try {
                createAudioRecord()
            } catch (_: Throwable) {
                deliverResult("audio_error")
                return
            }

            try {
                record.startRecording()
            } catch (_: Throwable) {
                deliverResult("audio_error")
                return
            }
            if (record.recordingState != AudioRecord.RECORDSTATE_RECORDING) {
                deliverResult("audio_error")
                return
            }
            if (isCancelled(gen)) {
                deliverResult("cancelled")
                return
            }

            // From here on, failures are reported through the event callbacks.
            deliverResult(null)

            val transcript = TranscriptState()
            val shorts = ShortArray(CHUNK_SAMPLES)
            val floats = FloatArray(CHUNK_SAMPLES)
            val startedAt = System.nanoTime()
            var lastPartial = ""

            while (true) {
                if (isCancelled(gen) || isStopRequested(gen)) break
                if (System.nanoTime() - startedAt >= MAX_RECORD_NANOS) break

                val read = record.read(shorts, 0, CHUNK_SAMPLES)
                if (read < 0) {
                    postError("audio_error")
                    return
                }
                if (isCancelled(gen)) return
                if (read > 0) {
                    for (i in 0 until read) {
                        floats[i] = shorts[i] / 32768.0f
                    }
                    val pcm = if (read == CHUNK_SAMPLES) floats else floats.copyOf(read)
                    val json = try {
                        TinyAsrNative.nativePush(session, pcm)
                    } catch (_: Throwable) {
                        postError("engine_error")
                        return
                    }
                    if (json != null) {
                        transcript.applyJson(String(json, Charsets.UTF_8))
                        val text = transcript.displayText()
                        if (text.isNotEmpty() && text != lastPartial) {
                            lastPartial = text
                            mainHandler.post {
                                if (isCurrent(gen)) events.onPartial(text)
                            }
                        }
                    }
                }
            }

            if (isCancelled(gen)) return

            val finishJson = try {
                TinyAsrNative.nativeFinish(session)
            } catch (_: Throwable) {
                postError("engine_error")
                return
            }
            if (finishJson != null) {
                transcript.applyJson(String(finishJson, Charsets.UTF_8))
            }
            val finalText = transcript.finalText()

            // Free the capture/session before delivering the final text so a
            // retry (or a freshly opened sheet) can start cleanly.
            closeSession(record, session)
            record = null
            session = 0L

            if (isCurrent(gen)) {
                mainHandler.post {
                    if (isCurrent(gen)) events.onDone(finalText)
                }
            }
        } catch (_: Throwable) {
            if (!resultDelivered) {
                deliverResult("engine_error")
            } else {
                postError("engine_error")
            }
        } finally {
            closeSession(record, session)
        }
    }

    private fun createAudioRecord(): AudioRecord {
        val minBuffer = AudioRecord.getMinBufferSize(
            SAMPLE_RATE,
            AudioFormat.CHANNEL_IN_MONO,
            AudioFormat.ENCODING_PCM_16BIT,
        )
        val bufferBytes = maxOf(minBuffer * 2, CAPTURE_BUFFER_BYTES)
        var lastError: Throwable? = null
        for (source in AUDIO_SOURCES) {
            try {
                val record = AudioRecord(
                    source,
                    SAMPLE_RATE,
                    AudioFormat.CHANNEL_IN_MONO,
                    AudioFormat.ENCODING_PCM_16BIT,
                    if (bufferBytes > 0) bufferBytes else CAPTURE_BUFFER_BYTES,
                )
                if (record.state == AudioRecord.STATE_INITIALIZED) {
                    return record
                }
                try {
                    record.release()
                } catch (_: Throwable) {
                    // Ignore cleanup failure and try the next source.
                }
            } catch (error: Throwable) {
                lastError = error
            }
        }
        throw IllegalStateException("AudioRecord is not initialized", lastError)
    }

    private fun closeSession(record: AudioRecord?, session: Long) {
        if (record != null) {
            try {
                if (record.recordingState == AudioRecord.RECORDSTATE_RECORDING) {
                    record.stop()
                }
            } catch (_: Throwable) {
                // Best effort; release follows.
            }
            try {
                record.release()
            } catch (_: Throwable) {
                // Ignore.
            }
        }
        if (session != 0L) {
            try {
                TinyAsrNative.nativeSessionFree(session)
            } catch (_: Throwable) {
                // Ignore.
            }
        }
    }

    private fun ensureModel(language: String): Long {
        if (loadedModels != 0L && loadedLanguage == language) {
            return loadedModels
        }
        releaseModel()

        val modelAsset = if (language == "hi") {
            "tinyasr/hi.tzf"
        } else {
            "tinyasr/en.tzf"
        }
        val models = TinyAsrNative.nativeLoadAssets(
            appContext.assets,
            modelAsset,
            "tinyasr/silero_vad.onnx",
            Runtime.getRuntime().availableProcessors(),
        )
        loadedModels = models
        loadedLanguage = language
        return models
    }

    private fun releaseModel() {
        if (loadedModels != 0L) {
            try {
                TinyAsrNative.nativeFreeModels(loadedModels)
            } catch (_: Throwable) {
                // Ignore.
            }
            loadedModels = 0L
            loadedLanguage = null
        }
    }

    /**
     * TinyASR emits commit / replace / partial / eou events as JSON arrays.
     * `join: true` means the word attaches to the previous word without a
     * space (e.g. punctuation or scripts without spaces).
     */
    private class TranscriptState {
        private val committed = ArrayList<Word>()
        private val partial = ArrayList<Word>()
        private var display = ""

        fun applyJson(json: String) {
            val events = JSONArray(json)
            for (index in 0 until events.length()) {
                val event = events.optJSONObject(index) ?: continue
                when (event.optString("type")) {
                    "commit" -> {
                        committed.addAll(readWords(event.optJSONArray("words")))
                        partial.clear()
                    }
                    "replace" -> {
                        committed.clear()
                        committed.addAll(readWords(event.optJSONArray("words")))
                        partial.clear()
                    }
                    "partial" -> {
                        partial.clear()
                        partial.addAll(readWords(event.optJSONArray("open")))
                        partial.addAll(readWords(event.optJSONArray("tail")))
                    }
                    // "eou" is diagnostic only; it does not change the text.
                }
            }
            display = joinWords(committed, partial)
        }

        fun displayText(): String = display

        fun finalText(): String {
            partial.clear()
            return joinWords(committed, partial).trim()
        }

        private fun readWords(array: JSONArray?): List<Word> {
            if (array == null) return emptyList()
            val result = ArrayList<Word>(array.length())
            for (i in 0 until array.length()) {
                val item: JSONObject = array.optJSONObject(i) ?: continue
                val text = item.optString("text")
                if (text.isEmpty()) continue
                result.add(Word(text, item.optBoolean("join", false)))
            }
            return result
        }

        private fun joinWords(first: List<Word>, second: List<Word>): String {
            val builder = StringBuilder()
            var emitted = 0
            for (word in first) {
                appendWord(builder, word, emitted > 0)
                emitted++
            }
            for (word in second) {
                appendWord(builder, word, emitted > 0)
                emitted++
            }
            return builder.toString()
        }

        private fun appendWord(builder: StringBuilder, word: Word, hasPrevious: Boolean) {
            if (hasPrevious && !word.join) {
                builder.append(' ')
            }
            builder.append(word.text)
        }
    }

    companion object {
        private const val MIN_LIBRARY_VERSION = 11
        private const val SAMPLE_RATE = 16000
        private const val CHUNK_SAMPLES = 1600 // 100 ms at 16 kHz
        private const val CAPTURE_BUFFER_BYTES = SAMPLE_RATE * 2 * 2 // 2 s mono PCM16
        private const val MAX_RECORD_NANOS = 45_000_000_000L // matches listenFor: 45 s
        private const val VAD_ASSET = "silero_vad.onnx"

        private val ASSET_NAMES = setOf("en.tzf", "hi.tzf", VAD_ASSET)
        private val AUDIO_SOURCES = intArrayOf(
            MediaRecorder.AudioSource.VOICE_RECOGNITION,
            MediaRecorder.AudioSource.MIC,
        )
    }
}
