#pragma once
#include "ControllerOperations.h"
#ifdef __cplusplus
extern "C" {
#endif

// Internal device adapter: no HTTP route reaches it. It receives an operation
// the dispatcher has authorized and validated, with canonical arguments, for
// the bridge-supplied owner. It returns malloc'd JSON; `status` >= 400 means
// the JSON is {"error":"<contract code>"}. "session.end" releases everything
// the owner holds and must fail (status >= 400) while cleanup is unconfirmed.
typedef char *(*rctl_controller_device_action)(const char *owner, const char *operation,
    const char *arguments, int *status);
void rctl_controller_dispatcher_init(rctl_controller_device_action action);

#ifdef __cplusplus
}
#endif
