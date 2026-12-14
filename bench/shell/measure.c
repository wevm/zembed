// A small fork parent keeps Python's resident pages out of the child's high water mark.
#define _GNU_SOURCE
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/resource.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static long long now(void) {
    struct timespec t;
    if (clock_gettime(CLOCK_MONOTONIC, &t)) abort();
    return t.tv_sec * 1000000000LL + t.tv_nsec;
}

int main(int argc, char **argv) {
    if (argc != 4) return 2;
    int out = atoi(argv[1]);
    char *args[] = {argv[2], "-c", argv[3], NULL};
    char *env[] = {"LC_ALL=C", "PATH=/usr/bin:/bin", "HOME=.", NULL};
    struct rusage r;
    int status;
    long long start = now();
    pid_t child = fork();
    if (child < 0) return 3;
    if (!child) {
        if (dup2(out, 1) < 0) _exit(126);
        close(out);
        alarm(3);
        execve(args[0], args, env);
        _exit(127);
    }
    while (wait4(child, &status, 0, &r) < 0) if (errno != EINTR) return 4;
    long long elapsed = now() - start;
    printf("%lld %ld %ld %ld %d\n", elapsed,
           r.ru_utime.tv_sec * 1000000L + r.ru_utime.tv_usec,
           r.ru_stime.tv_sec * 1000000L + r.ru_stime.tv_usec,
           r.ru_maxrss, WIFEXITED(status) ? WEXITSTATUS(status) : -WTERMSIG(status));
}
