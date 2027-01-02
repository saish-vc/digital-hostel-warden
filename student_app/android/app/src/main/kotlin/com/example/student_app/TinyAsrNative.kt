package com.example.student_app

import android.content.res.AssetManager
import androidx.annotation.Keep

/**
 * Raw JNI surface for the bundled on-device TinyASR library.
 *
 * The native library is built from upstream tinyasr (Apache-2.0) and linked
 * with [tinyasr_jni.c]. All calls must happen on the engine's single worker
 * thread, never on the UI thread.
 */
@Keep
internal object TinyAsrNative {
    init {
        System.loadLibrary("tinyasr_jni")
    }

    external fun nativeVersion(): Int

    external fun nativeLoadAssets(
        assetManager: AssetManager,
        asrAsset: String,
        vadAsset: String,
        maxThreads: Int,
    ): Long

    external fun nativeSessionNew(modelsHandle: Long, language: String): Long

    external fun nativePush(sessionHandle: Long, pcm: FloatArray): ByteArray?

    external fun nativeFinish(sessionHandle: Long): ByteArray?

    external fun nativeSessionFree(sessionHandle: Long)

    external fun nativeFreeModels(modelsHandle: Long)
}
