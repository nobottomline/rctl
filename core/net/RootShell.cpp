// Root PTY shell lifecycle shared by every terminal transport. See RootShell.h.
#include "net/RootShell.h"
#include <atomic>
#include <cerrno>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <malloc/malloc.h>
#include <stdlib.h>
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <termios.h>
#include <unistd.h>
#include <util.h>
// Last: the rootless libroot header must not shadow the C library declarations.
#include "platform/Paths.h"

namespace {
std::atomic<unsigned> liveShells{0};

void setFlag(int fd, int get, int set, int flag) {
    int flags = fcntl(fd, get, 0);
    if (flags >= 0) (void)fcntl(fd, set, flags | flag);
}
}

extern "C" pid_t rctl_root_shell_spawn(uint16_t cols, uint16_t rows, int *pty_fd) {
    if (!pty_fd) return -1;
    *pty_fd = -1;
    // Resolve jailbreak paths, and build the child's environment and argv in
    // the parent, before forking the threaded daemon: after fork only
    // async-signal-safe calls may run here (a malloc in the child can deadlock
    // on the heap lock held by another daemon thread and leave a forked daemon
    // twin behind), so the child only closes fds, chdirs, and execve's.
    const char *shell = RCTL_ROOT_PATH("/bin/sh");
    if (!shell || access(shell, X_OK) != 0) return -1;
    struct winsize ws;
    memset(&ws, 0, sizeof(ws));
    ws.ws_col = cols ? cols : 100;
    ws.ws_row = rows ? rows : 30;
    const char *bins[] = {
        RCTL_ROOT_PATH("/usr/local/bin"), RCTL_ROOT_PATH("/usr/bin"),
        RCTL_ROOT_PATH("/bin"), RCTL_ROOT_PATH("/usr/sbin"), RCTL_ROOT_PATH("/sbin"),
        "/usr/bin", "/bin", "/usr/sbin", "/sbin",
    };
    size_t path_len = sizeof("PATH=");
    for (const char *bin : bins) path_len += strlen(bin) + 1;
    char *path_kv = (char *)malloc(path_len);
    size_t shell_kv_len = strlen(shell) + sizeof("SHELL=");
    char *shell_kv = (char *)malloc(shell_kv_len);
    if (!path_kv || !shell_kv) {
        free(path_kv);
        free(shell_kv);
        return -1;
    }
    snprintf(path_kv, path_len, "PATH=");
    size_t off = strlen(path_kv);
    for (size_t i = 0; i < sizeof(bins) / sizeof(bins[0]); i++) {
        off += (size_t)snprintf(path_kv + off, path_len - off, "%s%s", i ? ":" : "", bins[i]);
    }
    snprintf(shell_kv, shell_kv_len, "SHELL=%s", shell);
    const char *env_kv[] = {
        "TERM=xterm-256color", "HOME=/var/root", "USER=root", "LOGNAME=root",
        shell_kv, path_kv, "PS1=${PWD} # ", NULL,
    };
    char *argv[] = { (char *)"sh", (char *)"-i", NULL };
    // getdtablesize in the parent keeps the child strictly async-signal-safe.
    int maxFD = getdtablesize();
    int master = -1;
    pid_t pid = forkpty(&master, NULL, NULL, &ws);
    if (pid < 0) {
        free(path_kv);
        free(shell_kv);
        return -1;
    }
    if (pid == 0) {
        // Only async-signal-safe calls after fork in this multithreaded daemon.
        for (int i = 3; i < maxFD; i++) close(i);
        (void)chdir("/var/root");
        execve(shell, argv, (char *const *)env_kv);
        _exit(127);
    }
    free(path_kv);
    free(shell_kv);
    setFlag(master, F_GETFD, F_SETFD, FD_CLOEXEC);
    setFlag(master, F_GETFL, F_SETFL, O_NONBLOCK);
    *pty_fd = master;
    return pid;
}

extern "C" int rctl_root_shell_end(pid_t child) {
    if (child <= 0) return -1;
    // forkpty/login_tty made the child a session and group leader. Until it is
    // reaped its zombie keeps the id, so the group signal cannot reach a
    // reused process group.
    kill(-child, SIGHUP);
    kill(child, SIGHUP);
    int status = 0;
    for (int i = 0; i < 15; i++) {
        pid_t rc = waitpid(child, &status, WNOHANG);
        if (rc == child) return status;
        if (rc < 0 && errno == ECHILD) return -1;
        usleep(10000);
    }
    kill(-child, SIGKILL);
    kill(child, SIGKILL);
    for (;;) {
        pid_t rc = waitpid(child, &status, 0);
        if (rc == child) return status;
        if (rc < 0 && errno != EINTR) return -1;
    }
}

extern "C" bool rctl_root_shell_reserve(bool enforce) {
    unsigned current = liveShells.load();
    for (;;) {
        if (enforce && current >= RCTL_ROOT_SHELL_LIMIT) return false;
        if (liveShells.compare_exchange_weak(current, current + 1)) return true;
    }
}

extern "C" void rctl_root_shell_release(void) {
    unsigned current = liveShells.load();
    while (current > 0 && !liveShells.compare_exchange_weak(current, current - 1)) {}
}

extern "C" unsigned rctl_root_shell_count(void) { return liveShells.load(); }
