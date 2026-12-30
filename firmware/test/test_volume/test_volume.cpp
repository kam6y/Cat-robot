#include <unity.h>
#include <cstdint>
#include <vector>

#include "catneck/VolumeKey.h"
#include "catneck/VolumePeer.h"

using namespace catneck;

void setUp() {}
void tearDown() {}

namespace {
struct Output : VolumeOutput {
    std::vector<uint8_t> reports;
    int disconnects = 0;
    bool fail = false;

    bool send(uint8_t bits) override {
        reports.push_back(bits);
        return !fail;
    }
    bool reachable() override { return true; }
    void disconnect() override { ++disconnects; }
};

// 実際の接続と購読の世代で、届く相手かどうかを決める。
struct PeerOutput : Output {
    VolumePeer current;
    VolumePeer request;
    bool resubscribeOnRelease = false;

    PeerOutput() {
        current.connect(7);
        current.subscribe(7, true);
        request = current;
    }
    bool send(uint8_t bits) override {
        if (bits == 0 && resubscribeOnRelease) {  // 送信の途中で購読が解除され、すぐ戻った
            current.subscribe(7, false);
            current.subscribe(7, true);
        }
        return Output::send(bits);
    }
    bool reachable() override { return current.accepts(request, true, true); }
};
}  // namespace

void test_one_press_one_release_and_no_overlap() {
    Output out;
    VolumeKey key(out);
    TEST_ASSERT_TRUE(key.press(1, 0));
    TEST_ASSERT_FALSE(key.ready());
    TEST_ASSERT_FALSE(key.press(2, 20));
    key.tick(39);
    TEST_ASSERT_EQUAL(1, out.reports.size());
    key.tick(40);
    TEST_ASSERT_TRUE(key.ready());
    TEST_ASSERT_TRUE(key.press(2, 41));
    key.tick(81);
    key.tick(200);
    const uint8_t expected[] = {1, 0, 2, 0};
    TEST_ASSERT_EQUAL(4, out.reports.size());
    TEST_ASSERT_EQUAL_UINT8_ARRAY(expected, out.reports.data(), 4);
}

void test_press_failed() {
    Output out;
    VolumeKey key(out);
    TEST_ASSERT_FALSE(key.press(0, 0));
    TEST_ASSERT_FALSE(key.press(3, 0));
    TEST_ASSERT_TRUE(out.reports.empty());
    out.fail = true;
    TEST_ASSERT_FALSE(key.press(1, 10));
    key.tick(250);
    TEST_ASSERT_EQUAL(1, out.reports.size());
    TEST_ASSERT_TRUE(key.ready());
    TEST_ASSERT_EQUAL(0, out.disconnects);
}

void test_release_even_on_notify_failure() {
    Output out;
    VolumeKey key(out);
    TEST_ASSERT_TRUE(key.press(1, 0));
    out.fail = true;
    key.tick(40);
    TEST_ASSERT_FALSE(key.ready());
    TEST_ASSERT_EQUAL_UINT8(0, out.reports.back());
    key.tick(180);
    TEST_ASSERT_EQUAL(0, out.disconnects);
    key.tick(200);
    key.tick(220);
    TEST_ASSERT_EQUAL(1, out.disconnects);
    TEST_ASSERT_FALSE(key.press(2, 240));
    out.fail = false;
    key.reset();
    TEST_ASSERT_TRUE(key.press(2, 260));
}

void test_failed_release_retries_only_release() {
    Output out;
    VolumeKey key(out);
    TEST_ASSERT_TRUE(key.press(2, 20));
    out.fail = true;
    key.tick(60);
    out.fail = false;
    key.tick(80);
    const uint8_t expected[] = {2, 0, 0};
    TEST_ASSERT_EQUAL(3, out.reports.size());
    TEST_ASSERT_EQUAL_UINT8_ARRAY(expected, out.reports.data(), 3);
    TEST_ASSERT_TRUE(key.ready());
    TEST_ASSERT_EQUAL(0, out.disconnects);
}

void test_reset_while_pressed() {
    Output out;
    VolumeKey key(out);
    TEST_ASSERT_TRUE(key.press(1, 0));
    key.reset();
    key.tick(300);
    TEST_ASSERT_EQUAL(1, out.reports.size());
    TEST_ASSERT_EQUAL(0, out.disconnects);
    TEST_ASSERT_TRUE(key.ready());
}

void test_unsubscribe_during_press() {
    PeerOutput out;
    VolumeKey key(out);
    TEST_ASSERT_TRUE(key.press(2, 0));
    out.current.subscribe(7, false);
    key.tick(20);
    key.tick(300);
    TEST_ASSERT_EQUAL(1, out.disconnects);
    TEST_ASSERT_FALSE(key.ready());
    TEST_ASSERT_EQUAL(1, out.reports.size());
}

// 送信に成功しても、購読が変わっていれば iPhone は離したことを受け取っていないかもしれない。
void test_resubscribe_while_releasing_disconnects() {
    PeerOutput out;
    out.resubscribeOnRelease = true;
    VolumeKey key(out);
    TEST_ASSERT_TRUE(key.press(1, 0));
    key.tick(40);
    key.tick(60);
    TEST_ASSERT_EQUAL(1, out.disconnects);
    TEST_ASSERT_FALSE(key.ready());
    TEST_ASSERT_FALSE(key.press(2, 80));
    const uint8_t expected[] = {1, 0};
    TEST_ASSERT_EQUAL(2, out.reports.size());
    TEST_ASSERT_EQUAL_UINT8_ARRAY(expected, out.reports.data(), 2);
}

