// SPDX-License-Identifier: GPL-3.0-only
#pragma once

#include <VideoToolbox/VideoToolbox.h>
#include "stream/frame_presentation_queue.hpp"

#include <atomic>
#include <cstdint>
#include <functional>
#include <mutex>
#include <memory>
#include <type_traits>
#include <span>
#include <vector>

namespace lunaone::apple
{

class VideoDecoder
{
  public:
    enum class Mode { Asynchronous, Synchronous };
    // Automatic and Hardware prefer the media engine; Hardware falls back to
    // Automatic when no hardware decoder accepts the stream. Software uses
    // Apple's CPU decoder.
    enum class Acceleration { Automatic, Hardware, Software };
    enum class HardwareStatus { Unknown, Hardware, Software };
    enum class Presentation { Latest, Buffered };
    struct Counters
    {
        std::uint64_t awaiting_keyframe;
        std::uint64_t failures;
        std::uint64_t dropped;
        std::uint64_t restarts;
        OSStatus last_error;
        double reset_peak_ms;
        unsigned peak_pending;
    };

    explicit VideoDecoder(std::function<void()> frame_ready = {}, Mode mode = Mode::Asynchronous,
                          Acceleration acceleration = Acceleration::Automatic,
                          Presentation presentation = Presentation::Latest);
    ~VideoDecoder();
    bool Submit(std::span<const std::uint8_t> annex_b, std::uint32_t timestamp);
    void RequireKeyframe() { needs_idr_.store(true); }
    unsigned PendingFrames() const { return pending_.load(); }
    CVImageBufferRef TakeFrame(double display_lead_ms = std::numeric_limits<double>::quiet_NaN()); // Transfers the retained reference to the caller.
    std::uint64_t DecodedFrames() const { return decoded_.load(); }
    bool HardwareActive() const { return HardwareState() == HardwareStatus::Hardware; }
    HardwareStatus HardwareState() const { return hardware_.load(); }
    using PresentationMetrics = lunaone::stream::FramePresentationMetrics;
    PresentationMetrics PresentationStats() const;
    std::uint64_t ReplacedFrames() const { return PresentationStats().replaced; }
    Counters Stats() const;

  private:
    static void Decoded(void* context, void*, OSStatus status, VTDecodeInfoFlags,
                        CVImageBufferRef image, CMTime, CMTime);
    bool CreateSession();
    bool CreateSession(bool allow_software, bool require_hardware);
    void Reset();
    void RefreshHardwareStatus();
    void LogStream() const;
    static void LogPicture(CVImageBufferRef image);

    VTDecompressionSessionRef session_ = nullptr;
    CMVideoFormatDescriptionRef format_ = nullptr;
    std::vector<std::uint8_t> sps_;
    std::vector<std::uint8_t> pps_;
    struct ReleaseFrame
    {
        void operator()(CVImageBufferRef frame) const { if (frame) CFRelease(frame); }
    };
    using RetainedFrame = std::unique_ptr<std::remove_pointer_t<CVImageBufferRef>, ReleaseFrame>;
    mutable std::mutex mutex_;
    lunaone::stream::FramePresentationQueue<RetainedFrame> frames_;
    const std::function<void()> frame_ready_;
    const VTDecodeFrameFlags flags_;
    const Acceleration acceleration_;
    std::atomic<bool> picture_logged_ {false};
    std::atomic<unsigned> pending_ {0};
    std::atomic<unsigned> peak_pending_ {0};
    std::atomic<double> reset_peak_ms_ {0.0};
    std::atomic<std::uint64_t> decoded_ {0};
    std::atomic<std::uint64_t> awaiting_keyframe_ {0};
    std::atomic<std::uint64_t> failures_ {0};
    std::atomic<std::uint64_t> dropped_ {0};
    std::atomic<std::uint64_t> restarts_ {0};
    std::atomic<OSStatus> last_error_ {noErr};
    std::atomic<HardwareStatus> hardware_ {HardwareStatus::Unknown};
    std::atomic<bool> needs_idr_ {true};
    bool hardware_rechecked_ = false; // Accessed only by the submit thread.
    std::uint32_t first_timestamp_ = 0;
};

} // namespace lunaone::apple
