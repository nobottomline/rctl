// In-process adapter for native controller operations. The dispatcher has
// already authorized the scope and validated the canonical arguments; this file
// performs the device effect for the bridge-supplied owner. Controllers are
// owner-class principals: they use the owner IPC paths, share listening with
// the LAN owner through gCaptureRegistry, and never take a guest's
// reservation. A session listens and takes stills as itself; camera control
// and recordings belong to its controller principal (ctl_owner), which the
// same controller's screen and camera sessions share when the relay attests
// its identity. Each effect re-checks the session lease immediately before it
// touches the device. Never a generic HTTP proxy.
//
// Transfer openers (files.open, media.*, screen.snapshot, camera.snapshot,
// capture.download, files.upload.begin) return a private descriptor as
// "_fd"/"_dir_fd"; the dispatcher's transfer engine owns it from then on and
// closes it when the transfer or the session ends.
namespace {
using CtlJSON = nlohmann::json;

struct ControllerError : std::runtime_error { using std::runtime_error::runtime_error; };
[[noreturn]] static void ctl_fail(const char *code) { throw ControllerError(code); }

// The session itself: listening, stills.
static std::string ctl_principal(const char *owner) { return std::string("controller:") + owner; }
// Who owns the session's camera control and recordings: its relay-attested
// controller principal, or the session alone.
static std::string ctl_owner(const char *owner) {
    char principal[192];
    return rctl_webrtc_controller_principal(owner, principal, sizeof principal) ? std::string(principal) : ctl_principal(owner);
}
static void ctl_current(const char *owner) {
    if (!rctl_webrtc_controller_operations_current(owner)) ctl_fail("access_ended");
}
static char *ctl_reply(const CtlJSON &value) {
    char *out = strdup(value.dump().c_str());
    if (!out) ctl_fail("operation_failed");
    return out;
}
// Takes ownership of a malloc'd SpringBoard/daemon JSON reply.
static CtlJSON ctl_take_json(char *raw, const char *missing) {
    if (!raw) ctl_fail(missing);
    std::unique_ptr<char, decltype(&free)> owned(raw, free);
    CtlJSON value = CtlJSON::parse(owned.get(), nullptr, false);
    if (value.is_discarded()) ctl_fail("operation_failed");
    return value;
}
static void ctl_send(uint8_t type, const void *data, uint32_t length) {
    if (!send_to_sb(type, data, length)) ctl_fail("device_unavailable");
}
// Byte-bounded page of a native list. Replies stay below the 64 KiB channel
// limit even when entries carry long descriptions.
static CtlJSON ctl_page(const CtlJSON &all, int64_t cursor, const char *key) {
    if (!all.is_array()) ctl_fail("operation_failed");
    CtlJSON items = CtlJSON::array();
    size_t budget = 0, index = (size_t)cursor;
    for (; index < all.size() && items.size() < 500; ++index) {
        size_t size = all[index].dump(-1, ' ', false, CtlJSON::error_handler_t::replace).size();
        if (!items.empty() && budget + size > 48 * 1024) break;
        budget += size;
        items.push_back(all[index]);
    }
    return {{key, items}, {"total", all.size()}, {"next", index < all.size() ? CtlJSON(index) : CtlJSON(nullptr)}};
}
// Longest prefix that ends on a UTF-8 boundary and fits the reply budget once
// JSON-escaped (control characters expand up to six times).
static CtlJSON ctl_bounded_text(const std::string &value, size_t limit) {
    size_t length = std::min(value.size(), limit);
    for (;;) {
        while (length > 0 && length < value.size() && ((unsigned char)value[length] & 0xC0) == 0x80) --length;
        CtlJSON text = value.substr(0, length);
        if (text.dump(-1, ' ', false, CtlJSON::error_handler_t::replace).size() <= 60 * 1024 || length == 0) {
            return {{"text", value.substr(0, length)}, {"truncated", length < value.size()}, {"bytes", value.size()}};
        }
        length /= 2;
    }
}

static CtlJSON ctl_camera_status(const std::string &principal) {
    CtlJSON status = ctl_take_json(rctl_camera_status_json(), "operation_failed");
    status.erase("record_path");
    status["controlled"] = gCaptureRegistry.holds(rctl::ExclusiveCapture::CameraControl, principal);
    status["available"] = !guestResources.count("camera") &&
        (!gCaptureRegistry.reserved(rctl::ExclusiveCapture::CameraControl) || gCaptureRegistry.holds(rctl::ExclusiveCapture::CameraControl, principal));
    const bool ownsRecording = gCaptureRegistry.holds(rctl::ExclusiveCapture::CameraRecord, principal);
    status["recording_owned"] = ownsRecording;
    if (!ownsRecording) { status["recording"] = false; status.erase("record_bytes"); status.erase("record_ms"); }
    return status;
}
static CtlJSON ctl_mic_recording(bool owned) {
    pthread_mutex_lock(&g_recLock);
    bool recording = g_recording.load(std::memory_order_acquire);
    long frames = (long)g_recFrames;
    pthread_mutex_unlock(&g_recLock);
    struct stat st;
    long bytes = stat(RCTL_MIC_REC_PATH, &st) == 0 ? (long)st.st_size : 0;
    if (!owned) return {{"owned", false}, {"recording", false}};
    return {{"owned", true}, {"recording", recording}, {"seconds", frames / 48000}, {"bytes", bytes}};
}

static char *ctl_quality(const CtlJSON &args, bool set) {
    __block bool streamViewers = false;
    __block bool refused = false;
    const int fps = set ? args["fps"].get<int>() : 0;
    const double scale = set ? args["scale"].get<double>() : 0;
    const int bitrate = set ? args["bitrate"].get<int>() : 0;
    dispatch_sync(gAuto, ^{
        streamViewers = gStreamViewers;
        // A local /stream viewer configures this shared encoder itself; a
        // remote controller must not downgrade it (see on_webrtc_viewers).
        if (set && streamViewers) { refused = true; return; }
        if (set) apply_encode_profile(fps, scale, bitrate);
    });
    if (refused) ctl_fail("stream_viewer_active");
    pthread_mutex_lock(&gAdaptLock);
    CtlJSON result = {{"scale", gQualityScale}, {"fps", gQualityFps}, {"bitrate", gBitrateCeiling}, {"stream_viewer_active", streamViewers}};
    pthread_mutex_unlock(&gAdaptLock);
    return ctl_reply(result);
}

static void ctl_type_text(const char *owner, const std::string &text) {
    // Each character is pressed and released inside this call, so a lease
    // loss between characters leaves no key held.
    for (unsigned char letter : text) {
        ctl_current(owner);
        int shift = 0, usage = ascii_to_hid(letter, &shift);
        if (!usage) ctl_fail("unsupported_text");
        if (shift) ipc_key(7, 0xE1, 1);
        ipc_key(7, usage, 1);
        usleep(7000);
        ipc_key(7, usage, 0);
        if (shift) ipc_key(7, 0xE1, 0);
        usleep(7000);
    }
}

static void ctl_fx(const CtlJSON &args) {
    const auto effect = args["effect"].get<std::string>();
    auto speak = [](const std::string &text, float pitch, float rate) {
        std::vector<char> buffer(9 + text.size());
        buffer[0] = 1; memcpy(&buffer[1], &pitch, 4); memcpy(&buffer[5], &rate, 4); memcpy(&buffer[9], text.data(), text.size());
        ctl_send(RCTL_MSG_FX, buffer.data(), (uint32_t)buffer.size());
    };
    auto banner = [](const std::string &text, float seconds) {
        std::vector<char> buffer(5 + text.size());
        buffer[0] = 4; memcpy(&buffer[1], &seconds, 4); memcpy(&buffer[5], text.data(), text.size());
        ctl_send(RCTL_MSG_FX, buffer.data(), (uint32_t)buffer.size());
    };
    if (effect == "say") speak(args["text"].get<std::string>(), args["pitch"].get<float>(), args["rate"].get<float>());
    else if (effect == "sound") {
        uint32_t id = args["id"].get<uint32_t>();
        uint8_t buffer[5]; buffer[0] = 2; memcpy(buffer + 1, &id, 4);
        ctl_send(RCTL_MSG_FX, buffer, sizeof buffer);
    } else if (effect == "flash") {
        unsigned color = (unsigned)strtoul(args["color"].get<std::string>().c_str(), nullptr, 16);
        uint8_t buffer[5] = {3, (uint8_t)args["times"].get<int>(), (uint8_t)(color >> 16), (uint8_t)(color >> 8), (uint8_t)color};
        ctl_send(RCTL_MSG_FX, buffer, sizeof buffer);
    } else if (effect == "banner") banner(args["text"].get<std::string>(), args["secs"].get<float>());
    else {
        const auto text = args["text"].get<std::string>();
        banner(text, 4.0f);
        uint8_t flash[5] = {3, 6, 255, 0, 0};
        ctl_send(RCTL_MSG_FX, flash, sizeof flash);
        speak(text, 0.45f, 0.38f);
    }
}

// Shared listening: start when the first owner-class principal listens, stop
// only when the last one leaves. A guest's exclusive reservation refuses it.
static char *ctl_listen(const char *owner, rctl::SharedCapture resource, bool on) {
    const std::string principal = ctl_principal(owner);
    const bool playback = resource == rctl::SharedCapture::Playback;
    std::lock_guard<std::mutex> lock(guestResourcesMutex);
    ctl_current(owner);
    if (guestResources.count(playback ? "playback" : "microphone")) ctl_fail("resource_in_use");
    const bool running = playback ? audio_capture_desired() : rctl_mic_listen_wanted();
    if (on) {
        if (gCaptureRegistry.listen(resource, principal, running)) {
            char error[128] = {};
            const bool started = playback ? audio_capture_set(true, error, sizeof error) : rctl_mic_set_listen(true);
            if (!started) {
                if (gCaptureRegistry.unlisten(resource, principal, playback ? audio_capture_desired() : rctl_mic_listen_wanted())) {
                    if (playback) audio_capture_set(false, nullptr, 0); else rctl_mic_set_listen(false);
                }
                ctl_fail("capture_failed");
            }
        }
    } else if (gCaptureRegistry.unlisten(resource, principal, running)) {
        if (playback) audio_capture_set(false, nullptr, 0); else rctl_mic_set_listen(false);
    }
    return ctl_reply({{"listening", gCaptureRegistry.listening(resource, principal)},
                      {"capturing", playback ? audio_capture_desired() : rctl_mic_listen_wanted()},
                      {"listeners", gCaptureRegistry.listenerCount(resource)}});
}

static char *ctl_listen_status(const char *owner, rctl::SharedCapture resource) {
    const bool playback = resource == rctl::SharedCapture::Playback;
    std::lock_guard<std::mutex> lock(guestResourcesMutex);
    return ctl_reply({{"listening", gCaptureRegistry.listening(resource, ctl_principal(owner))},
                      {"capturing", playback ? audio_capture_desired() : rctl_mic_listen_wanted()},
                      {"listeners", gCaptureRegistry.listenerCount(resource)},
                      {"available", !guestResources.count(playback ? "playback" : "microphone")}});
}

static char *ctl_mic_record(const char *owner, const std::string &op) {
    const std::string principal = ctl_owner(owner);
    const auto resource = rctl::ExclusiveCapture::MicRecord;
    std::lock_guard<std::mutex> lock(guestResourcesMutex);
    const bool owned = gCaptureRegistry.holds(resource, principal);
    if (op == "audio.record.status") {
        CtlJSON status = ctl_mic_recording(owned);
        if (!owned) status["available"] = !guestResources.count("mic-record") && !gCaptureRegistry.reserved(resource) &&
                                          !rctl_mic_record_wanted() && !file_exists(RCTL_MIC_REC_PATH);
        return ctl_reply(status);
    }
    ctl_current(owner);
    if (op == "audio.record.start") {
        // The single recording path is an artifact; never overwrite one owned by
        // a guest, another controller or the LAN owner.
        if (guestResources.count("mic-record")) ctl_fail("resource_in_use");
        switch (gCaptureRegistry.startRecording(resource, principal, rctl_mic_record_wanted(), file_exists(RCTL_MIC_REC_PATH))) {
        case rctl::RecordStart::Refused: ctl_fail("resource_in_use");
        // Unlinking the file under the running writer would lose the recording.
        case rctl::RecordStart::AlreadyRecording: return ctl_reply(ctl_mic_recording(true));
        case rctl::RecordStart::Start: break;
        }
        unlink(RCTL_MIC_REC_PATH);
        if (!rctl_mic_set_record(true, false)) {
            gCaptureRegistry.release(resource, principal);
            ctl_fail("capture_failed");
        }
        return ctl_reply(ctl_mic_recording(true));
    }
    if (!owned) ctl_fail("not_owned");
    if (op == "audio.record.stop") {
        rctl_mic_set_record(false, false);
        return ctl_reply(ctl_mic_recording(true));
    }
    rctl_mic_set_record(false, true);   // discard deletes the unexported artifact
    gCaptureRegistry.release(resource, principal);
    return ctl_reply({{"ok", true}});
}

static char *ctl_camera(const char *owner, const std::string &op, const CtlJSON &args) {
    const std::string principal = ctl_owner(owner);
    std::lock_guard<std::mutex> lock(guestResourcesMutex);
    if (op == "camera.live.status") return ctl_reply(ctl_camera_status(principal));
    if (op == "camera.record.status") {
        const bool owned = gCaptureRegistry.holds(rctl::ExclusiveCapture::CameraRecord, principal);
        CtlJSON status = ctl_camera_status(principal);
        return ctl_reply({{"owned", owned}, {"recording", owned && status.value("recording", false)},
                          {"record_ms", owned ? status.value("record_ms", 0) : 0}, {"record_bytes", owned ? status.value("record_bytes", 0) : 0}});
    }
    ctl_current(owner);
    // A viewer's camera track is the live lease; control and recording are an
    // exclusive right of one controller principal so two controllers cannot
    // fight over it.
    // Whether the camera runs is decided on gAuto, where viewer transitions
    // start and stop it (lock order: guestResourcesMutex, then gAuto), so a
    // switch never restarts a camera its last viewer has just stopped.
    // `apply` runs on gAuto only while the camera is live.
    auto takeControl = [&](void (^apply)(void)) {
        if (guestResources.count("camera") || guestResources.count("camera-record")) ctl_fail("resource_in_use");
        const auto control = rctl::ExclusiveCapture::CameraControl;
        if (gCaptureRegistry.reserved(control) && !gCaptureRegistry.holds(control, principal)) ctl_fail("resource_in_use");
        __block bool live = false;
        dispatch_sync(gAuto, ^{
            live = rctl_camera_is_enabled();
            if (live && apply) apply();
        });
        if (!live) ctl_fail("camera_not_live");
        gCaptureRegistry.reserve(control, principal);
    };
    if (op == "camera.live.position") {
        CtlJSON agent = ctl_take_json(rctl_camera_agent_state_json(), "operation_failed");
        const int position = args["position"].get<std::string>() == "front" ? 2 : 1;
        const int fps = agent.value("fps", 10), bitrate = agent.value("bitrate", 1500000);
        takeControl(^{ rctl_camera_set_enabled(true, position, fps, bitrate); });
        return ctl_reply(ctl_camera_status(principal));
    }
    const auto record = rctl::ExclusiveCapture::CameraRecord;
    const bool owned = gCaptureRegistry.holds(record, principal);
    if (op == "camera.record.start") {
        takeControl(nil);
        const bool recording = ctl_take_json(rctl_camera_status_json(), "operation_failed").value("recording", false);
        switch (gCaptureRegistry.startRecording(record, principal, recording, file_exists(RCTL_CAMERA_RECORD_PATH))) {
        case rctl::RecordStart::Refused: ctl_fail("resource_in_use");
        // Reopening the recorder would truncate the running recording.
        case rctl::RecordStart::AlreadyRecording: return ctl_reply(ctl_camera_status(principal));
        case rctl::RecordStart::Start: break;
        }
        if (!rctl_camera_record_start()) {
            if (!owned) gCaptureRegistry.release(record, principal);
            ctl_fail("capture_failed");
        }
        return ctl_reply(ctl_camera_status(principal));
    }
    if (!owned) ctl_fail("not_owned");
    if (op == "camera.record.stop") {
        rctl_camera_record_stop();
        return ctl_reply(ctl_camera_status(principal));
    }
    rctl_camera_record_discard();
    gCaptureRegistry.release(record, principal);
    return ctl_reply({{"ok", true}});
}

static char *ctl_output(const char *owner, const CtlJSON &args) {
    {
        // Held across the change and the writer record, like the LAN and
        // guest paths, so a guest cannot take the output in between.
        std::lock_guard<std::mutex> lock(guestResourcesMutex);
        ctl_current(owner);
        if (guestResources.count("output")) ctl_fail("resource_in_use");
        const bool enabled = args["enabled"].get<bool>();
        set_device_audio_enabled(enabled);
        pthread_mutex_lock(&gAudioOutputLock);
        // Remember who muted the speaker so session end can restore it, unless
        // someone else has changed it since.
        gDeviceAudioWriter = enabled ? std::string() : std::string(owner);
        pthread_mutex_unlock(&gAudioOutputLock);
    }
    CtlJSON result = ctl_take_json(audio_output_status_json(), "operation_failed");
    result.erase("ok");
    return ctl_reply(result);
}

static char *ctl_descriptor(int fd, const char *name) {
    std::string reply = CtlJSON{{"_fd", fd}, {"name", name}}.dump();
    char *out = strdup(reply.c_str());
    if (!out) { close(fd); ctl_fail("operation_failed"); }
    return out;
}

// Owner-class media library access: the same opaque ids and no-follow
// descriptor walk as guests, without the guest metadata reduction.
static char *ctl_media(const std::string &op, const CtlJSON &args) {
    if (op == "media.browse") {
        auto query = "type=" + args["type"].get<std::string>() + "&limit=100&cursor=" + std::to_string(args["cursor"].get<int64_t>());
        const std::string needle = args.value("q", std::string());
        if (!needle.empty()) {
            static const char hex[] = "0123456789ABCDEF";
            query += "&q=";
            for (unsigned char c : needle) {
                if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') ||
                    c == '-' || c == '_' || c == '.' || c == '~') {
                    query.push_back((char)c);
                } else {
                    query.push_back('%');
                    query.push_back(hex[c >> 4]);
                    query.push_back(hex[c & 0xF]);
                }
            }
        }
        if (args.value("refresh", false)) query += "&refresh=1";
        int status = 200, length = 0;
        const char *type = nullptr;
        CtlJSON page = ctl_take_json(rctl_media_handle("/v1/media", query.c_str(), nullptr, 0, &status, &length, &type), "operation_failed");
        if (status >= 400 || !page.is_object()) ctl_fail("operation_failed");
        // Trim to the reply budget; the cursor continues after the last item kept.
        const auto items = page.value("items", CtlJSON::array());
        CtlJSON kept = CtlJSON::array();
        size_t budget = 0;
        for (const auto &item : items) {
            const size_t size = item.dump(-1, ' ', false, CtlJSON::error_handler_t::replace).size() + 1;
            if (!kept.empty() && budget + size > 48 * 1024) break;
            budget += size;
            kept.push_back(item);
        }
        CtlJSON next = page.value("next", CtlJSON(nullptr));
        if (kept.size() < items.size()) next = args["cursor"].get<int64_t>() + (int64_t)kept.size();
        CtlJSON reply = {{"items", kept}, {"total", page.value("total", 0)}, {"next", next}};
        if (!needle.empty()) reply["filtered"] = true;
        return ctl_reply(reply);
    }
    const auto id = args["id"].get<std::string>();
    if (op == "media.preview" || op == "media.original") {
        const std::string rendition = op == "media.original" ? "original" : args["rendition"].get<std::string>();
        int fd = rctl_media_guest_open(id.c_str(), rendition.c_str());
        if (fd < 0) ctl_fail("not_found");
        std::unique_ptr<char, decltype(&free)> original(op == "media.original" ? rctl_media_guest_name(id.c_str()) : nullptr, free);
        return ctl_descriptor(fd, op == "media.preview" ? "preview.jpg" : original ? original.get() : "original");
    }
    // media.delete: the confirmed id resolves to its Photos asset through the
    // current index, then the SpringBoard PhotoKit owner deletes it.
    std::unique_ptr<char, decltype(&free)> uuid(rctl_media_guest_uuid(id.c_str()), free);
    if (!uuid) ctl_fail("not_found");
    CtlJSON result = ctl_take_json(delete_media_asset(uuid.get()), "device_timeout");
    rctl_media_guest_invalidate();
    if (!result.is_object() || !result.value("ok", false)) ctl_fail("operation_failed");
    return ctl_reply({{"ok", true}});
}

