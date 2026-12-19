#pragma once
// Controller terminal v1 (protocol/datachannel/controller-terminal-v1.md): one
// root PTY per controller session, carried on the controller-terminal
// DataChannel in exactly the LAN /ws/term framing. The shell is the LAN
// terminal's (net/RootShell.h); this class owns its lifetime for one session.
#include <streambuf>
#include <nlohmann/json.hpp>
#include <sys/types.h>
#include <condition_variable>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <mutex>
#include <string>
#include <thread>

namespace rctl::terminal {

inline constexpr size_t frameBytes = 16384;     // controller_terminal_frame_bytes
// Like controller-transfer: PTY reads stop while anything is queued above the
// transport's own send buffer (see ControllerTransfer.h).
inline constexpr size_t queueLimit = 0;
inline constexpr size_t inputBytes = 256 * 1024;

enum class FrameKind : uint8_t { Input, Resize };
// nullptr for a valid controller frame, else "invalid_frame".
const char *parse(const uint8_t *bytes, size_t length, FrameKind &kind, uint16_t &cols, uint16_t &rows);

// The session's controller-terminal channel.
struct Sink {
    virtual ~Sink() = default;
    // Bytes queued in the channel; SIZE_MAX while it cannot send.
    virtual size_t buffered() = 0;
    virtual bool send(const void *data, size_t length, bool binary) = 0;
};

class Terminal {
public:
    explicit Terminal(std::shared_ptr<Sink> sink);
    Terminal(const Terminal &) = delete;
    Terminal &operator=(const Terminal &) = delete;
    ~Terminal();

    // nullptr, "terminal_already_open", "terminal_limit", "operation_failed",
    // or "operation_unavailable" once the terminal is retired.
    const char *open(uint16_t cols, uint16_t rows);
    // nullptr or "terminal_not_open".
    const char *resize(uint16_t cols, uint16_t rows);
    // SIGHUP to the shell's process group, then reap it. Returns once the
    // shell is gone; idempotent.
    void close();
    // close(), and no shell may be opened again: the controller-terminal
    // channel is gone for good. Idempotent, also racing an open.
    void retire();
    nlohmann::json status();
    // One controller message. Text and frames before open are dropped.
    void input(const uint8_t *bytes, size_t length, bool binary);
    // The channel drained below its threshold or opened.
    void writable();
    pid_t shell();   // diagnostics for tests; -1 when none

private:
    void run(int master, pid_t child);
    void wake();

    std::shared_ptr<Sink> sink;
    std::mutex lifecycle;               // serializes open, close and teardown
    std::mutex mutex;                   // state shared with the PTY thread
    std::thread worker;
    int wakePipe[2] = {-1, -1};
    bool running = false, stopping = false, exited = false;
    bool retired = false;               // under lifecycle
    int exitStatus = -1;                // -1: none or ended by a signal
    int master = -1;
    pid_t child = -1;
    std::string pendingInput;
};

} // namespace rctl::terminal
