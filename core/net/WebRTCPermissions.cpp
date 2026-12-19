#include "net/WebRTCPermissions.h"
#include "net/GuestInputState.h"
#include "protocol/GuestPermissions.generated.h"
#include <algorithm>
#include <array>
#include <cstddef>
#include <iterator>
#include <string_view>

namespace rctl {

namespace {

enum PermBit : uint32_t {
    kPermNone           = 0,
    kPermScreenView     = 1u << 0,
    kPermInputTouch     = 1u << 1,
    kPermInputKeyboard  = 1u << 2,
    kPermInputText      = 1u << 3,
    kPermCamera         = 1u << 4,
    kPermAudioListen    = 1u << 5,
    kPermRoomMicListen  = 1u << 6,
    kPermMicrophoneTalk = 1u << 7,
};

struct PermEntry {
    std::string_view key;
    uint32_t bits = 0;
    uint32_t buttonMask = 0;
};

constexpr size_t kTableSize = 128; // power-of-two, load factor ~0.36 for 46 entries
static_assert(std::size(guestPermissionIDs) * 2 <= kTableSize,
              "guestPermissionTable load factor too high");
constexpr size_t kTableMask = kTableSize - 1;

inline uint32_t hashPerm(std::string_view sv) noexcept {
    // Fast 3-point + length hash; guarantees low collisions across ASCII permission IDs.
    uint32_t h = static_cast<uint32_t>(sv.size()) * 2654435761u;
    if (!sv.empty()) {
        h ^= static_cast<uint32_t>(static_cast<unsigned char>(sv.front())) * 40503u;
        h ^= static_cast<uint32_t>(static_cast<unsigned char>(sv[sv.size() >> 1])) * 12289u;
        h ^= static_cast<uint32_t>(static_cast<unsigned char>(sv.back())) * 65537u;
        if (sv.size() > 3) {
            h ^= static_cast<uint32_t>(static_cast<unsigned char>(sv[sv.size() - 3])) * 251u;
        }
    }
    return h ^ (h >> 16);
}

const std::array<PermEntry, kTableSize> &guestPermTable() {
    static const std::array<PermEntry, kTableSize> table = [] {
        std::array<PermEntry, kTableSize> t{};
        for (std::string_view id : guestPermissionIDs) {
            uint32_t bits = kPermNone;
            uint32_t mask = 0;
            if (id == "screen.view") bits = kPermScreenView;
            else if (id == "input.touch") bits = kPermInputTouch;
            else if (id == "input.keyboard") bits = kPermInputKeyboard;
            else if (id == "input.text") bits = kPermInputText;
            else if (id == "input.button.home") mask = GuestInputState::homeButton;
            else if (id == "input.button.lock") mask = GuestInputState::lockButton;
            else if (id == "input.button.volume") mask = GuestInputState::volumeButtons;
            else if (id == "input.button.system_ui") mask = GuestInputState::systemButtons;
            else if (id == "camera.live") bits = kPermCamera;
            else if (id == "audio.playback.listen") bits = kPermAudioListen;
            else if (id == "audio.microphone.listen") bits = kPermRoomMicListen;
            else if (id == "talk.speaker" || id == "talk.virtual_microphone") bits = kPermMicrophoneTalk;

            size_t slot = hashPerm(id) & kTableMask;
            while (!t[slot].key.empty()) slot = (slot + 1) & kTableMask;
            t[slot] = PermEntry{id, bits, mask};
        }
        return t;
    }();
    return table;
}

} // namespace

bool guestWebRTCPermissions(const std::vector<std::string> &permissions, WebRTCPermissions &result) {
    result = WebRTCPermissions{};
    result.scoped = true;
    result.guest = true;
    if (permissions.empty() || permissions.size() > std::size(guestPermissionIDs)) return false;

    const auto &table = guestPermTable();
    uint32_t bits = 0;
    uint32_t buttonMask = 0;
    for (const auto &permission : permissions) {
        const std::string_view sv(permission);
        size_t slot = hashPerm(sv) & kTableMask;
        bool found = false;
        for (;;) {
            const PermEntry &e = table[slot];
            if (e.key.empty()) break;
            if (e.key == sv) {
                bits |= e.bits;
                buttonMask |= e.buttonMask;
                found = true;
                break;
            }
            slot = (slot + 1) & kTableMask;
        }
        if (!found) return false;
    }
    result.screenView = (bits & kPermScreenView) != 0;
    result.inputTouch = (bits & kPermInputTouch) != 0;
    result.inputKeyboard = (bits & kPermInputKeyboard) != 0;
    result.inputText = (bits & kPermInputText) != 0;
    result.camera = (bits & kPermCamera) != 0;
    result.audioListen = (bits & kPermAudioListen) != 0;
    result.roomMicListen = (bits & kPermRoomMicListen) != 0;
    result.microphoneTalk = (bits & kPermMicrophoneTalk) != 0;
    result.buttonMask = buttonMask;
    result.inputButtons = buttonMask != 0;
    result.guestRights = permissions;
    return true;
}

WebRTCPermissions legacyWebRTCPermissions() {
    WebRTCPermissions result;
    result.screenView = true;
    result.camera = true;
    result.audioListen = true;
    result.deviceControl = true;
    result.filesRead = true;
    result.filesWrite = true;
    result.microphoneTalk = true;
    return result;
}

WebRTCPermissions scopedWebRTCPermissions(const std::vector<std::string> &scopes) {
    WebRTCPermissions result;
    result.scoped = true;
    for (const auto &scope : scopes) {
        const std::string_view sv(scope);
        if (sv.empty()) continue;
        bool known = true;
        switch (sv.front()) {
            case 'a': known = sv == "audio.listen"; if (known) result.audioListen = true; break;
            case 'c': known = sv == "camera"; if (known) result.camera = true; break;
            case 'd':
                if (sv == "device.control") result.deviceControl = true;
                else if (sv == "device.update") result.deviceUpdate = true;
                else known = false;
                break;
            case 'f':
                if (sv == "files.read") result.filesRead = true;
                else if (sv == "files.write") result.filesWrite = true;
                else known = false;
                break;
            case 'm': known = sv == "microphone.talk"; if (known) result.microphoneTalk = true; break;
            case 's':
                if (sv == "screen.view") result.screenView = true;
                else if (sv == "system.destructive") result.systemDestructive = true;
                else known = false;
                break;
            case 't': known = sv == "terminal"; if (known) result.terminal = true; break;
            default: known = false; break;
        }
        // Duplicates from a malformed envelope add nothing; relay.admin and
        // future strings are ignored rather than widening authority.
        if (known && std::find(result.controllerScopes.begin(), result.controllerScopes.end(), scope) == result.controllerScopes.end())
            result.controllerScopes.push_back(scope);
    }
    std::sort(result.controllerScopes.begin(), result.controllerScopes.end());
    return result;
}

bool webRTCFilesMessageAllowed(const WebRTCPermissions &permissions,
                               bool binary,
                               std::string_view operation) {
    if (binary) return permissions.filesWrite;
    if (operation == "get") return permissions.filesRead;
    if (operation == "put" || operation == "put_eof") return permissions.filesWrite;
    if (operation == "cancel") return permissions.filesRead || permissions.filesWrite;
    return false;
}

std::string controllerPrincipal(std::string_view controllerID, int64_t revision) {
    if (controllerID.empty() || controllerID.size() > 64 || revision < 1 || revision > 9007199254740991LL) return {};
    for (unsigned char c : controllerID) {
        const bool allowed = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-';
        if (!allowed) return {};
    }
    // Distinct from the per-session "controller:<session id>" and "lan" keys.
    return "controller-id:" + std::string(controllerID) + "/" + std::to_string(revision);
}

} // namespace rctl