// Full-resolution PNG from SpringBoard. The shared pathname is serialized and
// unlinked once opened, so the bytes live only in this session's descriptor.
static char *ctl_screen_snapshot(const char *owner) {
    std::lock_guard<std::mutex> lock(screenSnapshotMutex);
    ctl_current(owner);
    const char *shot = "/tmp/rctl-shot.png";
    unlink(shot);
    std::unique_ptr<char, decltype(&free)> reply(sb_query(RCTL_Q_SCREENSHOT, NULL, 0, 5.0), free);
    if (!reply || reply.get()[0] != 'o') ctl_fail("capture_failed");
    int fd = open(shot, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
    unlink(shot);
    struct stat st = {};
    if (fd < 0 || fstat(fd, &st) || !S_ISREG(st.st_mode) || st.st_size <= 0 || st.st_size > (64 << 20)) {
        if (fd >= 0) close(fd);
        ctl_fail("capture_failed");
    }
    return ctl_descriptor(fd, "screenshot.png");
}

// A still through the foreground app's private ticket, written to an unlinked
// temporary file: no other session can open it by path.
static char *ctl_camera_snapshot(const char *owner, const CtlJSON &args) {
    const std::string principal = ctl_principal(owner);
    std::lock_guard<std::mutex> captureLock(stillCaptureMutex);
    ctl_current(owner);
    {
        std::lock_guard<std::mutex> lock(guestResourcesMutex);
        if (guestResources.count("camera") || guestResources.count("camera-record")) ctl_fail("resource_in_use");
    }
    {
        std::lock_guard<std::mutex> lock(guestStillMutex);
        if (guestStill && guestStill->handed && !guestStill->stopped) ctl_fail("resource_in_use");
    }
    // The live camera owns the foreground capture; a still would interrupt it.
    if (rctl_camera_is_enabled()) ctl_fail("resource_in_use");
    NSData *jpeg = capture_private_still(principal, args["position"].get<std::string>() == "front" ? 2 : 1, guest_clock() + 4.0);
    if (!jpeg.length) ctl_fail("capture_failed");
    ctl_current(owner);
    char path[] = "/tmp/rctl-controller-still.XXXXXX";
    int fd = mkstemp(path);
    if (fd < 0) ctl_fail("capture_failed");
    unlink(path);
    fcntl(fd, F_SETFD, FD_CLOEXEC);
    const uint8_t *bytes = (const uint8_t *)jpeg.bytes;
    size_t left = jpeg.length;
    while (left) {
        ssize_t written = write(fd, bytes, left);
        if (written < 0 && errno == EINTR) continue;
        if (written <= 0) { close(fd); ctl_fail("capture_failed"); }
        bytes += written;
        left -= (size_t)written;
    }
    return ctl_descriptor(fd, "camera.jpg");
}

// The principal's own recording artifact, stopped (finalized) first. A
// recording made on the camera PeerConnection leaves over the same
// controller's screen PeerConnection.
static char *ctl_capture_download(const char *owner, const CtlJSON &args) {
    const std::string principal = ctl_owner(owner);
    const bool microphone = args["kind"].get<std::string>() == "microphone";
    std::lock_guard<std::mutex> lock(guestResourcesMutex);
    ctl_current(owner);
    if (!gCaptureRegistry.holds(microphone ? rctl::ExclusiveCapture::MicRecord : rctl::ExclusiveCapture::CameraRecord, principal)) ctl_fail("not_owned");
    if (microphone) rctl_mic_set_record(false, false); else rctl_camera_record_stop();
    int fd = open(microphone ? RCTL_MIC_REC_PATH : RCTL_CAMERA_RECORD_PATH, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0) ctl_fail("not_found");
    struct stat st = {};
    if (fstat(fd, &st) || !S_ISREG(st.st_mode)) { close(fd); ctl_fail("file_unavailable"); }
    return ctl_descriptor(fd, microphone ? "microphone.m4a" : "camera.ts");
}

// system.destructive. The dispatcher has consumed the session's token; these
// serialize with LAN and guest package changes. A dpkg run that has started
// finishes: revocation waits for it instead of killing it.
static char *ctl_system(const char *owner, const std::string &op, const CtlJSON &args) {
    if (op == "system.respring") {
        ctl_current(owner);
        respring_device();
        return ctl_reply({{"ok", true}});
    }
    std::lock_guard<std::mutex> lock(guestSystemMutex);
    ctl_current(owner);
    if (op == "system.tweak_toggle") {
        const auto name = args["name"].get<std::string>();
        if (const char *refusal = rctl::files::tweakToggleRefusal(name)) ctl_fail(refusal);
        try {
            toggle_tweak_pair(name, args["enabled"].get<bool>());
        } catch (const std::runtime_error &error) {
            ctl_fail(!strcmp(error.what(), "tweak_unavailable") ? "not_found" : "operation_failed");
        }
        return ctl_reply({{"ok", true}});
    }
    const auto id = args["id"].get<std::string>();
    if (const char *refusal = rctl::files::packageRemovalRefusal(id)) ctl_fail(refusal);
    CtlJSON result = ctl_take_json(rctl_pkg_remove(id.c_str()), "operation_failed");
    const auto output = ctl_bounded_text(result.value("output", std::string()), 40 * 1024);
    return ctl_reply({{"ok", result.value("ok", false)}, {"output", output["text"]}, {"truncated", output["truncated"]}});
}

// Retirement started: work that waits on the device for this session stops
// now (a camera still waits up to four seconds otherwise), before the
// dispatcher drains it.
static char *ctl_session_cancel(const char *owner) {
    const std::string principal = ctl_principal(owner);
    bool cancel = false;
    {
        std::lock_guard<std::mutex> lock(guestStillMutex);
        if (guestStill && guestStill->owner == principal && !guestStill->ended) {
            guestStill->ended = true;
            guestStill->jpeg = nil;
            guestStillCond.notify_all();
            cancel = true;
        }
    }
    if (cancel) notify_post("com.greatlove.rctl.cam.guest.cancel");
    return strdup("{\"ok\":true}");
}

// Release everything this session owns, and what its controller principal
// owns once no other live session of that principal is left. Confirmed only
// when every step ran; none of these local calls can leave work pending.
static char *ctl_session_end(const char *owner) {
    const std::string principal = ctl_principal(owner);
    // A still the app has not finished handing back keeps retirement pending.
    std::shared_ptr<GuestStill> still;
    {
        std::lock_guard<std::mutex> lock(guestStillMutex);
        if (guestStill && guestStill->owner == principal) {
            still = guestStill;
            still->ended = true;
            still->jpeg = nil;
            guestStillCond.notify_all();
        }
    }
    if (still) {
        notify_post("com.greatlove.rctl.cam.guest.cancel");
        std::unique_lock<std::mutex> lock(guestStillMutex);
        if (!guestStillCond.wait_until(lock, std::chrono::steady_clock::now() + std::chrono::milliseconds(700),
                                       [&] { return still->stopped || !still->handed; })) {
            ctl_fail("operation_failed");   // status >= 400: retirement stays pending
        }
        if (guestStill == still) guestStill.reset();
    }
    {
        std::lock_guard<std::mutex> lock(guestResourcesMutex);
        // Decided under the capture lock: a sibling that acquires resources
        // takes it too, and is live (lease-current) while it does.
        const bool last = rctl_webrtc_controller_principal_last(owner);
        const std::string owning = ctl_owner(owner);
        auto retired = gCaptureRegistry.retire(principal, last ? owning : std::string(), audio_capture_desired(), rctl_mic_listen_wanted());
        // The principal's other sessions keep its recordings, but camera
        // control lasts only while one of them still shows the camera: after
        // switching back to the screen, another controller may take it.
        if (!last && !rctl_webrtc_controller_principal_camera_live(owner))
            gCaptureRegistry.release(rctl::ExclusiveCapture::CameraControl, owning);
        if (retired.stopPlayback) audio_capture_set(false, nullptr, 0);
        if (retired.stopRoomMic) rctl_mic_set_listen(false);
        if (retired.micRecord) rctl_mic_set_record(false, true);
        if (retired.cameraRecord) rctl_camera_record_discard();
    }
    {
        // A guest that took the output since keeps its choice.
        std::lock_guard<std::mutex> lock(guestResourcesMutex);
        bool restore = false;
        pthread_mutex_lock(&gAudioOutputLock);
        if (gDeviceAudioWriter == owner) {
            gDeviceAudioWriter.clear();
            restore = !gDeviceAudioEnabled && !guestResources.count("output");
        }
        pthread_mutex_unlock(&gAudioOutputLock);
        if (restore) set_device_audio_enabled(true);
    }
    return strdup("{\"ok\":true}");
}

static char *controller_device_action_body(const char *owner, const char *operation, const char *arguments, int *status) {
    try {
        if (!owner || !operation || !arguments) ctl_fail("invalid_request");
        const std::string op(operation);
        const CtlJSON args = CtlJSON::parse(arguments);
        if (op == "session.cancel") return ctl_session_cancel(owner);
        if (op == "session.end") return ctl_session_end(owner);
        ctl_current(owner);
        if (op == "device.info") return ctl_reply(ctl_take_json(sb_query(RCTL_Q_DEVINFO, NULL, 0, 1.5), "device_timeout"));
        if (op == "device.diagnostics") return ctl_reply(ctl_take_json(rctl_diagnostics_json(), "operation_failed"));
        if (op == "screen.quality.get") return ctl_quality(args, false);
        if (op == "screen.quality.set") return ctl_quality(args, true);
        if (op == "input.text") {
            ctl_type_text(owner, args["text"].get<std::string>());
            return ctl_reply({{"typed", args["text"].get<std::string>().size()}});
        }
        if (op == "device.brightness") {
            int permille = (int)(args["value"].get<double>() * 1000 + 0.5);
            ipc_key(0xF1, std::min(permille, 1000), 1);   // page 0xF1: SpringBoard sets UIScreen brightness
            return ctl_reply({{"ok", true}});
        }
        if (op == "device.orientation.get" || op == "device.orientation.set") {
            uint8_t target = op == "device.orientation.get" ? 255 : (uint8_t)args["orientation"].get<int>();
            CtlJSON result = ctl_take_json(sb_query(RCTL_Q_ORIENTATION, (const char *)&target, 1, 2.0), "device_timeout");
            if (result.contains("error")) ctl_fail("operation_failed");
            return ctl_reply(result);
        }
        if (op == "apps.list") {
            CtlJSON apps = ctl_take_json(sb_query(RCTL_Q_APPLIST, NULL, 0, 3.0), "device_timeout");
            return ctl_reply(ctl_page(apps, args["cursor"].get<int64_t>(), "apps"));
        }
        if (op == "apps.launch") {
            const auto bundle = args["bundle"].get<std::string>();
            ctl_send(RCTL_MSG_LAUNCH, bundle.data(), (uint32_t)bundle.size());
            return ctl_reply({{"ok", true}});
        }
        if (op == "apps.open_url") {
            const auto url = args["url"].get<std::string>();
            ctl_send(RCTL_MSG_OPENURL, url.data(), (uint32_t)url.size());
            return ctl_reply({{"ok", true}});
        }
        if (op == "device.alert") {
            const auto payload = args["title"].get<std::string>() + "\n" + args["message"].get<std::string>();
            ctl_send(RCTL_MSG_ALERT, payload.data(), (uint32_t)payload.size());
            return ctl_reply({{"ok", true}});
        }
        if (op == "device.toast") {
            const auto text = args["text"].get<std::string>();
            ctl_send(RCTL_MSG_TOAST, text.data(), (uint32_t)text.size());
            return ctl_reply({{"ok", true}});
        }
        if (op == "device.fx") { ctl_fx(args); return ctl_reply({{"ok", true}}); }
        if (op == "clipboard.read") {
            std::unique_ptr<char, decltype(&free)> clip(sb_query(RCTL_Q_CLIPBOARD, NULL, 0, 1.5), free);
            if (!clip) ctl_fail("device_timeout");
            return ctl_reply(ctl_bounded_text(clip.get(), rctl::controller::clipboardBytes));
        }
        if (op == "clipboard.write") {
            const auto text = args["text"].get<std::string>();
            ctl_send(RCTL_MSG_SETCLIP, text.data(), (uint32_t)text.size());
            return ctl_reply({{"ok", true}});
        }
        if (op == "audio.output.get") {
            CtlJSON result = ctl_take_json(audio_output_status_json(), "operation_failed");
            result.erase("ok");
            return ctl_reply(result);
        }
        if (op == "audio.output.set") return ctl_output(owner, args);
        if (op == "system.inventory") {
            const auto kind = args["kind"].get<std::string>();
            char *raw = kind == "packages" ? rctl_packages_json() : kind == "tweaks" ? rctl_tweaks_json() : rctl_dylibs_json();
            CtlJSON all = ctl_take_json(raw, "operation_failed");
            return ctl_reply(ctl_page(all.value(kind, CtlJSON::array()), args["cursor"].get<int64_t>(), "items"));
        }
        if (op == "system.pkg_meta") return ctl_reply(ctl_take_json(rctl_pkg_meta_json(args["id"].get<std::string>().c_str()), "operation_failed"));
        if (op == "system.pkg_files") {
            CtlJSON all = ctl_take_json(rctl_pkg_files_json(args["id"].get<std::string>().c_str()), "operation_failed");
            return ctl_reply(ctl_page(all.value("files", CtlJSON::array()), args["cursor"].get<int64_t>(), "files"));
        }
        if (op == "system.owner") return ctl_reply(ctl_take_json(rctl_owner_json(args["path"].get<std::string>().c_str()), "operation_failed"));
        if (op == "audio.playback.start" || op == "audio.playback.stop")
            return ctl_listen(owner, rctl::SharedCapture::Playback, op == "audio.playback.start");
        if (op == "audio.playback.status") return ctl_listen_status(owner, rctl::SharedCapture::Playback);
        if (op == "audio.microphone.start" || op == "audio.microphone.stop")
            return ctl_listen(owner, rctl::SharedCapture::RoomMic, op == "audio.microphone.start");
        if (op == "audio.microphone.status") return ctl_listen_status(owner, rctl::SharedCapture::RoomMic);
        if (op.rfind("audio.record.", 0) == 0) return ctl_mic_record(owner, op);
        if (op == "talk.route.get" || op == "talk.route.set") {
            if (op == "talk.route.set") {
                const auto mode = args["mode"].get<std::string>();
                const int route = mode == "speaker" ? RCTL_TALK_SPEAKER : mode == "mic" ? RCTL_TALK_VIRTUAL_MIC : RCTL_TALK_BOTH;
                // A session without a mic-in channel (the camera PeerConnection)
                // has no route of its own to choose.
                if (!rctl_webrtc_controller_talk_route(owner, route))
                    ctl_fail(rctl_webrtc_controller_operations_current(owner) ? "operation_unavailable" : "access_ended");
            }
            const int selected = rctl_webrtc_controller_talk_route_get(owner);
            const int effective = selected < 0 ? rctl_vmic_route() : selected;
            const char *mode = effective == RCTL_TALK_VIRTUAL_MIC ? "mic" : effective == RCTL_TALK_BOTH ? "both" : "speaker";
            return ctl_reply({{"mode", mode}, {"session", selected >= 0}});
        }
        if (op == "camera.snapshot") return ctl_camera_snapshot(owner, args);
        if (op.rfind("camera.", 0) == 0) return ctl_camera(owner, op, args);
        if (op.rfind("files.", 0) == 0) return ctl_reply(rctl::files::perform(op, args));
        if (op.rfind("media.", 0) == 0) return ctl_media(op, args);
        if (op == "screen.snapshot") return ctl_screen_snapshot(owner);
        if (op == "capture.download") return ctl_capture_download(owner, args);
        if (op.rfind("system.", 0) == 0) return ctl_system(owner, op, args);
        ctl_fail("operation_unavailable");
    } catch (const ControllerError &error) {
        *status = 400;
        return strdup(CtlJSON{{"error", error.what()}}.dump().c_str());
    } catch (const rctl::transfer::Failure &error) {
        *status = 400;
        return strdup(CtlJSON{{"error", error.what()}}.dump().c_str());
    } catch (const std::exception &) {
        *status = 500;
        return strdup("{\"error\":\"operation_failed\"}");
    }
}
// Runs on GCD workers (global queues never drain a pool per work item) and on
// the bridge's authorization thread, which has none: snapshots, inventories
// and diagnostics are released when the call returns.
static char *controller_device_action(const char *owner, const char *operation, const char *arguments, int *status) {
    @autoreleasepool { return controller_device_action_body(owner, operation, arguments, status); }
}
}
