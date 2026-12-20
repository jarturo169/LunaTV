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

    // Low-delay startup: wait for a second picture or the short timeout.
    FramePresentationQueue<int> priming(true);
    assert(priming.Push(1, 0.0, 0.0));
    assert(priming.Pop(10.0) == 0);
    assert(priming.Stats().prime_waits == 1);
    assert(priming.Pop(20.0) == 1);
    assert(priming.Stats().last_wait_ms == 20.0);
    assert(priming.Pop(35.0) == 0);
    assert(priming.Pop(50.0) == 0);
    priming.Push(2, 60.0, 0.016);
    assert(priming.Pop(65.0) == 0);
    priming.Push(3, 70.0, 0.032);
    assert(priming.Pop(71.0) == 2);
    assert(priming.Pop(87.0) == 3);

    // Out-of-order callbacks and duplicate/late PTS.
    FramePresentationQueue<int> ordered(true);
    ordered.Push(2, 0.0, 2.0);
    ordered.Push(1, 1.0, 1.0);
    assert(ordered.Pop(2.0) == 1);
    assert(!ordered.Push(9, 3.0, 1.0));
    assert(!ordered.Push(9, 4.0, 2.0));
    assert(ordered.Pop(5.0) == 2);
    assert(ordered.Stats().replaced == 2);
    ordered.Clear();
    ordered.Push(3, 6.0, 0.0); // new decoder PTS epoch
    ordered.Push(4, 7.0, 1.0);
    assert(ordered.Pop(8.0) == 3);

    // Bound latency: overflow and stale frames are dropped; capacity never grows.
    FramePresentationQueue<int> bounded(true);
    for (int i = 1; i <= 5; ++i)
        bounded.Push(i, static_cast<double>(i), i);
    assert(bounded.Stats().depth == 3);
    assert(bounded.Stats().replaced == 2);
    assert(bounded.Pop(6.0) == 3);
    assert(bounded.Pop(80.0) == 0);
    assert(bounded.Stats().depth == 0);
    assert(bounded.Stats().replaced == 4);

    // Move-only ownership (as used by retained CVPixelBuffers).
    FramePresentationQueue<std::unique_ptr<int>> owning(true);
    owning.Push(std::make_unique<int>(1), 0.0);
    owning.Push(std::make_unique<int>(2), 1.0);
    auto first = owning.Pop(2.0);
    assert(first && *first == 1);
    owning.Clear();
    assert(!owning.Pop(3.0));

    // Synthetic 60 Hz producer with bursty completion: 2, 0, 1 decoded
    // images between successive display ticks. Both get the same inputs.
    FramePresentationQueue<int> old_queue, new_queue(true);
    int input = 0, old_presented = 0, new_presented = 0;
    for (int tick = 0; tick < 600; ++tick)
    {
        const double now = 16.6666667 * (tick + 1);
        const int count = tick % 3 == 0 ? 2 : tick % 3 == 1 ? 0 : 1;
        for (int j = 0; j < count; ++j)
        {
            ++input;
            const double arrival = now - (count - j);
            old_queue.Push(input, arrival, input / 60.0);
            new_queue.Push(input, arrival, input / 60.0);
        }
        if (old_queue.Pop(now)) ++old_presented;
        if (new_queue.Pop(now)) ++new_presented;
        assert(new_queue.Stats().depth <= 3);
        assert(new_queue.Stats().last_wait_ms <= 65.0);
    }
    assert(input == 600);
    assert(old_presented == 400 && old_queue.Stats().replaced == 200);
    assert(new_presented == 600 && new_queue.Stats().replaced == 0);
    std::cout << "Bursty 60 Hz simulation: " << old_presented << " -> " << new_presented
              << " frames of " << input << "; replacements "
              << old_queue.Stats().replaced << " -> " << new_queue.Stats().replaced << '\n';
}