// 押下中に届いた要求は、離した後に取り出しても押さない。離した後の要求は受け付ける。
void test_request_received_during_press_is_not_run_after_release() {
    PeerOutput out;
    VolumeKey key(out);
    TEST_ASSERT_TRUE(key.press(1, 0));
    const VolumePeer duringPress = out.current;
    key.tick(40);
    TEST_ASSERT_TRUE(key.ready());
    out.current.released();
    TEST_ASSERT_FALSE(out.current.accepts(duringPress, true, true));
    TEST_ASSERT_TRUE(out.current.accepts(out.current, true, true));
}

void test_elapsed_across_wrap_and_earlier_tick() {
    Output out;
    VolumeKey key(out);
    TEST_ASSERT_TRUE(key.press(1, 0xfffffff0u));
    key.tick(0xffffffefu);
    key.tick(0xfffffff8u);
    TEST_ASSERT_EQUAL(1, out.reports.size());
    key.tick(0x18);
    TEST_ASSERT_EQUAL(2, out.reports.size());
    TEST_ASSERT_EQUAL(0, out.reports.back());
    TEST_ASSERT_EQUAL(0, out.disconnects);
}

void test_volume_requires_same_subscribed_peer() {
    Output out;
    VolumeKey key(out);
    VolumePeer peer;
    peer.connect(7);
    const auto beforeSubscription = peer;
    peer.subscribe(9, true);
    TEST_ASSERT_FALSE(peer.subscribed);
    peer.subscribe(7, true);
    const auto request = peer;
    TEST_ASSERT_FALSE(peer.accepts(beforeSubscription, true, true));
    TEST_ASSERT_FALSE(peer.accepts(request, false, true));
    TEST_ASSERT_FALSE(peer.accepts(request, true, false));
    TEST_ASSERT_TRUE(peer.accepts(request, true, true));
    peer.subscribe(7, false);
    peer.subscribe(7, true);
    TEST_ASSERT_FALSE(peer.accepts(request, true, true));
    const auto queued = peer;
    peer.disconnect();
    TEST_ASSERT_FALSE(peer.accepts(queued, true, true));
    peer.connect(7);  // ハンドルが再利用されても、古い要求は届かない
    peer.subscribe(7, true);
    if (peer.accepts(queued, true, true)) key.press(1, 0);
    TEST_ASSERT_TRUE(out.reports.empty());
    TEST_ASSERT_TRUE(peer.accepts(peer, true, true));
}

void test_restored_subscription_can_arrive_before_connect() {
    VolumePeer peer;
    peer.subscribe(1, true);  // saved HID subscription restored 59 ms before onConnect
    const auto early = peer;
    TEST_ASSERT_FALSE(peer.accepts(early, true, true));
    peer.connect(1);
    TEST_ASSERT_TRUE(peer.accepts(peer, true, true));
    TEST_ASSERT_FALSE(peer.accepts(early, true, true));
    TEST_ASSERT_FALSE(peer.accepts(peer, false, true));
    TEST_ASSERT_FALSE(peer.accepts(peer, true, false));
    peer.subscribe(1, false);
    TEST_ASSERT_FALSE(peer.accepts(peer, true, true));
}

void test_early_subscription_cannot_follow_another_peer_or_a_reused_handle() {
    VolumePeer peer;
    peer.subscribe(1, true);
    peer.subscribe(1, false);
    peer.connect(1);
    TEST_ASSERT_FALSE(peer.subscribed);
    peer.disconnect();
    peer.subscribe(1, true);
    peer.connect(2);
    TEST_ASSERT_FALSE(peer.subscribed);
    peer.disconnect();
    peer.connect(1);
    TEST_ASSERT_FALSE(peer.subscribed);
    peer.disconnect();
    peer.subscribe(1, true);
    peer.disconnect();  // disconnected before acceptance
    peer.connect(1);
    TEST_ASSERT_FALSE(peer.subscribed);
}

int main(int, char**) {
    UNITY_BEGIN();
    RUN_TEST(test_restored_subscription_can_arrive_before_connect);
    RUN_TEST(test_early_subscription_cannot_follow_another_peer_or_a_reused_handle);
    RUN_TEST(test_one_press_one_release_and_no_overlap);
    RUN_TEST(test_press_failed);
    RUN_TEST(test_release_even_on_notify_failure);
    RUN_TEST(test_failed_release_retries_only_release);
    RUN_TEST(test_reset_while_pressed);
    RUN_TEST(test_unsubscribe_during_press);
    RUN_TEST(test_resubscribe_while_releasing_disconnects);
    RUN_TEST(test_request_received_during_press_is_not_run_after_release);
    RUN_TEST(test_elapsed_across_wrap_and_earlier_tick);
    RUN_TEST(test_volume_requires_same_subscribed_peer);
    return UNITY_END();
}
