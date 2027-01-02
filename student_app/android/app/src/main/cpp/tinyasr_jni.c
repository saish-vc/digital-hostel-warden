/*
 * JNI bridge between the Android TinyASR engine and the upstream TinyASR C API.
 *
 * Upstream TinyASR (https://github.com/dkaraush/tinyasr) is Apache-2.0.
 * The static Rust library is linked into libtinyasr_jni.so at build time; see
 * docs/STUDENT_VOICE_ASSISTANT.md for the rebuild commands.
 *
 * Models are loaded straight from the APK's uncompressed assets, so the app
 * never copies or stores a second copy of the speech packs on the device.
 *
 * The package name com.example.student_app contains an underscore, so the JNI
 * symbol prefix is Java_com_example_student_1app_*.
 */
#define _GNU_SOURCE

#include <android/asset_manager.h>
#include <android/asset_manager_jni.h>
#include <jni.h>
#include <sched.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "tinyasr.h"

#define TINYASR_MAX_WORKER_THREADS 4

typedef struct {
    AAsset *asset;
    const uint8_t *data;
    uint8_t *owned;
    size_t size;
} AssetData;

static void throw_illegal_state(JNIEnv *env, const char *message) {
    jclass cls = (*env)->FindClass(env, "java/lang/IllegalStateException");
    if (cls != NULL) {
        (*env)->ThrowNew(env, cls, message != NULL ? message : "tinyasr failed");
    }
}

static jbyteArray json_to_utf8_bytes(JNIEnv *env, const char *json) {
    const char *safe = json != NULL ? json : "[]";
    size_t len = strlen(safe);
    jbyteArray out = (*env)->NewByteArray(env, (jsize)len);
    if (out == NULL) {
        return NULL;
    }
    (*env)->SetByteArrayRegion(env, out, 0, (jsize)len, (const jbyte *)safe);
    return out;
}

/* Prefer the phone's fast CPU cluster, as recommended by tinyasr.h. */
static int pin_to_big_cores(void) {
    int cap[CPU_SETSIZE];
    int n = 0;
    int max = 0;
    int big = 0;

    for (; n < CPU_SETSIZE; n++) {
        char path[64];
        snprintf(path, sizeof path, "/sys/devices/system/cpu/cpu%d/cpu_capacity", n);
        FILE *f = fopen(path, "r");
        if (f == NULL) {
            break;
        }
        if (fscanf(f, "%d", &cap[n]) != 1) {
            cap[n] = 0;
        }
        fclose(f);
        if (cap[n] > max) {
            max = cap[n];
        }
    }

    cpu_set_t set;
    CPU_ZERO(&set);
    for (int i = 0; i < n; i++) {
        if (max > 0 && cap[i] * 10 >= max * 9) {
            CPU_SET(i, &set);
            big++;
        }
    }
    if (big > 0) {
        sched_setaffinity(0, sizeof set, &set);
    }
    return big;
}

static int read_asset(
    AAssetManager *manager,
    const char *path,
    AssetData *out,
    char *err,
    size_t err_len
) {
    memset(out, 0, sizeof *out);
    AAsset *asset = AAssetManager_open(manager, path, AASSET_MODE_BUFFER);
    if (asset == NULL) {
        snprintf(err, err_len, "could not open bundled speech model: %s", path);
        return 0;
    }

    off64_t length = AAsset_getLength64(asset);
    if (length <= 0) {
        AAsset_close(asset);
        snprintf(err, err_len, "bundled speech model is empty: %s", path);
        return 0;
    }

    const void *buffer = AAsset_getBuffer(asset);
    if (buffer != NULL) {
        out->asset = asset;
        out->data = (const uint8_t *)buffer;
        out->size = (size_t)length;
        return 1;
    }

    /* Compressed assets have no direct buffer; read once into memory. */
    AAsset_close(asset);
    asset = AAssetManager_open(manager, path, AASSET_MODE_STREAMING);
    if (asset == NULL) {
        snprintf(err, err_len, "could not open bundled speech model: %s", path);
        return 0;
    }

    uint8_t *memory = (uint8_t *)malloc((size_t)length);
    if (memory == NULL) {
        AAsset_close(asset);
        snprintf(err, err_len, "not enough memory for bundled speech model: %s", path);
        return 0;
    }

    size_t got = 0;
    while (got < (size_t)length) {
        int n = AAsset_read(asset, memory + got, (size_t)length - got);
        if (n <= 0) {
            break;
        }
        got += (size_t)n;
    }
    AAsset_close(asset);
    if (got != (size_t)length) {
        free(memory);
        snprintf(err, err_len, "could not read bundled speech model: %s", path);
        return 0;
    }

    out->owned = memory;
    out->data = memory;
    out->size = (size_t)length;
    return 1;
}

static void free_asset(AssetData *asset) {
    if (asset->asset != NULL) {
        AAsset_close(asset->asset);
        asset->asset = NULL;
    }
    if (asset->owned != NULL) {
        free(asset->owned);
        asset->owned = NULL;
    }
    asset->data = NULL;
    asset->size = 0;
}

JNIEXPORT jint JNICALL
Java_com_example_student_1app_TinyAsrNative_nativeVersion(JNIEnv *env, jobject thiz) {
    (void)env;
    (void)thiz;
    return (jint)tinyasr_version();
}

