package com.example.english1000

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import android.media.AudioManager
import android.util.Log
import com.k2fsa.sherpa.onnx.OfflineTts
import com.k2fsa.sherpa.onnx.OfflineTtsConfig
import com.k2fsa.sherpa.onnx.OfflineTtsModelConfig
import com.k2fsa.sherpa.onnx.OfflineTtsVitsModelConfig
import java.util.concurrent.Executors

/**
 * Memory-bounded English/Russian speech using bundled Sherpa-ONNX VITS assets.
 * Asset inspection is cheap and does not initialize native models. Exactly one
 * language model is loaded on demand, used, and released before the next language.
 */
internal class SherpaOfflineSpeech(private val context: Context) {
    private val worker = Executors.newSingleThreadExecutor()
    private var activeModel: OfflineTts? = null
    private var activeLanguage: String? = null
    @Volatile private var generation = 0
    @Volatile var lastDiagnostic: String = "NOT_TESTED"
        private set

    fun prepare(done: (Boolean, String) -> Unit) {
        worker.execute {
            Log.i(TAG, "LAZY_VITS_ASSET_AUDIT_BEGIN")
            val audit = BundledVoiceAssets.inspect(context)
            if (!audit.ready) {
                lastDiagnostic = audit.errors.joinToString("; ")
                Log.e(TAG, "LAZY_VITS_ASSET_AUDIT_FAIL: $lastDiagnostic")
                done(false, lastDiagnostic)
            } else {
                lastDiagnostic = "BUNDLED_EN_RU_ASSETS_READY"
                Log.i(TAG, "LAZY_VITS_ASSET_AUDIT_PASS")
                done(true, "Bundled EN/RU voice assets verified; native model load deferred")
            }
        }
    }

    private fun create(language: String): OfflineTts {
        val base = "tts/$language"
        Log.i(TAG, "VITS_CREATE_BEGIN language=$language")
        return OfflineTts(
            assetManager = context.assets,
            config = OfflineTtsConfig(
                model = OfflineTtsModelConfig(
                    vits = OfflineTtsVitsModelConfig(
                        model = "$base/model.onnx",
                        tokens = "$base/tokens.txt",
                        dataDir = "$base/espeak-ng-data"
                    ),
                    numThreads = 2,
                    debug = false
                )
            )
        ).also {
            activeLanguage = language
            Log.i(TAG, "VITS_CREATE_OK language=$language")
        }
    }

    private fun modelFor(language: String): OfflineTts {
        require(language == "en" || language == "ru") { "Unsupported offline language: $language" }
        if (activeLanguage == language && activeModel != null) return activeModel!!
        releaseActiveModel()
        Log.i(TAG, "LAZY_VITS_INIT_BEGIN language=$language")
        val created = create(language)
        activeModel = created
        Log.i(TAG, "LAZY_VITS_INIT_END ready=true language=$language")
        return created
    }

    private fun releaseActiveModel() {
        val model = activeModel ?: return
        val language = activeLanguage ?: "unknown"
        runCatching { model.release() }
        activeModel = null
        activeLanguage = null
        Log.i(TAG, "VITS_RELEASE language=$language")
    }

    /** Speak one phrase with one bundled language model, then release native memory. */
    fun speak(text: String, language: String, finished: (Boolean) -> Unit) {
        val id = ++generation
        worker.execute {
            try {
                val model = modelFor(language)
                val ok = playWithRetry(model, text, id, language)
                if (ok) lastDiagnostic = "BUNDLED_${language.uppercase()}_PLAYBACK_SUBMITTED"
                finished(ok)
            } catch (e: Exception) {
                lastDiagnostic = "PLAYBACK_ERROR: ${e.javaClass.simpleName}: ${e.message}"
                Log.e(TAG, lastDiagnostic, e)
                finished(false)
            } finally {
                releaseActiveModel()
            }
        }
    }

