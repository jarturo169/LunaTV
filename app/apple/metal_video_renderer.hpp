// SPDX-License-Identifier: GPL-3.0-only
#pragma once

#import <QuartzCore/QuartzCore.h>
#include <CoreVideo/CoreVideo.h>

#include <memory>
#include <cstdint>

namespace lunaone::apple
{

// The picture path of LunaNX and NxNow on Metal. The decoder's 4:2:0 planes
// reach the GPU without a copy and are converted with the BT.601, BT.709 or
// BT.2020 matrix read as limited range (Luna can flag full range for limited
// samples). A spatial pass then smooths low-contrast compression blocks and
// restores bounded edge detail, after the deblocking pass when it is on.
// Neither adds a buffered frame.
class MetalVideoRenderer
{
  public:
    struct Filter
    {
        float denoise;
        float sharpen;
        // Settings › Advanced settings › Deblocking filter: a pass that smooths
        // the blocks compression leaves on the luma plane, on the GPU.
        bool deblock = false;
    };

    // Returns null when Metal or the shader is unavailable.
    static std::unique_ptr<MetalVideoRenderer> Create(Filter filter);
    ~MetalVideoRenderer();
    MetalVideoRenderer(const MetalVideoRenderer&) = delete;
    MetalVideoRenderer& operator=(const MetalVideoRenderer&) = delete;

    CALayer* Layer() const;
    // Main-thread adjustment; no pipeline recreation or frame buffering.
    void SetSharpen(float amount);
    // Zero disables the local cap; independent of the remote stream resolution.
    void SetMaximumDrawableSize(CGSize maximum);
    // Actual drawable presentations reported by Metal on tvOS.
    std::uint64_t PresentedFrames() const;
    std::uint64_t InterpolatedPresentedFrames() const;
    // Number of consecutive confirmed presentations separated by >25 ms.
    std::uint64_t LongPresentationGaps() const;
    bool SupportsInterpolation() const;
    // tvOS keeps at most one GPU job in flight; never wait to submit another.
    bool CanRenderNow() const;

    // Main thread. Draws the picture aspect-fit at the layer's pixel size and
    // presents it at the next display refresh. False when nothing was shown.
    // When previous is supplied, use an optional low-cost temporal blend.
    // If unavailable or incompatible, draws the original and reports false in interpolated.
    bool Render(CVPixelBufferRef image, CVPixelBufferRef previous = nullptr, bool* interpolated = nullptr);

  private:
    struct State;
    explicit MetalVideoRenderer(std::unique_ptr<State> state);
    std::unique_ptr<State> state_;
};

} // namespace lunaone::apple
