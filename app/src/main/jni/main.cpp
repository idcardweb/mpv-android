#include <jni.h>
#include <stdio.h>
#include <string.h>
#include <locale.h>
#include <atomic>
#include <condition_variable>
#include <chrono>
#include <cstdint>
#include <future>
#include <string>
#include <utility>
#include <vector>

#include <mpv/client.h>

#include <pthread.h>

extern "C" {
    #include <libavcodec/jni.h>
#ifdef FONGMI_STATIC_PLAYER
    void fongmi_reset_core_shutdown_trace(void);
    unsigned fongmi_get_core_shutdown_trace(void);
    unsigned fongmi_get_video_stages(void);
    unsigned fongmi_get_decoder_stage(void);
    void fongmi_reset_video_stages(void);
#endif
}

#include "log.h"
#include "jni_utils.h"
#include "event.h"
#include "request.h"
#include "globals.h"
#include "stream.h"

extern "C" {
    jni_func(void, create, jobject appctx);
    jni_func(void, init);
    jni_func(jint, destroy);
    jni_func(jlong, getShutdownTrace);

    jni_func(jint, command, jobjectArray jarray);
    jni_func(jint, enqueueCommand, jlong request_id, jobjectArray jarray);
    jni_func(jint, enqueueCommandLongResult, jlong request_id,
             jstring result_key, jobjectArray jarray);
};

JavaVM *g_vm;
std::atomic<mpv_handle *> g_mpv(NULL);
std::atomic<bool> g_event_thread_started(false);
std::atomic<bool> g_shutdown_requested(false);
std::atomic<bool> g_force_shutdown(false);
std::atomic<bool> g_shutdown_complete(true);
std::condition_variable g_shutdown_condition;
std::atomic<unsigned> g_shutdown_trace{0};
std::atomic<int> g_shutdown_blocker{0};
std::mutex g_mpv_mutex;

static pthread_t event_thread_id;
static jobject global_appctx;
static constexpr int kMaxCommandArguments = 128;

static void throw_error_code(JNIEnv *env, const char *action, int result,
                            const char *detail)
{
    char message[256];
    if (detail)
        snprintf(message, sizeof(message), "%s failed (%d: %s)", action, result, detail);
    else
        snprintf(message, sizeof(message), "%s failed (%d)", action, result);
    throw_java_exception(env, message);
}

static void destroy_mpv_context()
{
    mpv_handle *context = g_mpv.exchange(NULL);
    if (!context)
        return;
    mpv_terminate_destroy(context);
}

static bool prepare_environment(JNIEnv *env, jobject appctx) {
    setlocale(LC_NUMERIC, "C");

    JavaVM *next_vm = NULL;
    jint jni_result = env->GetJavaVM(&next_vm);
    if (jni_result != JNI_OK || !next_vm) {
        throw_error_code(env, "GetJavaVM", jni_result, NULL);
        return false;
    }
    int result = av_jni_set_java_vm(next_vm, NULL);
    if (result < 0) {
        throw_error_code(env, "av_jni_set_java_vm", result, NULL);
        return false;
    }
    g_vm = next_vm;

    jobject next_appctx = env->NewGlobalRef(appctx);
    if (!next_appctx) {
        if (!env->ExceptionCheck())
            throw_java_exception(env, "failed to retain android app context");
        return false;
    }
    result = av_jni_set_android_app_ctx(next_appctx, NULL);
    if (result < 0) {
        env->DeleteGlobalRef(next_appctx);
        throw_error_code(env, "av_jni_set_android_app_ctx", result, NULL);
        return false;
    }
    if (global_appctx)
        env->DeleteGlobalRef(global_appctx);
    global_appctx = next_appctx;

    if (!init_methods_cache(env)) {
        if (!env->ExceptionCheck())
            throw_java_exception(env, "failed to initialize java method cache");
        return false;
    }
    return true;
}

