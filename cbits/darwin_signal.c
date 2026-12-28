/*
 * Darwin kqueue EVFILT_SIGNAL watcher for akyuu mcp --http.
 *
 * On macOS with GHC's threaded RTS, SIGTERM/SIGINT can occasionally remain
 * pending on a parked OS thread until an unrelated event wakes the RTS.
 * Watching SIGTERM and SIGINT through kqueue's EVFILT_SIGNAL from a dedicated
 * safe-FFI Haskell thread wakes shutdown reliably without interfering with
 * GHC's installed signal handlers.
 */

#ifdef __APPLE__

#include <errno.h>
#include <signal.h>
#include <stddef.h>
#include <sys/event.h>
#include <unistd.h>

int akyuu_signal_watch_open(void) {
    int kq = kqueue();
    if (kq < 0) {
        return -1;
    }
    struct kevent ev[2];
    EV_SET(&ev[0], SIGTERM, EVFILT_SIGNAL, EV_ADD | EV_ENABLE | EV_CLEAR, 0, 0, NULL);
    EV_SET(&ev[1], SIGINT,  EVFILT_SIGNAL, EV_ADD | EV_ENABLE | EV_CLEAR, 0, 0, NULL);
    if (kevent(kq, ev, 2, NULL, 0, NULL) < 0) {
        close(kq);
        return -1;
    }
    return kq;
}

int akyuu_signal_watch_wait(int kq) {
    if (kq < 0) {
        return -1;
    }
    struct kevent out;
    for (;;) {
        int n = kevent(kq, NULL, 0, &out, 1, NULL);
        if (n > 0) {
            return (int)out.ident;
        }
        if (n == 0) {
            return 0;
        }
        if (errno == EINTR) {
            continue;
        }
        /* EBADF when closed by akyuu_signal_watch_close, or another error. */
        return -1;
    }
}

void akyuu_signal_watch_close(int kq) {
    if (kq >= 0) {
        close(kq);
    }
}

#else

int akyuu_signal_watch_open(void) {
    return -1;
}

int akyuu_signal_watch_wait(int kq) {
    (void)kq;
    return -1;
}

void akyuu_signal_watch_close(int kq) {
    (void)kq;
}

#endif
