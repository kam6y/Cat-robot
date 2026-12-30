#pragma once

#include <cstdint>

namespace catneck {

// 接続・通知購読・押下ごとに世代を分ける。ハンドルは切断後すぐに再利用されることがある。
struct VolumePeer {
    uint16_t handle = 0xffff;
    uint32_t connection = 0;
    uint32_t subscription = 0;
    uint32_t release = 0;
    bool subscribed = false;
    // NimBLE can restore a bonded subscription before reporting the connection.
    uint16_t pending = 0xffff;

    void connect(uint16_t id) {
        handle = id;
        ++connection;
        subscribed = id != 0xffff && pending == id;
        pending = 0xffff;
    }
    void disconnect() { connect(0xffff); }
    void subscribe(uint16_t id, bool enabled) {
        if (id == 0xffff) return;
        if (handle == 0xffff) {
            if (enabled) pending = id;
            else if (pending == id) pending = 0xffff;
            return;
        }
        if (id != handle || subscribed == enabled) return;
        ++subscription;
        subscribed = enabled;
    }
    // キーを離し終えた。押下中に届いた要求は古い世代になり、後から取り出しても押さない。
    void released() { ++release; }
    bool accepts(const VolumePeer& request, bool encrypted, bool bonded) const {
        return encrypted && bonded && subscribed && request.subscribed && handle == request.handle &&
               connection == request.connection && subscription == request.subscription &&
               release == request.release;
    }
};

}  // namespace catneck
