// Controller terminal v1. See ControllerTerminal.h.
#include "net/ControllerTerminal.h"
#include "net/RootShell.h"
#include <cerrno>
#include <climits>
#include <cstring>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <termios.h>
#include <unistd.h>

namespace rctl::terminal {
namespace {

bool validSize(unsigned cols, unsigned rows) { return cols >= 20 && cols <= 500 && rows >= 5 && rows <= 200; }

void setSize(int fd, uint16_t cols, uint16_t rows) {
    struct winsize size {};
    size.ws_col = cols;
    size.ws_row = rows;
    (void)ioctl(fd, TIOCSWINSZ, &size);
}

// True once the shell has exited, without reaping it: the zombie keeps its pid
// and process group id reserved until rctl_root_shell_end signals and reaps.
bool shellExited(pid_t pid) {
    siginfo_t info {};
    return waitid(P_PID, (id_t)pid, &info, WEXITED | WNOHANG | WNOWAIT) == 0 && info.si_pid == pid;
}

} // namespace

const char *parse(const uint8_t *bytes, size_t length, FrameKind &kind, uint16_t &cols, uint16_t &rows) {
    if (!bytes || length == 0) return "invalid_frame";
    if (bytes[0] == 1) {
        if (length - 1 > frameBytes) return "invalid_frame";
        kind = FrameKind::Input;
        return nullptr;
    }
    if (bytes[0] == 2) {
        if (length != 5) return "invalid_frame";
        cols = uint16_t((bytes[1] << 8) | bytes[2]);
        rows = uint16_t((bytes[3] << 8) | bytes[4]);
        if (!validSize(cols, rows)) return "invalid_frame";
        kind = FrameKind::Resize;
        return nullptr;
    }
    return "invalid_frame";
}

Terminal::Terminal(std::shared_ptr<Sink> output) : sink(std::move(output)) {
    if (pipe(wakePipe) == 0) {
        for (int fd : wakePipe) {
            fcntl(fd, F_SETFD, FD_CLOEXEC);
            fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
        }
    } else {
        wakePipe[0] = wakePipe[1] = -1;
    }
}

Terminal::~Terminal() {
    close();
    for (int fd : wakePipe) if (fd >= 0) ::close(fd);
}

void Terminal::wake() {
    if (wakePipe[1] < 0) return;
    const uint8_t byte = 1;
    (void)write(wakePipe[1], &byte, 1);
}

const char *Terminal::open(uint16_t cols, uint16_t rows) {
    std::lock_guard<std::mutex> serial(lifecycle);
    if (retired) return "operation_unavailable";
    {
        std::lock_guard<std::mutex> lock(mutex);
        if (running) return "terminal_already_open";
    }
    // A shell that exited on its own has already been reaped by its thread.
    if (worker.joinable()) worker.join();
    if (wakePipe[0] < 0 || !validSize(cols, rows)) return "operation_failed";
    if (!rctl_root_shell_reserve(true)) return "terminal_limit";
    int pty = -1;
    pid_t pid = rctl_root_shell_spawn(cols, rows, &pty);
    if (pid < 0) {
        rctl_root_shell_release();
        return "operation_failed";
    }
    {
        std::lock_guard<std::mutex> lock(mutex);
        running = true;
        stopping = exited = false;
        exitStatus = -1;
        master = pty;
        child = pid;
        pendingInput.clear();
    }
    worker = std::thread(&Terminal::run, this, pty, pid);
    return nullptr;
}

const char *Terminal::resize(uint16_t cols, uint16_t rows) {
    std::lock_guard<std::mutex> lock(mutex);
    if (!running || master < 0) return "terminal_not_open";
    setSize(master, cols, rows);
    return nullptr;
}

void Terminal::retire() {
    {
        std::lock_guard<std::mutex> serial(lifecycle);
        retired = true;
    }
    close();
}

void Terminal::close() {
    std::lock_guard<std::mutex> serial(lifecycle);
    {
        std::lock_guard<std::mutex> lock(mutex);
        if (!running && !worker.joinable()) return;
        stopping = true;
    }
    wake();
    if (worker.joinable()) worker.join();
    std::lock_guard<std::mutex> lock(mutex);
    stopping = false;
}

nlohmann::json Terminal::status() {
    std::lock_guard<std::mutex> lock(mutex);
    return {{"open", running}, {"exit", exited && exitStatus >= 0 ? nlohmann::json(exitStatus) : nlohmann::json(nullptr)}};
}

void Terminal::input(const uint8_t *bytes, size_t length, bool binary) {
    if (!binary) return;   // text from the controller is ignored
    FrameKind kind;
    uint16_t cols = 0, rows = 0;
    if (parse(bytes, length, kind, cols, rows)) return;   // invalid frames are dropped
    std::lock_guard<std::mutex> lock(mutex);
    if (!running || master < 0) return;
    if (kind == FrameKind::Resize) { setSize(master, cols, rows); return; }
    if (length == 1) return;   // empty input is a no-op
    // Bounded: a shell that stops reading its input loses keystrokes instead
    // of growing the daemon without limit.
    if (pendingInput.size() + length - 1 > inputBytes) return;
    pendingInput.append(reinterpret_cast<const char *>(bytes + 1), length - 1);
    wake();
}

void Terminal::writable() { wake(); }

pid_t Terminal::shell() {
    std::lock_guard<std::mutex> lock(mutex);
    return running ? child : -1;
}

// One thread per open terminal: it reads the PTY while the channel has room,
// writes queued input, notices the shell's exit and is the only one to reap.
void Terminal::run(int pty, pid_t pid) {
    uint8_t buffer[frameBytes];
    for (;;) {
        bool writing;
        {
            std::lock_guard<std::mutex> lock(mutex);
            if (stopping) break;
            writing = !pendingInput.empty();
        }
        // A congested or closed channel stops PTY reads; the kernel buffer then
        // fills and the shell blocks, instead of the daemon buffering output.
        const size_t queued = sink->buffered();
        const bool reading = queued != SIZE_MAX && queued <= queueLimit;
        struct pollfd fds[2] = {{wakePipe[0], POLLIN, 0}, {reading || writing ? pty : -1, short((reading ? POLLIN : 0) | (writing ? POLLOUT : 0)), 0}};
        int ready = poll(fds, 2, 250);
        if (ready < 0 && errno != EINTR) break;
        if (fds[0].revents & POLLIN) {
            uint8_t drain[64];
            while (read(wakePipe[0], drain, sizeof drain) > 0) {}
        }
        if (fds[1].revents & POLLOUT) {
            std::lock_guard<std::mutex> lock(mutex);
            while (!pendingInput.empty()) {
                ssize_t written = write(pty, pendingInput.data(), pendingInput.size());
                if (written > 0) { pendingInput.erase(0, (size_t)written); continue; }
                if (written < 0 && errno == EINTR) continue;
                break;   // EAGAIN: the line discipline is full; retry when writable
            }
        }
        bool hangup = false;
        if (reading && (fds[1].revents & (POLLIN | POLLHUP | POLLERR))) {
            ssize_t count = read(pty, buffer, sizeof buffer);
            if (count > 0) sink->send(buffer, (size_t)count, true);
            else if (count == 0 || (errno != EAGAIN && errno != EINTR)) hangup = true;   // EIO: slave closed
        }
        if (hangup) break;
        // A background job can keep the slave open after the shell exits.
        if (shellExited(pid)) {
            // Forward what the shell wrote before it exited, within the budget.
            for (int i = 0; i < 16; ++i) {
                const size_t room = sink->buffered();
                if (room == SIZE_MAX || room > queueLimit) break;
                ssize_t count = read(pty, buffer, sizeof buffer);
                if (count <= 0) break;
                sink->send(buffer, (size_t)count, true);
            }
            break;
        }
    }
    // Close the master first so the foreground job sees the hangup, then
    // SIGHUP the shell's own process group and reap it.
    {
        std::lock_guard<std::mutex> lock(mutex);
        master = -1;
    }
    ::close(pty);
    const int status = rctl_root_shell_end(pid);
    rctl_root_shell_release();
    const bool exitedNormally = status >= 0 && WIFEXITED(status);
    const std::string message = std::string("{\"v\":1,\"exit\":") + (exitedNormally ? std::to_string(WEXITSTATUS(status)) : "null") + "}";
    {
        std::lock_guard<std::mutex> lock(mutex);
        running = false;
        exited = true;
        exitStatus = exitedNormally ? WEXITSTATUS(status) : -1;
        child = -1;
        pendingInput.clear();
    }
    const size_t queued = sink->buffered();
    if (queued != SIZE_MAX) sink->send(message.data(), message.size(), false);
}

} // namespace rctl::terminal
