// Fork after exec so the child does not inherit the shell's peak RSS.
#include <unistd.h>
#include <sys/wait.h>
int main(int argc, char **argv) {
    if (argc != 4) return 2;
    pid_t pid = fork();
    if (pid < 0) return 3;
    if (pid == 0) {
        execv(argv[1], argv + 1);
        _exit(127);
    }
    int status;
    if (waitpid(pid, &status, 0) != pid || !WIFEXITED(status)) return 4;
    return WEXITSTATUS(status);
}
