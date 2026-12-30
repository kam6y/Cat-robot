// BLE GATT サーバ（NimBLE）。設計書 §4.6。コールバックはイベントをキューに積むだけで、コアには loop から触る。
#pragma once

#include <NimBLEDevice.h>

#include <cstddef>
#include <cstdint>

#include "BleHooks.h"
#include "catneck/Supervisor.h"
#include "catneck/VolumeKey.h"
#include "catneck/VolumePeer.h"

namespace catneck {

class BleTransport : public BleHooks, private VolumeOutput {
public:
    struct BleEvent {
        enum class Kind : uint8_t { CommandWrite, CalibrationWrite, LimitsWrite, LinkUp, LinkDown };
        Kind kind;
        uint8_t len;
        uint8_t data[20];
        VolumePeer peer;
    };

    void begin(Supervisor& supervisor, uint32_t nowMillis);
    // キューを取り出してコアへ流し、ペアリング窓の状態を Supervisor に反映する
    void poll(uint32_t nowMillis);
    void tickVolume(uint32_t nowMillis);
    // Read 用のスナップショットを特性へコピーする（コールバックからコアを読まないため）
    void setCharacteristicValues(const Status& status, const CalibrationData& cal, const LimitsData& limits);
    // 200 ms ごと、または changed なら即時に Status を Notify する
    void publishStatus(const Status& status, bool changed, uint32_t nowMillis);
    bool pairOpen(uint32_t nowMillis) const;

    // BleHooks
    void clearBonds() override;
    void openPairWindow() override;
    bool volumeReady() override;
    bool sendVolumeKey(uint8_t direction, uint32_t nowMillis) override;
    void fillInfo(char* out, size_t cap) override;

    // NimBLE のタスクから呼ばれる（コールバック用。外からは使わない）
    void pushEvent(BleEvent::Kind kind, const uint8_t* data, size_t len, uint16_t from = 0xffff);
    void onVolumeSubscription(uint16_t handle, bool enabled);
    void onPeerConnected(NimBLEConnInfo& connInfo);
    void onPeerDisconnected(NimBLEConnInfo& connInfo);
    void onPeerAuthenticated(NimBLEConnInfo& connInfo);

private:
    static constexpr size_t kQueueSize = 16;
    static constexpr uint32_t kPairWindowMs = 60000;

    bool popEvent(BleEvent& out);
    void handleEvent(const BleEvent& event, uint32_t nowMillis);
    VolumePeer currentPeer();
    bool canNotify(const VolumePeer& request);
    bool send(uint8_t bits) override;
    bool reachable() override;
    void disconnect() override;

    NimBLECharacteristic* volumeReport_ = nullptr;
    VolumeKey volumeKey_{*this};
    VolumePeer peer_;       // NimBLE側。mux_で保護する
    VolumePeer keyPeer_;    // loop側。現在のキーを送る相手
    bool disconnectPending_ = false;

    Supervisor* supervisor_ = nullptr;
    NimBLEServer* server_ = nullptr;
    NimBLECharacteristic* statusChar_ = nullptr;
    NimBLECharacteristic* calibrationChar_ = nullptr;
    NimBLECharacteristic* limitsChar_ = nullptr;
    char name_[16] = "CaRot-????";
    char address_[18] = "";

    BleEvent queue_[kQueueSize];
    volatile size_t head_ = 0;
    volatile size_t tail_ = 0;
    volatile uint32_t dropped_ = 0;
    portMUX_TYPE mux_ = portMUX_INITIALIZER_UNLOCKED;

    // ペアリング窓は「開いているか」と開始時刻で持つ（millis の折り返しで勝手に再び開かないように）
    bool windowOpen_ = false;
    uint32_t windowStartMillis_ = 0;
    // 受け入れた central は 1 台だけ。その接続ハンドルと、接続時点でボンド済みだったか
    volatile uint16_t acceptedHandle_ = 0xFFFF;
    volatile bool knownAtConnect_ = false;
    uint32_t lastNotifyMillis_ = 0;
    uint8_t lastStatus_[kStatusSize] = {};
};

}  // namespace catneck
