#pragma once

#include <stddef.h>

// Destructive operations use a short-lived, one-time token bound to both the
// action and its normalized target. Returned strings are malloc-owned.
char *rctl_destructive_issue(const char *action, const char *target,
                             int *status);
bool rctl_destructive_consume(const char *action, const char *target,
                              const char *token, int *status,
                              char *error, size_t error_len);

// Policy helpers are exposed for host-side regression tests.
bool rctl_destructive_normalize_path(const char *path, char *normalized,
                                     size_t normalized_len);
bool rctl_destructive_path_allowed(const char *path, char *reason,
                                   size_t reason_len);
bool rctl_destructive_package_allowed(const char *package_id,
                                      const char *status_database,
                                      char *reason, size_t reason_len);

// Remote principals (guests and native controllers). The package check adds
// the shared protected names and Priority: required to the LAN rules; reasons
// are "protected_package", "package_not_installed" and
// "package_database_unavailable".
bool rctl_package_name_protected(const char *package_id);
bool rctl_remote_package_removal_allowed(const char *package_id,
                                         const char *status_database,
                                         char *reason, size_t reason_len);
// Native controller file access. `path` is already normalized. Reads refuse
// paths at or below a protected tree, protected files and relay credential
// artifacts; unlike rctl_destructive_path_allowed, the filesystem root and
// ancestors of protected paths stay readable.
bool rctl_destructive_read_allowed(const char *path, char *reason, size_t reason_len);
bool rctl_relay_credential_path(const char *path);
