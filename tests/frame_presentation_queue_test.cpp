// SPDX-License-Identifier: GPL-3.0-only
#include "stream/frame_presentation_queue.hpp"

#include <cassert>
#include <iostream>
#include <memory>

using lunaone::stream::FramePresentationQueue;

int main()
{
    // At 30 FPS and on other platforms, retain the previous latest-only behavior.
    FramePresentationQueue<int> latest;
    assert(latest.Push(1, 0.0, 0.0));
    assert(!latest.Push(2, 1.0, 1.0));
    assert(latest.Pop(100.0) == 2);
    assert(latest.Stats().replaced == 1);
    assert(latest.Stats().capacity == 1);

    // Startup, timeout, and bounded adaptation after an actual starvation.
    FramePresentationQueue<int> priming(true);
    assert(priming.Push(1, 0.0, 0.0));
    assert(priming.Pop(10.0) == 0);
    assert(priming.Stats().prime_waits == 1);
    assert(priming.Pop(33.0) == 1);
    assert(priming.Stats().last_wait_ms == 33.0);
    assert(priming.Pop(110.0) == 0);
    assert(priming.Pop(125.0) == 0);
    assert(priming.Stats().target == 3);
    assert(priming.Pop(140.0) == 0);
    assert(priming.Stats().target == 3);
    for (int i = 2; i <= 4; ++i)
        priming.Push(i, 150.0 + i, i / 60.0);
    assert(priming.Pop(160.0) == 2);

    // Out-of-order callbacks and duplicate/late PTS.
    FramePresentationQueue<int> ordered(true);
    ordered.Push(2, 0.0, 2.0);
    ordered.Push(1, 1.0, 1.0);
    ordered.Push(3, 2.0, 3.0);
    ordered.Push(4, 3.0, 4.0);
    assert(ordered.Pop(4.0) == 1);
    assert(!ordered.Push(9, 5.0, 1.0));
    assert(!ordered.Push(9, 6.0, 2.0));
    assert(ordered.Pop(7.0) == 2);
    assert(ordered.Stats().replaced == 2);
    assert(ordered.Stats().rejected_pts == 2);
    ordered.Clear();
    ordered.Push(3, 8.0, 0.0); // new decoder PTS epoch
    assert(ordered.Pop(41.0) == 3);

    // Bound latency: overflow and stale frames are distinguished.
    FramePresentationQueue<int> bounded(true);
    for (int i = 1; i <= 10; ++i)
        bounded.Push(i, static_cast<double>(i), i);
    assert(bounded.Stats().depth == 8);
    assert(bounded.Stats().overflow == 2);
    assert(bounded.Pop(11.0) == 3);
    assert(bounded.Pop(200.0) == 0);
    assert(bounded.Stats().depth == 0);
    assert(bounded.Stats().expired == 7);
    assert(bounded.Stats().replaced == 9);

    // Move-only ownership (as used by retained CVPixelBuffers).
    FramePresentationQueue<std::unique_ptr<int>> owning(true);
    owning.Push(std::make_unique<int>(1), 0.0);
    owning.Push(std::make_unique<int>(2), 1.0);
    auto first = owning.Pop(33.0);
    assert(first && *first == 1);
    owning.Clear();
    assert(!owning.Pop(34.0));

    // Replay the 4/0/0/0 burst hypothesis: a 3-slot queue can show
    // at most 45 of 60 real pictures per second on this input.
    for (const int burst : {4, 6})
    {
        FramePresentationQueue<int> queue(true);
        int input = 0, presented = 0;
        for (int tick = 0; tick < 600; ++tick)
        {
            const double now = 16.6666667 * (tick + 1);
            if (tick % burst == 0)
                for (int j = 0; j < burst; ++j)
                {
                    ++input;
                    queue.Push(input, now - (burst - j) * 0.3, input / 60.0);
                }
            const int frame = queue.Pop(now);
            if (frame) assert(frame == ++presented);
            assert(queue.Stats().depth <= 8);
            assert(queue.Stats().last_wait_ms <= 100.0);
        }
        assert(presented == input && presented == 600);
        assert(queue.Stats().replaced == 0);
        assert(queue.Stats().peak_burst == static_cast<std::size_t>(burst));
        std::cout << "Bursts of " << burst << ": " << presented
                  << " pictures, no replacements\n";
    }

    // Steady producer: bounded startup delay, then a real picture on every tick.
    FramePresentationQueue<int> steady(true);
    int presented = 0;
    for (int tick = 0; tick < 600; ++tick)
    {
        const double now = 16.6666667 * (tick + 1);
        steady.Push(tick + 1, now - 1.0, tick / 60.0);
        if (const int frame = steady.Pop(now)) assert(frame == ++presented);
    }
    assert(presented == 599);
    assert(steady.Stats().replaced == 0 && steady.Stats().depth == 1);
    assert(steady.Stats().last_wait_ms < 20.0);

    // Display clock: one frame per tick, never show future PTS too early.
    FramePresentationQueue<int> clocked(true);
    clocked.Push(1, 0, 0.0);
    clocked.Push(2, 1, 1.0 / 60);
    assert(clocked.Pop(2, 16) == 1);
    assert(clocked.Pop(3, 17) == 0);
    assert(clocked.Stats().clock_waits == 1);
    assert(clocked.Pop(18, 32.67) == 2);
    // A long late burst catches up rather than adding persistent latency.
    clocked.Push(3, 64, 2.0 / 60);
    clocked.Push(4, 65, 3.0 / 60);
    clocked.Push(5, 66, 4.0 / 60);
    assert(clocked.Pop(84, 100) == 5);
    assert(clocked.Stats().clock_drops == 2);

    // Sustained 30 FPS (negotiated source despite 60 FPS request): do not
    // re-prime on alternate empty ticks after draining the startup queue.
    FramePresentationQueue<int> half_rate(true);
    int received = 0;
    presented = 0;
    for (int tick = 0; tick < 600; ++tick)
    {
        const double now = 16.6666667 * (tick + 1);
        if (tick % 2 == 0)
        {
            ++received;
            half_rate.Push(received, now - 1.0, received / 30.0);
        }
        if (const int frame = half_rate.Pop(now)) assert(frame == ++presented);
        assert(half_rate.Stats().target == 2);
    }
    assert(presented >= 297 && presented <= 300);
    assert(half_rate.Stats().replaced == 0);
}