jni_func(void, create, jobject appctx) {
    std::unique_lock<std::mutex> lock(g_mpv_mutex);
    if (g_shutdown_requested || !g_shutdown_complete) {
        ALOGE("native create refused: previous shutdown is incomplete");
        throw_java_exception(env, "mpv shutdown is still in progress");
        return;
    }
    if (g_mpv) {
        throw_java_exception(env, "mpv is already initialized");
        return;
    }

    if (!prepare_environment(env, appctx))
        return;

    g_mpv = mpv_create();
    if (!g_mpv) {
        throw_java_exception(env, "context init failed");
        return;
    }

    int stream_result = register_iso_stream(env, g_mpv);
    if (stream_result < 0) {
        destroy_mpv_context();
        if (!env->ExceptionCheck())
            throw_error_code(env, "register ISO stream", stream_result, NULL);
        return;
    }

    int cenc_result = register_cenc_key_callback(env, g_mpv);
    if (cenc_result < 0) {
        destroy_mpv_context();
        if (!env->ExceptionCheck())
            throw_error_code(env, "register CENC key resolver", cenc_result, NULL);
        return;
    }

    // use terminal log level but request verbose messages
    // this way --msg-level can be used to adjust later
    mpv_request_log_messages(g_mpv, "terminal-default");
    mpv_set_option_string(g_mpv, "msg-level", "all=v");
}

jni_func(void, init) {
    std::lock_guard<std::mutex> lock(g_mpv_mutex);
    if (!g_mpv) {
        throw_java_exception(env, "mpv is not created");
        return;
    }
    g_shutdown_complete = false;
    g_shutdown_trace.store(0, std::memory_order_relaxed);
#ifdef FONGMI_STATIC_PLAYER
    fongmi_reset_core_shutdown_trace();
    fongmi_reset_video_stages();
#endif
    g_shutdown_blocker.store(0, std::memory_order_relaxed);
    ALOGI("native init: shutdown completion reset");

    int result = mpv_initialize(g_mpv);
    if (result < 0) {
        throw_error_code(env, "mpv_initialize", result, mpv_error_string(result));
        destroy_mpv_context();
        return;
    }

    g_force_shutdown = false;
    std::promise<bool> attached;
    auto ready = attached.get_future();
    result = pthread_create(&event_thread_id, NULL, event_thread, &attached);
    if (result != 0) {
        throw_error_code(env, "pthread_create", result, strerror(result));
        destroy_mpv_context();
        return;
    }
    pthread_setname_np(event_thread_id, "event_thread");
    result = pthread_detach(event_thread_id);
    if (result != 0)
        ALOGE("pthread_detach failed (%d: %s)", result, strerror(result));

    // Keep requests out until the thread can dispatch their replies.
    if (!ready.get()) {
        destroy_mpv_context();
        throw_java_exception(env, "failed to attach mpv event thread to Java VM");
        return;
    }
    g_event_thread_started = true;
}

jni_func(jlong, getShutdownTrace) {
    unsigned flags = g_shutdown_trace.load(std::memory_order_relaxed);
#ifdef FONGMI_STATIC_PLAYER
    flags |= (1u << 24) | fongmi_get_core_shutdown_trace();
#endif
    auto blocker = static_cast<unsigned>(g_shutdown_blocker.load(std::memory_order_relaxed));
#ifdef FONGMI_STATIC_PLAYER
    flags |= (1u << 25) | (1u << 26) | ((fongmi_get_decoder_stage() & 15u) << 27);
    blocker |= fongmi_get_video_stages() << 8;
#endif
    return static_cast<jlong>((static_cast<uint64_t>(blocker) << 32) | flags);
}