    /** Speak English first, then Russian; each native model is released before loading the next. */
    fun speakPair(english: String, russian: String, finished: (Boolean) -> Unit) {
        val id = ++generation
        worker.execute {
            try {
                val enModel = modelFor("en")
                if (!playWithRetry(enModel, english, id, "en")) {
                    finished(false)
                    return@execute
                }
                releaseActiveModel()
                if (id != generation) {
                    finished(false)
                    return@execute
                }
                val ruModel = modelFor("ru")
                if (!playWithRetry(ruModel, russian, id, "ru")) {
                    finished(false)
                    return@execute
                }
                lastDiagnostic = "EN_RU_PLAYBACK_SUBMITTED"
                finished(true)
            } catch (e: Exception) {
                lastDiagnostic = "PLAYBACK_ERROR: ${e.javaClass.simpleName}: ${e.message}"
                Log.e(TAG, lastDiagnostic, e)
                finished(false)
            } finally {
                releaseActiveModel()
            }
        }
    }

    private fun playWithRetry(tts: OfflineTts, text: String, id: Int, language: String): Boolean {
        if (id != generation) return false
        val manager = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        if (manager.getStreamVolume(AudioManager.STREAM_MUSIC) == 0) {
            lastDiagnostic = "MUTED_MEDIA_VOLUME: $language"
            return false
        }
        repeat(2) { attempt ->
            if (id != generation) return false
            try {
                if (play(tts, text, id, language)) return true
            } catch (e: Exception) {
                lastDiagnostic = "PLAYBACK_RETRY_${attempt + 1}: $language: ${e.message}"
                Log.w(TAG, lastDiagnostic, e)
            }
        }
        lastDiagnostic = "PLAYBACK_FAILED_AFTER_RETRY: $language"
        return false
    }

    private fun play(tts: OfflineTts, text: String, id: Int, language: String): Boolean {
        val audio = tts.generate(text)
        if (audio.samples.isEmpty() || id != generation) {
            lastDiagnostic = "EMPTY_OR_CANCELLED_AUDIO"
            return false
        }
        if (audio.samples.none { kotlin.math.abs(it) > 0.0005f }) {
            lastDiagnostic = "SILENT_SYNTHESIS"
            return false
        }
        Log.i(TAG, "VITS_GENERATE_OK language=$language samples=${audio.samples.size}")
        val bytes = ByteArray(audio.samples.size * 2)
        audio.samples.forEachIndexed { index, sample ->
            val pcm = (sample.coerceIn(-1f, 1f) * 32767).toInt().toShort().toInt()
            bytes[index * 2] = (pcm and 255).toByte()
            bytes[index * 2 + 1] = ((pcm ushr 8) and 255).toByte()
        }
        val track = AudioTrack.Builder()
            .setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA)
                .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build())
            .setAudioFormat(AudioFormat.Builder().setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                .setSampleRate(audio.sampleRate).setChannelMask(AudioFormat.CHANNEL_OUT_MONO).build())
            .setTransferMode(AudioTrack.MODE_STATIC)
            .setBufferSizeInBytes(bytes.size)
            .build()
        return try {
            if (id != generation) false else {
                val written = track.write(bytes, 0, bytes.size)
                if (written != bytes.size) {
                    lastDiagnostic = "AUDIOTRACK_SHORT_WRITE: $written/${bytes.size}"
                    return false
                }
                Log.i(TAG, "AUDIOTRACK_WRITE_OK language=$language bytes=$written")
                track.play()
                while (track.playState == AudioTrack.PLAYSTATE_PLAYING &&
                    track.playbackHeadPosition < audio.samples.size && id == generation) {
                    Thread.sleep(20)
                }
                id == generation
            }
        } finally {
            runCatching { track.stop() }
            track.release()
            Log.i(TAG, "AUDIOTRACK_RELEASED language=$language")
        }
    }

    fun stop() { generation++ }

    fun close() {
        stop()
        worker.execute { releaseActiveModel() }
        worker.shutdown()
    }

    private companion object {
        const val TAG = "EnglishWordsOfflineSpeech"
    }
}
