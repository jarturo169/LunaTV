// SPDX-License-Identifier: GPL-3.0-only
#pragma once
#include <algorithm>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <deque>
#include <functional>
#include <mutex>
#include <span>
#include <thread>
#include <utility>
#include <vector>
#ifdef __APPLE__
#include <pthread.h>
#endif

namespace lunaone::stream {
// One producer (WebRTC) and one decoder thread. Never wait for VideoToolbox
// on the network thread. An overflow invalidates the dependent H.264 chain.
class VideoDecodeWorker {
    using Clock = std::chrono::steady_clock;
    using Bytes = std::vector<std::uint8_t>;
    struct Unit { Bytes bytes; std::uint32_t timestamp; Clock::time_point arrival; };
public:
    using Decode = std::function<bool(std::span<const std::uint8_t>, std::uint32_t, bool)>;
    static constexpr std::size_t kMaxUnits = 12;
    static constexpr std::size_t kMaxBytes = 8 * 1024 * 1024;
    static constexpr auto kMaxAge = std::chrono::milliseconds(100);
    struct Metrics {
        std::size_t depth = 0, peak_depth = 0, peak_burst = 0;
        std::uint64_t discarded = 0, overflows = 0, failures = 0;
        double peak_arrival_gap_ms = 0, peak_wait_ms = 0, peak_submit_ms = 0;
    };
    explicit VideoDecodeWorker(Decode decode) : decode_(std::move(decode)), worker_([this] { Run(); }) {}
    ~VideoDecodeWorker() {
        {
            std::lock_guard lock(mutex_);
            stopped_ = true;
            queue_.clear();
            queued_bytes_ = 0;
        }
        ready_.notify_one();
        worker_.join();
    }
    VideoDecodeWorker(const VideoDecodeWorker&) = delete;
    VideoDecodeWorker& operator=(const VideoDecodeWorker&) = delete;

    bool Enqueue(std::span<const std::uint8_t> bytes, std::uint32_t timestamp) {
        const auto now = Clock::now();
        std::lock_guard lock(mutex_);
        if (stopped_) return false;
        if (last_arrival_ != Clock::time_point{}) {
            const auto gap = Ms(now - last_arrival_);
            metrics_.peak_arrival_gap_ms = std::max(metrics_.peak_arrival_gap_ms, gap);
            burst_ = gap <= 4.0 ? burst_ + 1 : 1;
        } else burst_ = 1;
        last_arrival_ = now;
        metrics_.peak_burst = std::max(metrics_.peak_burst, burst_);
        if (queue_.size() >= kMaxUnits || bytes.size() > kMaxBytes - queued_bytes_ ||
            (!queue_.empty() && now - queue_.front().arrival > kMaxAge)) {
            ++metrics_.overflows;
            ++metrics_.discarded;
            InvalidateLocked();
            return false;
        }
        queue_.push_back({Bytes(bytes.begin(), bytes.end()), timestamp, now});
        queued_bytes_ += bytes.size();
        metrics_.peak_depth = std::max(metrics_.peak_depth, queue_.size());
        ready_.notify_one();
        return true;
    }
    // Called on the WebRTC thread on transport discontinuities.
    void Discontinuity() {
        std::lock_guard lock(mutex_);
        InvalidateLocked();
        // The network thread already knows recovery is needed.
        request_ = false;
    }
    bool TakeKeyframeRequest() {
        std::lock_guard lock(mutex_);
        return std::exchange(request_, false);
    }
    Metrics Stats() const {
        std::lock_guard lock(mutex_);
        auto m = metrics_;
        m.depth = queue_.size();
        return m;
    }
private:
    static double Ms(Clock::duration d) { return std::chrono::duration<double, std::milli>(d).count(); }
    void InvalidateLocked() {
        metrics_.discarded += queue_.size();
        queue_.clear();
        queued_bytes_ = 0;
        reset_ = request_ = true;
    }
    void Run() {
#ifdef __APPLE__
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0);
#endif
        for (;;) {
            Unit unit;
            bool reset = false;
            {
                std::unique_lock lock(mutex_);
                ready_.wait(lock, [this] { return stopped_ || !queue_.empty(); });
                if (stopped_) return;
                const auto wait = Clock::now() - queue_.front().arrival;
                metrics_.peak_wait_ms = std::max(metrics_.peak_wait_ms, Ms(wait));
                if (wait > kMaxAge) {
                    ++metrics_.overflows;
                    InvalidateLocked();
                    continue;
                }
                unit = std::move(queue_.front());
                queued_bytes_ -= unit.bytes.size();
                queue_.pop_front();
                reset = std::exchange(reset_, false);
            }
            const auto start = Clock::now();
            bool accepted = false;
            try { accepted = decode_(unit.bytes, unit.timestamp, reset); } catch (...) {}
            {
                std::lock_guard lock(mutex_);
                metrics_.peak_submit_ms = std::max(metrics_.peak_submit_ms, Ms(Clock::now() - start));
                if (!accepted && !stopped_) {
                    ++metrics_.failures;
                    ++metrics_.discarded;
                    InvalidateLocked();
                }
            }
        }
    }

    Decode decode_;
    mutable std::mutex mutex_;
    std::condition_variable ready_;
    std::deque<Unit> queue_;
    std::size_t queued_bytes_ = 0, burst_ = 0;
    Clock::time_point last_arrival_ {};
    Metrics metrics_;
    bool stopped_ = false, reset_ = false, request_ = false;
    std::thread worker_; // Start only after other members are initialized.
};
} // namespace lunaone::stream