JNIEXPORT jlong JNICALL
Java_com_example_student_1app_TinyAsrNative_nativeLoadAssets(
    JNIEnv *env,
    jobject thiz,
    jobject asset_manager,
    jstring asr_asset,
    jstring vad_asset,
    jint max_threads
) {
    (void)thiz;
    if (asset_manager == NULL || asr_asset == NULL || vad_asset == NULL) {
        throw_illegal_state(env, "missing model asset");
        return 0;
    }

    AAssetManager *manager = AAssetManager_fromJava(env, asset_manager);
    if (manager == NULL) {
        throw_illegal_state(env, "could not access app assets");
        return 0;
    }

    const char *asr_path = (*env)->GetStringUTFChars(env, asr_asset, NULL);
    const char *vad_path = (*env)->GetStringUTFChars(env, vad_asset, NULL);
    if (asr_path == NULL || vad_path == NULL) {
        if (asr_path != NULL) {
            (*env)->ReleaseStringUTFChars(env, asr_asset, asr_path);
        }
        if (vad_path != NULL) {
            (*env)->ReleaseStringUTFChars(env, vad_asset, vad_path);
        }
        return 0;
    }

    char err[512];
    err[0] = '\0';
    AssetData asr;
    AssetData vad;
    memset(&asr, 0, sizeof asr);
    memset(&vad, 0, sizeof vad);

    tinyasr_models *models = NULL;
    if (read_asset(manager, asr_path, &asr, err, sizeof err) &&
        read_asset(manager, vad_path, &vad, err, sizeof err)) {
        int big_cores = pin_to_big_cores();
        models = tinyasr_load(asr.data, asr.size, vad.data, vad.size, err, sizeof err);
        if (models != NULL) {
            int threads = big_cores > 0 ? big_cores : (int)max_threads;
            if (threads < 1) {
                threads = 1;
            }
            if (threads > TINYASR_MAX_WORKER_THREADS) {
                threads = TINYASR_MAX_WORKER_THREADS;
            }
            tinyasr_set_threads(models, (uint32_t)threads);
        }
    }

    free_asset(&asr);
    free_asset(&vad);
    (*env)->ReleaseStringUTFChars(env, asr_asset, asr_path);
    (*env)->ReleaseStringUTFChars(env, vad_asset, vad_path);

    if (models == NULL) {
        throw_illegal_state(env, err[0] != '\0' ? err : "could not load the speech model");
        return 0;
    }
    return (jlong)(intptr_t)models;
}

JNIEXPORT jlong JNICALL
Java_com_example_student_1app_TinyAsrNative_nativeSessionNew(
    JNIEnv *env,
    jobject thiz,
    jlong models_handle,
    jstring language
) {
    (void)thiz;
    if (models_handle == 0 || language == NULL) {
        throw_illegal_state(env, "missing speech model or language");
        return 0;
    }

    const char *lang = (*env)->GetStringUTFChars(env, language, NULL);
    if (lang == NULL) {
        return 0;
    }

    char err[512];
    err[0] = '\0';
    tinyasr_session *session =
        tinyasr_session_new((const tinyasr_models *)(intptr_t)models_handle, lang, NULL, 0, 0, err, sizeof err);

    (*env)->ReleaseStringUTFChars(env, language, lang);

    if (session == NULL) {
        throw_illegal_state(env, err[0] != '\0' ? err : "could not start speech recognition");
        return 0;
    }
    return (jlong)(intptr_t)session;
}

JNIEXPORT jbyteArray JNICALL
Java_com_example_student_1app_TinyAsrNative_nativePush(
    JNIEnv *env,
    jobject thiz,
    jlong session_handle,
    jfloatArray pcm
) {
    (void)thiz;
    if (session_handle == 0 || pcm == NULL) {
        return json_to_utf8_bytes(env, "[]");
    }

    jsize count = (*env)->GetArrayLength(env, pcm);
    jfloat *samples = (*env)->GetFloatArrayElements(env, pcm, NULL);
    if (samples == NULL) {
        return NULL;
    }

    const char *json = tinyasr_session_push(
        (tinyasr_session *)(intptr_t)session_handle, samples, (size_t)count
    );
    (*env)->ReleaseFloatArrayElements(env, pcm, samples, JNI_ABORT);

    return json_to_utf8_bytes(env, json);
}

JNIEXPORT jbyteArray JNICALL
Java_com_example_student_1app_TinyAsrNative_nativeFinish(
    JNIEnv *env,
    jobject thiz,
    jlong session_handle
) {
    (void)thiz;
    if (session_handle == 0) {
        return json_to_utf8_bytes(env, "[]");
    }
    const char *json = tinyasr_session_finish((tinyasr_session *)(intptr_t)session_handle);
    return json_to_utf8_bytes(env, json);
}

JNIEXPORT void JNICALL
Java_com_example_student_1app_TinyAsrNative_nativeSessionFree(
    JNIEnv *env,
    jobject thiz,
    jlong session_handle
) {
    (void)env;
    (void)thiz;
    if (session_handle != 0) {
        tinyasr_session_free((tinyasr_session *)(intptr_t)session_handle);
    }
}

JNIEXPORT void JNICALL
Java_com_example_student_1app_TinyAsrNative_nativeFreeModels(
    JNIEnv *env,
    jobject thiz,
    jlong models_handle
) {
    (void)env;
    (void)thiz;
    if (models_handle != 0) {
        tinyasr_free((tinyasr_models *)(intptr_t)models_handle);
    }
}
