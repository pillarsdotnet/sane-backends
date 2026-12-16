/* Regression test for the descriptor leaks across sane_init()/sane_exit().
 *
 * Loops sane_init()/sane_get_devices()/sane_exit() and reports the process's
 * open descriptor count after each cycle, broken down by kind. No scanner and
 * no sane_open() are needed: enumeration alone is enough, which is the whole
 * reason the bug went unnoticed - a client that only lists devices leaks.
 *
 * Usage: fd-leak [cycles] [allowed growth] [dump]
 *
 * EXITS NON-ZERO WHEN IT LEAKS, so it can gate a build. Growth is measured
 * from the END OF THE FIRST CYCLE rather than from process start, because a
 * first sane_init() legitimately opens things it then keeps: config file
 * caches and the like. A per-cycle leak still shows up between cycle 1 and
 * cycle N, so discounting the first costs nothing and avoids failing a build
 * over a one-time allocation.
 *
 * It started life as the reproducer for issue 788, where the count rose by
 * about 86 a cycle: one eventfd and one timerfd for each of the 41 backends
 * that called sanei_usb_init() without a matching sanei_usb_exit(). Upstream
 * fixed that as 5419332a. What remained was four camera backends holding a
 * tty or a FILE*, at one descriptor each. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <dirent.h>
#include <unistd.h>
#include <sane/sane.h>

static int count_fds(int *eventfd, int *timerfd, int *other)
{
    DIR *d = opendir("/proc/self/fd");
    struct dirent *e;
    int n = 0;
    char path[512], target[512];
    *eventfd = *timerfd = *other = 0;
    if (!d) return -1;
    while ((e = readdir(d))) {
        if (e->d_name[0] == '.') continue;
        n++;
        snprintf(path, sizeof path, "/proc/self/fd/%s", e->d_name);
        ssize_t len = readlink(path, target, sizeof target - 1);
        if (len < 0) continue;
        target[len] = '\0';
        if (strstr(target, "eventfd")) (*eventfd)++;
        else if (strstr(target, "timerfd")) (*timerfd)++;
        else (*other)++;
    }
    closedir(d);
    return n - 1; /* the opendir fd itself */
}

int main(int argc, char **argv)
{
    int iterations = (argc > 1) ? atoi(argv[1]) : 10;
    int allowed = (argc > 2) ? atoi(argv[2]) : 0;
    int ev, tm, ot, base = 0, after_first = 0;
    const SANE_Device **list;
    SANE_Int version;

    count_fds(&ev, &tm, &ot);
    printf("  %-6s %6s %9s %8s %7s\n", "cycle", "fds", "eventfd", "timerfd", "other");
    for (int i = 0; i <= iterations; i++) {
        if (i > 0) {
            if (sane_init(&version, NULL) != SANE_STATUS_GOOD) {
                fprintf(stderr, "sane_init failed\n");
                return 1;
            }
            sane_get_devices(&list, SANE_FALSE);
            sane_exit();
        }
        int n = count_fds(&ev, &tm, &ot);
        if (i == 0) base = n;
        if (i == 1) after_first = n;
        printf("  %-6d %6d %9d %8d %7d\n", i, n, ev, tm, ot);
    }
    int n = count_fds(&ev, &tm, &ot);

    if (iterations < 2) {
        fprintf(stderr, "need at least 2 cycles to measure growth\n");
        return 2;
    }

    int measured = iterations - 1;             /* the first is the baseline */
    int growth = n - after_first;
    printf("  first cycle: %+d descriptors (one-time, not counted)\n",
           after_first - base);
    printf("  net: %+d descriptors over %d further cycles (%.2f per cycle)\n",
           growth, measured, (double) growth / measured);

    if (growth > allowed) {
        fprintf(stderr,
                "FAIL: leaked %d descriptors over %d cycles, allowed %d\n",
                growth, measured, allowed);
        return 1;
    }
    printf("  PASS: no growth beyond the %d allowed\n", allowed);
    return 0;
}