jni_func(jint, destroy) {
    trace_shutdown(DestroyEntered);
    std::unique_lock<std::mutex> lock(g_mpv_mutex, std::defer_lock);
    if (!lock.try_lock()) {
        trace_shutdown(ContendingDestroy);
        lock.lock();
    }
    trace_shutdown(DestroyLocked);
    mpv_handle *context = g_mpv.load();
    if (!context) {
        ALOGV("mpv destroy called but it's already destroyed");
        g_shutdown_complete = true;
        return MPV_ERROR_SUCCESS;
    }

    if (!g_event_thread_started) {
        ALOGW("native destroy: no event thread; forcing context destruction");
        destroy_mpv_context();
        release_requests(env);
        g_shutdown_complete = true;
        g_shutdown_condition.notify_all();
        return MPV_ERROR_SUCCESS;
    }

    g_shutdown_complete = false;
    ALOGI("native destroy: requesting shutdown");
    int result = enqueue_shutdown(env);
    lock.unlock();
    if (result < 0)
        return result;

    // Do not let Java rebuild while the native event thread and mpv context
    // are still alive. The event thread performs the actual mpv destruction.
    std::unique_lock<std::mutex> completion_lock(g_mpv_mutex);
    const bool complete = g_shutdown_condition.wait_for(
        completion_lock, std::chrono::seconds(35),
        [] { return g_shutdown_complete.load(); });
    if (!complete) {
        trace_shutdown(WaitTimedOut);
        ALOGE("native destroy: shutdown did not complete within 35 seconds");
        return MPV_ERROR_GENERIC;
    }
    ALOGI("native destroy: shutdown fully completed");
    return MPV_ERROR_SUCCESS;
}

static int run_command(JNIEnv *env, jobjectArray jarray, uint64_t request_id,
                       const std::string *result_key) {
    std::lock_guard<std::mutex> lock(g_mpv_mutex);
    if (!check_mpv_initialized())
        return MPV_ERROR_UNINITIALIZED;

    if (!jarray)
        return MPV_ERROR_INVALID_PARAMETER;

    int len = env->GetArrayLength(jarray);
    if (len >= kMaxCommandArguments)
        return MPV_ERROR_INVALID_PARAMETER;

    std::vector<std::string> utf8_arguments(static_cast<size_t>(len));
    for (int i = 0; i < len; ++i) {
        jstring argument = (jstring)env->GetObjectArrayElement(jarray, i);
        if (!argument)
            return MPV_ERROR_INVALID_PARAMETER;
        bool converted = jstring_to_utf8(env, argument, &utf8_arguments[i]);
        env->DeleteLocalRef(argument);
        if (!converted)
            return env->ExceptionCheck() ? MPV_ERROR_NOMEM : MPV_ERROR_INVALID_PARAMETER;
    }

    int result;
    if (request_id) {
        result = result_key
            ? enqueue_command_long_result(env, request_id, *result_key,
                                          std::move(utf8_arguments))
            : enqueue_command(env, request_id, std::move(utf8_arguments));
    } else {
        std::vector<const char *> arguments(static_cast<size_t>(len) + 1, NULL);
        for (int i = 0; i < len; ++i)
            arguments[i] = utf8_arguments[i].c_str();
        result = mpv_command(g_mpv, arguments.data());
    }
    if (result < 0)
        ALOGE("%s returned error %s",
              request_id ? "mpv_command_async" : "mpv_command",
              mpv_error_string(result));

    return result;
}

jni_func(jint, command, jobjectArray jarray) {
    return run_command(env, jarray, 0, NULL);
}

jni_func(jint, enqueueCommand, jlong request_id, jobjectArray jarray) {
    if (request_id <= 0)
        return MPV_ERROR_INVALID_PARAMETER;
    return run_command(env, jarray, static_cast<uint64_t>(request_id), NULL);
}

jni_func(jint, enqueueCommandLongResult, jlong request_id, jstring result_key,
         jobjectArray jarray) {
    if (request_id <= 0 || !result_key)
        return MPV_ERROR_INVALID_PARAMETER;
    std::string utf8_result_key;
    if (!jstring_to_utf8(env, result_key, &utf8_result_key))
        return env->ExceptionCheck() ? MPV_ERROR_NOMEM : MPV_ERROR_INVALID_PARAMETER;
    if (utf8_result_key.empty())
        return MPV_ERROR_INVALID_PARAMETER;
    return run_command(env, jarray, static_cast<uint64_t>(request_id),
                       &utf8_result_key);
}
