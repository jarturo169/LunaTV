// SPDX-License-Identifier: GPL-3.0-only
#pragma once

#include <algorithm>
#include <cmath>

namespace lunanx::video
{
// Lightweight interpolation is useful only when the source has spare display
// ticks. Never require synthetic pictures to advance the real stream.
class FrameSmoothingPolicy
{
  public:
    void Reset() { *this = {}; }

    void Tick(double now)
    {
        if (last_tick_ > 0.0 && now - last_tick_ > 0.030)
            Suspend(now);
        last_tick_ = now;
    }

    bool NewFrame(double now)
    {
        const double gap = now - last_frame_;
        const bool valid = last_frame_ > 0.0 && gap >= 0.008 && gap <= 0.120;
        last_frame_ = now;
        if (!valid)
        {
            average_gap_ = 0.0;
            samples_ = 0;
            return false;
        }
        average_gap_ = samples_ == 0 ? gap : 0.75 * average_gap_ + 0.25 * gap;
        samples_ = std::min(samples_ + 1, 100);
        // At ~30 FPS and lower there is generally a free tick, unlike 50/60 FPS.
        // Require multiple observations to avoid mistaking one late frame for a cap.
        return samples_ >= 3 && gap >= 0.027 && average_gap_ >= 0.027 && !Suspended(now);
    }

    void Busy(double now) { Suspend(now); }
    void Submit(double milliseconds, double now)
    {
        if (milliseconds > 10.0)
            Suspend(now);
    }
    bool Suspended(double now) const { return now < suspended_until_; }

  private:
    void Suspend(double now) { suspended_until_ = std::max(suspended_until_, now + 1.5); }
    double last_tick_ = 0.0;
    double last_frame_ = 0.0;
    double average_gap_ = 0.0;
    double suspended_until_ = 0.0;
    int samples_ = 0;
};
} // namespace lunanx::video
