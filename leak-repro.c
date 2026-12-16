/* Minimal reproducer for sane-backends issue 788.
 * Loops sane_init()/sane_get_devices()/sane_exit() and reports the process's
 * open descriptor count after each cycle, broken down by kind. No scanner and
 * no sane_open() are needed: enumeration alone is enough. */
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
    int ev, tm, ot, base = 0;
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
        printf("  %-6d %6d %9d %8d %7d\n", i, n, ev, tm, ot);
    }
    int n = count_fds(&ev, &tm, &ot);
    printf("  net: %+d descriptors over %d cycles (%.1f per cycle)\n",
           n - base, iterations, (double)(n - base) / iterations);
    return 0;
}
