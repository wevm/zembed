// Release one private stdout pipe per child behind a common start gate.
#define _GNU_SOURCE
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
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
    if (argc != 5) return 2;
    int n = atoi(argv[1]), gate[2], out[50][2];
    if (n < 1 || n > 50 || pipe2(gate, O_CLOEXEC)) return 2;
    char *args[] = {argv[2], "-c", argv[3], NULL};
    char *env[] = {"LC_ALL=C", "PATH=/usr/bin:/bin", "HOME=.", NULL};
    for (int i = 0; i < n; i++) {
        if (pipe2(out[i], O_CLOEXEC)) return 3;
        pid_t pid = fork();
        if (pid < 0) return 3;
        if (!pid) {
            char b;
            close(gate[1]);
            alarm(5);
            if (dup2(out[i][1], 1) < 0 || read(gate[0], &b, 1) != 0) _exit(126);
            execve(args[0], args, env);
            _exit(127);
        }
        close(out[i][1]);
    }
    long user = 0, system = 0, peak = 0;
    int errors = 0;
    long long start = now();
    close(gate[1]);
    for (int i = 0; i < n; i++) {
        struct rusage r;
        int status;
        if (wait4(-1, &status, 0, &r) < 0) return 4;
        errors += !WIFEXITED(status) || WEXITSTATUS(status) != 0;
        user += r.ru_utime.tv_sec * 1000000L + r.ru_utime.tv_usec;
        system += r.ru_stime.tv_sec * 1000000L + r.ru_stime.tv_usec;
        if (r.ru_maxrss > peak) peak = r.ru_maxrss;
    }
    long long elapsed = now() - start;
    for (int i = 0; i < n; i++) {
        char buf[128];
        ssize_t len = read(out[i][0], buf, sizeof buf);
        errors += len != (ssize_t)strlen(argv[4]) || memcmp(buf, argv[4], len) != 0;
        close(out[i][0]);
    }
    printf("%lld %ld %ld %ld %d\n", elapsed, user, system, peak, errors);
}
