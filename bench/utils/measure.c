// Fork from a small image so wait4 does not inherit the Python driver's peak RSS.
#include <fcntl.h>
#include <stdio.h>
#include <sys/resource.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static long long ns(void) {
    struct timespec t;
    if (clock_gettime(CLOCK_MONOTONIC, &t)) _exit(2);
    return t.tv_sec * 1000000000LL + t.tv_nsec;
}

int main(int argc, char **argv) {
    if (argc < 3) return 2;
    int out = open(argv[1], O_WRONLY | O_TRUNC);
    if (out < 0) return 3;
    struct rlimit limit = {16384, 16384};
    if (setrlimit(RLIMIT_FSIZE, &limit)) return 4;
    long long start = ns();
    pid_t child = fork();
    if (child < 0) return 5;
    if (!child) {
        if (dup2(out, 1) < 0) _exit(126);
        close(out);
        alarm(5);
        execv(argv[2], argv + 2);
        _exit(127);
    }
    int status;
    struct rusage usage;
    if (wait4(child, &status, 0, &usage) != child) return 6;
    long long wall = ns() - start;
    long long cpu = (usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) * 1000000LL
        + usage.ru_utime.tv_usec + usage.ru_stime.tv_usec;
    printf("%d %lld %lld %ld %ld\n", WIFEXITED(status) ? WEXITSTATUS(status) : -WTERMSIG(status),
           wall, cpu * 1000, usage.ru_maxrss, usage.ru_minflt);
}
