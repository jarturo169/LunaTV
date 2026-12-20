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
    static constexpr std::size_t kCapacity = 3;
    static constexpr double kPrimeWaitMs = 20.0;
    static constexpr double kMaxAgeMs = 65.0;

    using Metrics = FramePresentationMetrics;

    explicit FramePresentationQueue(bool buffered = false) : buffered_(buffered)
    {
        metrics_.capacity = buffered ? kCapacity : 1;
    }

    bool Buffered() const { return buffered_; }

    // True when a previously empty queue becomes nonempty. Frame is owned
    // by this function; rejected/evicted frames are destroyed immediately.
    bool Push(Frame frame, double now, double pts = std::numeric_limits<double>::quiet_NaN())
    {
        if (!buffered_)
        {
            const bool notify = frames_.empty();
            if (!notify)
            {
                ++metrics_.replaced;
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
            return false;
        }
        frames_.insert(position, Entry{std::move(frame), now, pts});
        // Under sustained overload, favor recent pictures instead of latency.
        if (frames_.size() > kCapacity)
        {
            frames_.pop_front();
            ++metrics_.replaced;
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
            if (buffered_ && consecutive_empty_ < 2)
                ++consecutive_empty_;
            if (buffered_ && consecutive_empty_ >= 2)
                priming_ = true;
            return {};
        }
        consecutive_empty_ = 0;
        if (buffered_ && priming_ && frames_.size() < 2 &&
            now - frames_.front().arrival < kPrimeWaitMs)
        {
            ++metrics_.prime_waits;
            return {};
        }
        priming_ = false;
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
        metrics_.replaced += old_size - frames_.size();
        if (frames_.empty() && old_size != 0)
            priming_ = true;
    }

    bool buffered_;
    bool priming_ = true;
    unsigned consecutive_empty_ = 0;
    double last_pts_ = std::numeric_limits<double>::quiet_NaN();
    std::deque<Entry> frames_;
    Metrics metrics_;
};

} // namespace lunaone::stream
