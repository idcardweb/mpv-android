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
// Protect handle users from concurrent creation and destruction.
extern std::mutex g_mpv_mutex;
