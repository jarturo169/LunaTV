// SPDX-License-Identifier: GPL-3.0-only
#include "stream/frame_smoothing_policy.hpp"
#include <cassert>

int main()
{
    using lunanx::video::FrameSmoothingPolicy;
    FrameSmoothingPolicy policy;
    // 60 FPS should not introduce synthetic frames or input delay.
    for (int i = 0; i < 30; ++i)
        assert(!policy.NewFrame(1.0 + i / 60.0));

    policy.Reset();
    // A 25 FPS stream has room for a generated picture at 50/60 Hz.
    assert(!policy.NewFrame(2.0));
    assert(!policy.NewFrame(2.04));
    assert(!policy.NewFrame(2.08));
    assert(policy.NewFrame(2.12));
    policy.Busy(2.13);
    assert(policy.Suspended(2.15));
    assert(!policy.NewFrame(2.16));
    assert(!policy.Suspended(3.64));

    // A long gap resets the estimate, rather than inventing missing video.
    assert(!policy.NewFrame(4.0));
    assert(!policy.NewFrame(4.04));
    assert(!policy.NewFrame(4.08));
    assert(policy.NewFrame(4.12));
    policy.Submit(14.5, 4.12);
    assert(!policy.NewFrame(4.16));
    assert(policy.Suspended(4.16));

    // If the display/UI can't keep up, prefer real pictures.
    policy.Reset();
    policy.Tick(5.0);
    policy.Tick(5.04);
    assert(policy.Suspended(5.05));
    policy.Reset();
    assert(!policy.Suspended(5.06));
}
