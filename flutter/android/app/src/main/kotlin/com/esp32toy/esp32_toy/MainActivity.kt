package com.esp32toy.esp32_toy

import android.media.MediaPlayer
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import android.os.Handler
import android.os.Looper
import java.util.Locale
import android.os.Build
import java.io.File
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private val speechHandler = Handler(Looper.getMainLooper())
    private var speechEngine: TextToSpeech? = null
    private var speechReady = false
    private var speechInitialized: ((Boolean) -> Unit)? = null
    private var cancelSpeech: (() -> Unit)? = null

    private fun prepareSpeech() {
        if (speechEngine != null) return
        speechEngine = TextToSpeech(applicationContext) { status ->
            speechHandler.post {
                val engine = speechEngine ?: return@post
                speechReady = status == TextToSpeech.SUCCESS &&
                    engine.setLanguage(Locale("ru", "RU")) >= 0
                if (!speechReady) {
                    engine.shutdown()
                    speechEngine = null
                }
                val callback = speechInitialized
                speechInitialized = null
                callback?.invoke(speechReady)
            }
        }
    }

    private fun synthesize(text: String, voice: String?, result: MethodChannel.Result) {
        cancelSpeech?.invoke()
        val id = java.util.UUID.randomUUID().toString()
        var file: File? = null
        var finished = false
        lateinit var timeout: Runnable

        fun finish(bytes: ByteArray? = null) {
            if (finished) return
            finished = true
            speechHandler.removeCallbacks(timeout)
            speechInitialized = null
            cancelSpeech = null
            if (bytes == null) speechEngine?.stop()
            file?.delete()
            result.success(bytes)
        }

        fun start(ready: Boolean) {
            val engine = speechEngine
            if (!ready || engine == null) {
                finish()
                return
            }
            try {
                engine.setLanguage(Locale("ru", "RU"))
                if (voice != null) {
                    engine.voices?.firstOrNull {
                        it.name == voice && it.locale.language == "ru" && !it.isNetworkConnectionRequired
                    }?.let { engine.voice = it }
                }
                val target = File.createTempFile("reply", ".wav", cacheDir)
                file = target
                engine.setOnUtteranceProgressListener(object : UtteranceProgressListener() {
                    override fun onStart(utteranceId: String) {}
                    override fun onError(utteranceId: String) {
                        if (utteranceId == id) speechHandler.post { finish() }
                    }
                    override fun onDone(utteranceId: String) {
                        if (utteranceId != id) return
                        val data = runCatching {
                            if (target.length() in 44L..24000000L) target.readBytes() else null
                        }.getOrNull()
                        speechHandler.post { finish(data) }
                    }
                })
                if (engine.synthesizeToFile(text, android.os.Bundle(), target, id) != TextToSpeech.SUCCESS) finish()
            } catch (_: Exception) {
                finish()
            }
        }

        timeout = Runnable { finish() }
        cancelSpeech = { finish() }
        speechHandler.postDelayed(timeout, 20000)
        if (speechReady) {
            start(true)
        } else {
            speechInitialized = ::start
            prepareSpeech()
        }
    }

    private var recordingPlayer: MediaPlayer? = null
    private var recordingFile: File? = null

    private fun stopRecordingPlayback() {
        recordingPlayer?.release()
        recordingPlayer = null
        recordingFile?.delete()
        recordingFile = null
    }

    override fun onDestroy() {
        stopRecordingPlayback()
        cancelSpeech?.invoke()
        speechEngine?.shutdown()
        speechEngine = null
        super.onDestroy()
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "esp32toy/speech")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "speak" -> synthesize(call.argument<String>("text").orEmpty(), call.argument<String>("voice"), result)
                    "voices" -> {
                        val engine = speechEngine
                        result.success(if (speechReady && engine != null) {
                            engine.voices.orEmpty().filter {
                                it.locale.language == "ru" && !it.isNetworkConnectionRequired
                            }.map { it.name }.distinct().sorted()
                        } else emptyList<String>())
                    }
                    "prepare" -> {
                        prepareSpeech()
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "esp32toy/owner_keys")
            .setMethodCallHandler { call, result ->
                val id = call.argument<String>("id")
                if (id.isNullOrEmpty()) {
                    result.error("invalid_device", null, null)
                    return@setMethodCallHandler
                }
                try {
                    val store = getSharedPreferences("ble_owner_keys", MODE_PRIVATE)
                    when (call.method) {
                        "read" -> {
                            val stored = store.getString(id, null)
                            result.success(stored?.let { decryptOwnerKey(it) })
                        }
                        "delete" -> {
                            check(store.edit().remove(id).commit())
                            result.success(null)
                        }
                        "write" -> {
                            val key = requireNotNull(call.argument<String>("key"))
                            val saved = store.edit().putString(id, encryptOwnerKey(key)).commit()
                            check(saved)
                            result.success(null)
                        }
                        else -> result.notImplemented()
                    }
                } catch (_: Exception) {
                    result.error("owner_key_storage", null, null)
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "esp32toy/recording")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "stop" -> {
                        stopRecordingPlayback()
                        result.success(null)
                    }
                    "play" -> {
                        val wav = call.arguments as? ByteArray
                        if (wav == null || wav.size !in 46..160044) {
                            result.error("invalid_recording", null, null)
                            return@setMethodCallHandler
                        }
                        try {
                            stopRecordingPlayback()
                            val file = File.createTempFile("board-recording-", ".wav", cacheDir)
                            recordingFile = file
                            file.writeBytes(wav)
                            val player = MediaPlayer()
                            recordingPlayer = player
                            player.setDataSource(file.path)
                            player.setOnPreparedListener { it.start() }
                            player.setOnCompletionListener { stopRecordingPlayback() }
                            player.setOnErrorListener { _, _, _ ->
                                stopRecordingPlayback()
                                true
                            }
                            player.prepareAsync()
                            result.success(null)
                        } catch (_: Exception) {
                            stopRecordingPlayback()
                            result.error("recording_playback", null, null)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "esp32toy/android")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "sdkInt" -> result.success(Build.VERSION.SDK_INT)
                    else -> result.notImplemented()
                }
            }
    }

    private fun storageKey(): SecretKey {
        val alias = "esp32toy.ble.owner"
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        val existing = store.getKey(alias, null) as? SecretKey
        if (existing != null) return existing
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
            .apply {
                init(KeyGenParameterSpec.Builder(
                    alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT
                ).setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                    .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE).build())
            }.generateKey()
    }

    private fun encryptOwnerKey(key: String): String {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, storageKey())
        val payload = cipher.iv + cipher.doFinal(key.toByteArray(Charsets.UTF_8))
        return Base64.encodeToString(payload, Base64.NO_WRAP)
    }

    private fun decryptOwnerKey(stored: String): String {
        val payload = Base64.decode(stored, Base64.NO_WRAP)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, storageKey(), GCMParameterSpec(128, payload, 0, 12))
        return cipher.doFinal(payload, 12, payload.size - 12).toString(Charsets.UTF_8)
    }
}
