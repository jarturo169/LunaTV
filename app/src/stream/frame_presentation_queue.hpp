// SPDX-License-Identifier: GPL-3.0-only
#pragma once

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <deque>
#include <limits>
#include <utility>

namespace lunaone::stream {

struct FramePresentationMetrics
{
    std::size_t depth = 0;
    std::size_t capacity = 1;
    std::uint64_t replaced = 0;
    std::uint64_t overflow = 0;
    std::uint64_t expired = 0;
    std::uint64_t rejected_pts = 0;
    std::size_t target = 1;
    double peak_arrival_gap_ms = 0.0;
    std::size_t peak_burst = 0;
    std::uint64_t empty_polls = 0;
    std::uint64_t prime_waits = 0;
    double last_wait_ms = 0.0;
};

// A bounded, non-blocking (caller synchronizes) queue for a display-driven
// consumer. Times are monotonic milliseconds; PTS is in seconds.
template<class Frame>
class FramePresentationQueue
{
  public:
    static constexpr std::size_t kCapacity = 8;
    static constexpr std::size_t kInitialTarget = 4;
    static constexpr std::size_t kMaxTarget = 6;
    static constexpr double kPrimeWaitMs = 95.0;
    static constexpr double kMaxAgeMs = 140.0;

    using Metrics = FramePresentationMetrics;

    explicit FramePresentationQueue(bool buffered = false) : buffered_(buffered)
    {
        metrics_.capacity = buffered ? kCapacity : 1;
        metrics_.target = buffered ? kInitialTarget : 1;
    }

    bool Buffered() const { return buffered_; }

    // True when a previously empty queue becomes nonempty. Frame is owned
    // by this function; rejected/evicted frames are destroyed immediately.
    bool Push(Frame frame, double now, double pts = std::numeric_limits<double>::quiet_NaN())
    {
        // Diagnose clustered decoder output independently of queue decisions.
        if (std::isfinite(last_arrival_))
        {
            const double gap = now - last_arrival_;
            metrics_.peak_arrival_gap_ms = std::max(metrics_.peak_arrival_gap_ms, gap);
            burst_ = gap >= 0.0 && gap <= 4.0 ? burst_ + 1 : 1;
        }
        else
            burst_ = 1;
        last_arrival_ = now;
        metrics_.peak_burst = std::max(metrics_.peak_burst, burst_);
        if (!buffered_)
        {
            const bool notify = frames_.empty();
            if (!notify)
            {
                ++metrics_.replaced;
                ++metrics_.overflow;
                frames_.clear();
            }
            frames_.push_back({std::move(frame), now, pts});
            return notify;
        }

        Expire(now);
        const bool notify = frames_.empty();
        if (std::isfinite(pts) && std::isfinite(last_pts_) && pts <= last_pts_)
        {
            ++metrics_.replaced;
            ++metrics_.rejected_pts;
            return false;
        }
        // VideoToolbox callbacks can finish out of order. Sort valid PTS
        // inside the tiny queue; invalid timestamps retain arrival order.
        auto position = std::find_if(frames_.begin(), frames_.end(), [pts](const Entry& entry) {
            return std::isfinite(pts) && std::isfinite(entry.pts) && entry.pts >= pts;
        });
        if (position != frames_.end() && position->pts == pts)
        {
            ++metrics_.replaced;
            ++metrics_.rejected_pts;
            return false;
        }
        frames_.insert(position, Entry{std::move(frame), now, pts});
        // Under sustained overload, favor recent pictures instead of latency.
        if (frames_.size() > kCapacity)
        {
            frames_.pop_front();
            ++metrics_.replaced;
            ++metrics_.overflow;
        }
        return notify;
    }

    Frame Pop(double now)
    {
        if (buffered_)
            Expire(now);
        if (frames_.empty())
        {
            ++metrics_.empty_polls;
            healthy_ticks_ = 0;
            if (buffered_ && consecutive_empty_ < 2)
                ++consecutive_empty_;
            // Increase prefill only once per actual starvation episode,
            // not on every empty startup poll or when a 30 FPS stream
            // naturally has alternating empty ticks.
            if (buffered_ && consecutive_empty_ >= 2 && !priming_)
            {
                metrics_.target = std::min(kMaxTarget, metrics_.target + 1);
                priming_ = true;
            }
            return {};
        }
        consecutive_empty_ = 0;
        if (buffered_ && priming_ && frames_.size() < metrics_.target &&
            now - frames_.front().arrival < kPrimeWaitMs)
        {
            ++metrics_.prime_waits;
            return {};
        }
        priming_ = false;
        // A recovered stream can use a smaller target on its next rebuffer.
        // Do not discard currently queued pictures just to reduce the target.
        if (buffered_ && ++healthy_ticks_ >= 480)
        {
            healthy_ticks_ = 0;
            if (metrics_.target > kInitialTarget)
                --metrics_.target;
        }
        auto& next = frames_.front();
        metrics_.last_wait_ms = std::max(0.0, now - next.arrival);
        if (std::isfinite(next.pts))
            last_pts_ = next.pts;
        Frame result = std::move(next.frame);
        frames_.pop_front();
        return result;
    }

    // Decoder/session discontinuity: discard pending pictures and reset the
    // PTS epoch, retaining cumulative diagnostic counters.
    void Clear()
    {
        frames_.clear();
        priming_ = true;
        consecutive_empty_ = 0;
        last_pts_ = std::numeric_limits<double>::quiet_NaN();
        metrics_.last_wait_ms = 0.0;
        metrics_.target = buffered_ ? kInitialTarget : 1;
        last_arrival_ = std::numeric_limits<double>::quiet_NaN();
        burst_ = 0;
        healthy_ticks_ = 0;
    }

    Metrics Stats() const
    {
        auto result = metrics_;
        result.depth = frames_.size();
        return result;
    }

  private:
    struct Entry { Frame frame; double arrival; double pts; };

    void Expire(double now)
    {
        // Check every element: PTS order isn't necessarily arrival order.
        const auto old_size = frames_.size();
        std::erase_if(frames_, [now](const Entry& entry) { return now - entry.arrival > kMaxAgeMs; });
        const auto expired = old_size - frames_.size();
        metrics_.replaced += expired;
        metrics_.expired += expired;
        if (frames_.empty() && old_size != 0)
            priming_ = true;
    }

    bool buffered_;
    bool priming_ = true;
    unsigned consecutive_empty_ = 0;
    unsigned healthy_ticks_ = 0;
    double last_arrival_ = std::numeric_limits<double>::quiet_NaN();
    std::size_t burst_ = 0;
    double last_pts_ = std::numeric_limits<double>::quiet_NaN();
    std::deque<Entry> frames_;
    Metrics metrics_;
};

} // namespace lunaone::stream
