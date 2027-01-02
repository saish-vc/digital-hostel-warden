package com.example.student_app

import android.Manifest
import android.app.Activity
import android.content.pm.PackageManager
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Flutter MethodChannel for the on-device TinyASR engine.
 *
 * Dart -> Android commands: isAvailable, start, stop, cancel, release.
 * Android -> Dart events: onPartial, onDone, onError (all carry a string).
 * Runtime microphone permission is requested in [start] and held only while
 * the sheet is open; the audio itself never leaves the device.
 */
class TinyAsrChannel(
    private val activity: Activity,
    messenger: BinaryMessenger,
) : MethodChannel.MethodCallHandler {
    private data class PendingStart(val language: String, val result: MethodChannel.Result)

    private val channel = MethodChannel(messenger, CHANNEL_NAME)
    private val engine = TinyAsrSpeechEngine(
        activity,
        object : TinyAsrSpeechEngine.Events {
            override fun onPartial(text: String) {
                channel.invokeMethod("onPartial", text)
            }

            override fun onDone(text: String) {
                channel.invokeMethod("onDone", text)
            }

            override fun onError(code: String) {
                channel.invokeMethod("onError", code)
            }
        },
    )
    private var pendingStart: PendingStart? = null

    fun register() {
        channel.setMethodCallHandler(this)
    }

    fun dispose() {
        cancelPendingStart()
        engine.shutdown()
        channel.setMethodCallHandler(null)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "isAvailable" -> result.success(engine.isAvailable())
            "start" -> handleStart(call, result)
            "stop" -> {
                engine.stop()
                result.success(true)
            }
            "cancel" -> {
                cancelPendingStart()
                engine.cancel()
                result.success(true)
            }
            "release" -> {
                cancelPendingStart()
                engine.release()
                result.success(true)
            }
            else -> result.notImplemented()
        }
    }

    private fun handleStart(call: MethodCall, result: MethodChannel.Result) {
        if (pendingStart != null) {
            result.error("busy", "Voice input is already starting", null)
            return
        }
        val requested = call.argument<String>("language") ?: "en"
        val language = if (requested.lowercase().startsWith("hi")) "hi" else "en"

        if (activity.checkSelfPermission(Manifest.permission.RECORD_AUDIO) ==
            PackageManager.PERMISSION_GRANTED
        ) {
            beginStart(language, result)
        } else {
            pendingStart = PendingStart(language, result)
            activity.requestPermissions(
                arrayOf(Manifest.permission.RECORD_AUDIO),
                PERMISSION_REQUEST_CODE,
            )
        }
    }

    private fun beginStart(language: String, result: MethodChannel.Result) {
        engine.start(language) { errorCode ->
            if (errorCode == null) {
                result.success(true)
            } else {
                result.error(errorCode, errorCode, null)
            }
        }
    }

    fun onRequestPermissionsResult(requestCode: Int, grantResults: IntArray) {
        if (requestCode != PERMISSION_REQUEST_CODE) return
        val pending = pendingStart ?: return
        pendingStart = null
        val granted = grantResults.isNotEmpty() &&
            grantResults[0] == PackageManager.PERMISSION_GRANTED
        if (granted) {
            beginStart(pending.language, pending.result)
        } else {
            pending.result.error("permission_denied", "permission_denied", null)
        }
    }

    private fun cancelPendingStart() {
        val pending = pendingStart ?: return
        pendingStart = null
        pending.result.error("cancelled", "cancelled", null)
    }

    companion object {
        const val CHANNEL_NAME = "hostelguard/tiny_asr"
        private const val PERMISSION_REQUEST_CODE = 42071
    }
}
