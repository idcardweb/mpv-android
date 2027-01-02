#pragma once

#include <atomic>
#include <condition_variable>
#include <mutex>

extern JavaVM *g_vm;
extern std::atomic<mpv_handle *> g_mpv;
extern std::atomic<bool> g_event_thread_started;
extern std::atomic<bool> g_shutdown_requested;
extern std::atomic<bool> g_force_shutdown;
// Set only after the native event thread has completed mpv destruction.
extern std::atomic<bool> g_shutdown_complete;
extern std::condition_variable g_shutdown_condition;
// Monotonic milestones per initialized session, readable without either lock.
enum ShutdownTrace : unsigned {
    DestroyEntered = 1u << 0, DestroyLocked = 1u << 1,
    QuitQueued = 1u << 2, QuitBehindRequest = 1u << 3,
    QuitSubmitting = 1u << 4, QuitSubmitted = 1u << 5, QuitReply = 1u << 6,
    ShutdownEvent = 1u << 7, ForceShutdown = 1u << 8,
    CoreDestroyBegin = 1u << 9, CoreDestroyEnd = 1u << 10,
    RequestsReleased = 1u << 11, WaitTimedOut = 1u << 12,
    ShutdownNotified = 1u << 13,
    QuitSubmitFailed = 1u << 16,
    QuitReplyFailed = 1u << 17, ContendingDestroy = 1u << 18,
};
extern std::atomic<unsigned> g_shutdown_trace;
extern std::atomic<int> g_shutdown_blocker;
inline void trace_shutdown(ShutdownTrace flag) {
    g_shutdown_trace.fetch_or(flag, std::memory_order_relaxed);
}
// Protect handle users from concurrent creation and destruction.
extern std::mutex g_mpv_mutex;
