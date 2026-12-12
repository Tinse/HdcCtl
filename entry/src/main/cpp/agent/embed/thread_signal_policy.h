// SPDX-License-Identifier: Apache-2.0
#pragma once
#include <pthread.h>
#include <signal.h>

namespace hdcagent::embed {
// Call only on the dedicated Node thread, before Node/V8/libuv create threads.
// Do not restore the mask: a broken-pipe write can leave SIGPIPE pending until
// this thread exits. This never changes another thread or the global handler.
inline int BlockNodeThreadSigpipe() noexcept
{
    sigset_t blocked;
    sigemptyset(&blocked);
    sigaddset(&blocked, SIGPIPE);
    return pthread_sigmask(SIG_BLOCK, &blocked, nullptr);
}
} // namespace hdcagent::embed
