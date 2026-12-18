#pragma once
// The root PTY shell shared by the LAN /ws/term bridge, the guest terminal and
// the native controller terminal, plus the device-wide count of live shells.
#include <stdbool.h>
#include <stdint.h>
#include <sys/types.h>

#ifdef __cplusplus
extern "C" {
#endif

// Starts the jailbreak-resolved `/bin/sh -i` as root on a new PTY. The child
// leads its own session and process group (its pgid is its pid). Returns the
// pid and stores the nonblocking, close-on-exec master in `pty_fd`; -1 on
// failure. Only async-signal-safe calls run in the forked child.
pid_t rctl_root_shell_spawn(uint16_t cols, uint16_t rows, int *pty_fd);

// Sends SIGHUP to the shell's process group and the shell, escalates to
// SIGKILL after 150 ms, and reaps it. The caller closes the master first so
// the foreground job also sees the hangup. The group is signalled only while
// the un-reaped child still holds its id, never by name or by a reused pid.
// Returns the wait status, or -1 when the child was already gone.
int rctl_root_shell_end(pid_t child);

// Device-wide live root shells. `enforce` refuses a reservation at the cap.
// LAN and guest terminals reserve without enforcement, so their behavior does
// not change, but they count toward what native controllers may open.
#define RCTL_ROOT_SHELL_LIMIT 8
bool rctl_root_shell_reserve(bool enforce);
void rctl_root_shell_release(void);
unsigned rctl_root_shell_count(void);

#ifdef __cplusplus
}
#endif
