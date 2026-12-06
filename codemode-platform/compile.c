// Runs inside an empty mount namespace. Only the linked executable leaves /tmp.
#include <fcntl.h>
#include <sys/resource.h>
#include <sys/wait.h>
#include <unistd.h>

static int command(char *const argv[]) {
    pid_t child = fork();
    if (child < 0) return 1;
    if (!child) {
        if (dup2(2, 1) < 0) _exit(1);
        execv(argv[0], argv);
        _exit(1);
    }
    int status;
    return waitpid(child, &status, 0) != child || !WIFEXITED(status) || WEXITSTATUS(status);
}

int main(void) {
    const struct rlimit processes = {64, 64};
    if (setrlimit(RLIMIT_NPROC, &processes) < 0) return 1;
    if (command((char *[]){"/roc", "build", "--jobs=1", "--no-cache", "--opt=dev",
                           "--target=x64glibc", "--output=/tmp/script.a", "/app.roc", NULL})) return 2;
    if (command((char *[]){"/zig", "ld.lld", "--threads=1", "-static", "-z", "noexecstack",
                           "/host.o", "/tmp/script.a", "-o", "/tmp/guest", NULL})) return 1;
    int fd = open("/tmp/guest", O_RDONLY);
    char buf[8192];
    ssize_t n;
    while ((n = read(fd, buf, sizeof(buf))) > 0) {
        for (ssize_t pos = 0; pos < n;) {
            ssize_t count = write(1, buf + pos, n - pos);
            if (count <= 0) return 1;
            pos += count;
        }
    }
    return n < 0;
}
