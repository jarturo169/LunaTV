// SPDX-License-Identifier: GPL-3.0-only
#include "stream/video_decode_worker.hpp"
#include <cassert>
#include <array>
#include <future>
#include <iostream>

using lunaone::stream::VideoDecodeWorker;
using namespace std::chrono_literals;
int main() {
    std::promise<void> entered, release, recovered;
    auto gate = release.get_future().share();
    auto entered_future = entered.get_future();
    auto recovered_future = recovered.get_future();
    std::array<std::uint8_t, 1> sample{17};
    VideoDecodeWorker worker([&](std::span<const std::uint8_t> bytes, std::uint32_t t, bool reset) {
        assert(bytes[0] == 17); // producer memory is copied before returning
        if (t == 1) {
            entered.set_value();
            gate.wait();
        }
        if (t == 100) {
            assert(reset);
            recovered.set_value();
        }
        return true;
    });
    assert(worker.Enqueue(sample, 1));
    assert(entered_future.wait_for(2s) == std::future_status::ready);
    for (std::size_t n = 0; n < VideoDecodeWorker::kMaxUnits; ++n)
        assert(worker.Enqueue(sample, static_cast<std::uint32_t>(n + 2)));
    assert(!worker.Enqueue(sample, 99));
    assert(worker.TakeKeyframeRequest());
    assert(!worker.TakeKeyframeRequest());
    assert(worker.Stats().depth == 0 && worker.Stats().discarded == VideoDecodeWorker::kMaxUnits + 1);
    assert(worker.Enqueue(sample, 100));
    sample[0] = 0;
    release.set_value();
    assert(recovered_future.wait_for(2s) == std::future_status::ready);
    std::cout << "Decoder worker: bounded queue, nonblocking producer, recovery and owned data OK\n";

    std::promise<void> failed;
    auto failure_future = failed.get_future();
    VideoDecodeWorker failing([&](std::span<const std::uint8_t>, std::uint32_t, bool) {
        failed.set_value();
        return false;
    });
    assert(failing.Enqueue(sample, 1));
    assert(failure_future.wait_for(2s) == std::future_status::ready);
    const auto until = std::chrono::steady_clock::now() + 2s;
    bool request = false;
    while (!(request = failing.TakeKeyframeRequest()) && std::chrono::steady_clock::now() < until)
        std::this_thread::sleep_for(1ms);
    assert(request && failing.Stats().failures == 1);
}
