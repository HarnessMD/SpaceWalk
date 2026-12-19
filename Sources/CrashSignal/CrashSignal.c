#include "CrashSignal.h"
#include <signal.h>
#include <unistd.h>

static volatile sig_atomic_t crashPipe = -1;

static void reportCrash(int signum) {
    // Stay async-signal-safe even if the Swift runtime or allocator is damaged.
    if (crashPipe >= 0) (void)write(crashPipe, "crash\n", 6);
    signal(signum, SIG_DFL);
    raise(signum);
}

void monitorCrashes(int descriptor) {
    crashPipe = descriptor;
    if (descriptor < 0) return;
    const int signals[] = {SIGSEGV, SIGABRT, SIGILL, SIGTRAP, SIGBUS};
    for (unsigned i = 0; i < sizeof signals / sizeof signals[0]; i++)
        signal(signals[i], reportCrash);
}
