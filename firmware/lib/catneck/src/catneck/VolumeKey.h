// iPhone の音量キーを 1 回押して離す（docs/superpowers/specs/2026-12-30-carot-voice-volume-design.md）。
// 首の状態には触れない。呼び出しは loop() からだけ行う。
#pragma once

#include <cstdint>

namespace catneck {

class VolumeOutput {
public:
    virtual ~VolumeOutput() = default;
    virtual bool send(uint8_t bits) = 0;  // bit0=上げる、bit1=下げる、0=離す。送信できたら true
    virtual bool reachable() = 0;  // 押した相手が、同じ接続と購読のまま受け取れるか
    virtual void disconnect() = 0;
};

class VolumeKey {
public:
    static constexpr int32_t kHoldMs = 40;
    static constexpr int32_t kReleaseDeadlineMs = 200;

    explicit VolumeKey(VolumeOutput& output) : output_(output) {}

    // direction は 1=上げる、2=下げる。押下は送り直さない。
    bool press(uint8_t direction, uint32_t nowMs) {
        if (state_ != State::Ready || direction < 1 || direction > 2) return false;
        if (!output_.send(direction)) return false;
        pressedAtMs_ = nowMs;
        state_ = State::Pressed;
        return true;
    }

    void tick(uint32_t nowMs) {
        if (state_ != State::Pressed) return;
        // 購読が解除されると離す通知を送れないので、接続ごと切る。
        if (!output_.reachable()) return block();
        // 符号付きの差なら、uint32 の折り返しをまたいでも、tick の時刻が押下より前でも正しく比べられる
        const int32_t heldMs = static_cast<int32_t>(nowMs - pressedAtMs_);
        if (heldMs < kHoldMs) return;
        if (output_.send(0)) {
            // 購読解除と重なると、送信に成功しても受け取られない。離せたとみなさず、接続を切る。
            if (!output_.reachable()) return block();
            state_ = State::Ready;
        } else if (heldMs >= kReleaseDeadlineMs) {
            block();
        }
    }

    // 接続が切れた・新しくつながったとき。前の接続の押下は引き継がない。
    void reset() { state_ = State::Ready; }

    // キーだけの状態。暗号化と購読は送信側で合わせて判定する。
    bool ready() const { return state_ == State::Ready; }

private:
    enum class State : uint8_t { Ready, Pressed, Blocked };

    void block() {
        state_ = State::Blocked;  // reset() まで押せない
        output_.disconnect();
    }

    VolumeOutput& output_;
    uint32_t pressedAtMs_ = 0;
    State state_ = State::Ready;
};

}  // namespace catneck
