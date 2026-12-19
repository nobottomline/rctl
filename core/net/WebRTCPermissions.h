#pragma once

#include <cstdint>
#include <string_view>
#include <vector>
#include <string>

namespace rctl {

struct WebRTCPermissions {
    bool scoped = false;
    bool guest = false;
    bool inputTouch = false;
    bool inputKeyboard = false;
    bool inputText = false;
    bool inputButtons = false;
    uint32_t buttonMask = 0;
    bool screenView = false;
    bool camera = false;
    bool audioListen = false;
    bool roomMicListen = false;
    std::vector<std::string> guestRights;
    bool deviceControl = false;
    bool filesRead = false;
    bool filesWrite = false;
    bool microphoneTalk = false;
    bool terminal = false;
    bool systemDestructive = false;
    bool deviceUpdate = false;
    // Known native device scopes held by a scoped controller session, in the
    // relay's sorted order. Operation dispatch authorizes against this set;
    // unknown strings never enter it.
    std::vector<std::string> controllerScopes;
};

WebRTCPermissions legacyWebRTCPermissions();
bool guestWebRTCPermissions(const std::vector<std::string> &permissions, WebRTCPermissions &result);
WebRTCPermissions scopedWebRTCPermissions(const std::vector<std::string> &scopes);
bool webRTCFilesMessageAllowed(const WebRTCPermissions &permissions,
                               bool binary,
                               std::string_view operation);
// Controller identity v1 (protocol/signaling-v1.md). The principal that owns a
// native controller's camera control and recordings, shared by the screen and
// camera sessions it opens under one grant revision: a changed grant never
// inherits what the previous one acquired. Empty when `controllerID` is not an
// opaque relay id (1-64 characters of [A-Za-z0-9_-]) or `revision` is not a
// positive JS-safe integer.
std::string controllerPrincipal(std::string_view controllerID, int64_t revision);

} // namespace rctl
