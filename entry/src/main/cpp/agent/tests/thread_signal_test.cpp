#ifdef NDEBUG
#undef NDEBUG
#endif
#include "embed/thread_signal_policy.h"
#include <cassert>
#include <cerrno>
#include <iostream>
#include <thread>
#include <unistd.h>

static bool Blocked()
{
    sigset_t mask;
    assert(pthread_sigmask(SIG_SETMASK, nullptr, &mask) == 0);
    return sigismember(&mask, SIGPIPE) == 1;
}

static void BrokenPipeReturnsError()
{
    assert(Blocked());
    int ends[2];
    assert(pipe(ends) == 0);
    assert(close(ends[0]) == 0);
    errno = 0;
    assert(write(ends[1], "x", 1) == -1 && errno == EPIPE);
    assert(close(ends[1]) == 0);
    sigset_t pending;
    assert(sigpending(&pending) == 0);
    assert(sigismember(&pending, SIGPIPE) == 1);
    // Never unblock the pending signal. The dedicated thread exits normally.
}

int main()
{
    // This standalone test process intentionally uses the default fatal action.
    struct sigaction original{};
    original.sa_handler = SIG_DFL;
    sigemptyset(&original.sa_mask);
    assert(sigaction(SIGPIPE, &original, nullptr) == 0);
    sigset_t signal;
    sigemptyset(&signal);
    sigaddset(&signal, SIGPIPE);
    assert(pthread_sigmask(SIG_UNBLOCK, &signal, nullptr) == 0);
    assert(!Blocked());
    std::thread node([] {
        assert(hdcagent::embed::BlockNodeThreadSigpipe() == 0);
        std::thread worker([] { BrokenPipeReturnsError(); });
        worker.join();
        BrokenPipeReturnsError();
    });
    node.join();
    assert(!Blocked());
    struct sigaction after{};
    assert(sigaction(SIGPIPE, nullptr, &after) == 0);
    assert(after.sa_handler == SIG_DFL);
    std::cout << "SIGPIPE thread block/inheritance/EPIPE/global handler isolation passed\n";
}
