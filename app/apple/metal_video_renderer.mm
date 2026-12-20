// SPDX-License-Identifier: GPL-3.0-only

#include "metal_video_renderer.hpp"
#include "core/runtime_journal.hpp"

#import <Metal/Metal.h>
#include <CoreVideo/CVMetalTextureCache.h>
#include <TargetConditionals.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstring>
#include <string>

namespace lunaone::apple
{
namespace
{
// Same shader as LunaNX and NxNow (texture_fsh.glsl), in Metal.
constexpr char kShader[] = R"(
#include <metal_stdlib>
using namespace metal;

struct Uniforms
{
    float4 column0;
    float4 column1;
    float4 column2;
    float4 offset;
    float4 quality; // xy: luma texel size, z: denoise, w: sharpen
};

struct Varyings
{
    float4 position [[position]];
    float2 uv;
};

vertex Varyings video_vertex(uint corner [[vertex_id]])
{
    const float2 positions[4] = {float2(-1.0, -1.0), float2(1.0, -1.0), float2(-1.0, 1.0), float2(1.0, 1.0)};
    const float2 coordinates[4] = {float2(0.0, 1.0), float2(1.0, 1.0), float2(0.0, 0.0), float2(1.0, 0.0)};
    Varyings out;
    out.position = float4(positions[corner], 0.0, 1.0);
    out.uv = coordinates[corner];
    return out;
}

fragment float4 video_fragment(Varyings in [[stage_in]],
                               texture2d<float> luma [[texture(0)]],
                               texture2d<float> chroma [[texture(1)]],
                               constant Uniforms& u [[buffer(0)]])
{
    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
    const float2 uv = in.uv;
    const float center = luma.sample(s, uv).r;
    float y = center;
    if (u.quality.z + u.quality.w > 0.0)
    {
        const float2 texel = u.quality.xy;
        const float north = luma.sample(s, uv - float2(0.0, texel.y)).r;
        const float south = luma.sample(s, uv + float2(0.0, texel.y)).r;
        const float west = luma.sample(s, uv - float2(texel.x, 0.0)).r;
        const float east = luma.sample(s, uv + float2(texel.x, 0.0)).r;
        const float average = (north + south + west + east) * 0.25;
        const float local_min = min(center, min(min(north, south), min(west, east)));
        const float local_max = max(center, max(max(north, south), max(west, east)));
        const float local_range = local_max - local_min;

        // Smooth low-contrast quantization blocks, then restore only bounded
        // high-contrast detail. This is spatial and adds no buffered frame.
        const float flat_weight = 1.0 - smoothstep(0.025, 0.10, local_range);
        const float cleaned = mix(center, average, u.quality.z * flat_weight);
        const float edge_weight = smoothstep(0.045, 0.20, local_range);
        y = cleaned + (cleaned - average) * u.quality.w * edge_weight;
        y = clamp(y, local_min - 0.008, local_max + 0.008);
    }
    const float3 yuv = float3(y, chroma.sample(s, uv).rg) - u.offset.xyz;
    const float3x3 yuv_to_rgb = float3x3(u.column0.xyz, u.column1.xyz, u.column2.xyz);
    return float4(clamp(yuv_to_rgb * yuv, 0.0, 1.0), 1.0);
}

// A deliberately cheap, optional intermediate frame: blend the two actual
// decoded pictures on the GPU. This is not optical-flow or motion-vector
// reconstruction. Strong changes favor the newer frame to reduce ghosting.
fragment float4 video_interpolated_fragment(Varyings in [[stage_in]],
                               texture2d<float> luma [[texture(0)]],
                               texture2d<float> chroma [[texture(1)]],
                               texture2d<float> previous_luma [[texture(2)]],
                               texture2d<float> previous_chroma [[texture(3)]],
                               constant Uniforms& u [[buffer(0)]])
{
    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
    const float3 a = float3(previous_luma.sample(s, in.uv).r, previous_chroma.sample(s, in.uv).rg);
    const float3 b = float3(luma.sample(s, in.uv).r, chroma.sample(s, in.uv).rg);
    const float change = max(abs(a.x - b.x), max(abs(a.y - b.y), abs(a.z - b.z)));
    const float weight = 0.5 + 0.5 * smoothstep(0.10, 0.35, change);
    const float3 yuv = mix(a, b, weight) - u.offset.xyz;
    const float3x3 yuv_to_rgb = float3x3(u.column0.xyz, u.column1.xyz, u.column2.xyz);
    return float4(clamp(yuv_to_rgb * yuv, 0.0, 1.0), 1.0);
}

// The deblocking filter: a pass over the luma plane, at its own size, before
// the picture above. Across each edge of the 8 x 8 grid of the H.264
// transform, a small step between two flat sides is a compression block, not
// a detail of the picture: it becomes a ramp over the two pixels on each
// side. Textured sides and large steps (real edges) are left alone.
float deblock_offset(texture2d<float> luma, int2 p, int2 axis, int position, int2 size)
{
    const int phase = position & 7;
    // The edge lies between the pixel at `edge - 1` and the one at `edge`.
    int edge;
    if (phase >= 6)
        edge = position - phase + 8;
    else if (phase <= 1)
        edge = position - phase;
    else
        return 0.0;
    const int limit = axis.x != 0 ? size.x : size.y;
    if (edge <= 1 || edge >= limit - 1)
        return 0.0;
    const int2 start = p - axis * (position - edge);
    const float p1 = luma.read(uint2(clamp(start - axis * 2, int2(0), size - 1))).r;
    const float p0 = luma.read(uint2(clamp(start - axis, int2(0), size - 1))).r;
    const float q0 = luma.read(uint2(clamp(start, int2(0), size - 1))).r;
    const float q1 = luma.read(uint2(clamp(start + axis, int2(0), size - 1))).r;
    const float step = q0 - p0;
    const float flat = max(abs(p1 - p0), abs(q1 - q0));
    const float weight = (1.0 - smoothstep(0.035, 0.07, abs(step))) * (1.0 - smoothstep(0.008, 0.02, flat));
    if (weight <= 0.0)
        return 0.0;
    // p1, p0 | q0, q1 become a ramp: +1/8, +3/8 | -3/8, -1/8 of the step.
    const int index = position - edge;
    const float share = index == -2 ? 0.125 : index == -1 ? 0.375 : index == 0 ? -0.375 : -0.125;
    return step * share * weight;
}

fragment float4 deblock_fragment(Varyings in [[stage_in]], texture2d<float> luma [[texture(0)]])
{
    const int2 size = int2(luma.get_width(), luma.get_height());
    const int2 p = clamp(int2(in.position.xy), int2(0), size - 1);
    const float value = luma.read(uint2(p)).r;
    const float result = value + deblock_offset(luma, p, int2(1, 0), p.x, size) +
                         deblock_offset(luma, p, int2(0, 1), p.y, size);
    return float4(clamp(result, 0.0, 1.0), 0.0, 0.0, 1.0);
}
)";

struct Uniforms
{
    float column0[4];
    float column1[4];
    float column2[4];
    float offset[4];
    float quality[4];
};
static_assert(sizeof(Uniforms) == 80, "Must match the Metal Uniforms layout.");

// Limited-range matrices of LunaNX, by column.
constexpr float kBt601[9] = {1.1644f, 1.1644f, 1.1644f, 0.0f, -0.3917f, 2.0172f, 1.5960f, -0.8129f, 0.0f};
constexpr float kBt709[9] = {1.1644f, 1.1644f, 1.1644f, 0.0f, -0.2132f, 2.1124f, 1.7927f, -0.5329f, 0.0f};
constexpr float kBt2020[9] = {1.1644f, 1.1644f, 1.1644f, 0.0f, -0.1874f, 2.1418f, 1.6781f, -0.6505f, 0.0f};

const float* MatrixFor(CVPixelBufferRef image)
{
    // Like LunaNX, BT.601 unless the stream names another matrix.
    const float* matrix = kBt601;
    if (const auto value = CVBufferCopyAttachment(image, kCVImageBufferYCbCrMatrixKey, nullptr))
    {
        if (CFEqual(value, kCVImageBufferYCbCrMatrix_ITU_R_709_2))
            matrix = kBt709;
        else if (CFEqual(value, kCVImageBufferYCbCrMatrix_ITU_R_2020))
            matrix = kBt2020;
        CFRelease(value);
    }
    return matrix;
}
} // namespace

struct MetalVideoRenderer::State
{
    id<MTLDevice> device;
    id<MTLCommandQueue> queue;
    id<MTLRenderPipelineState> pipeline;
    id<MTLRenderPipelineState> interpolator;
    // The deblocking pass and the luma plane it writes, kept between pictures.
    id<MTLRenderPipelineState> deblock;
    id<MTLTexture> deblocked;
    CAMetalLayer* layer;
    CVMetalTextureCacheRef cache = nullptr;
    Filter filter {};
    CGSize maximum_drawable = CGSizeZero;
    // Shared independently of the renderer so pending callbacks can finish safely.
    std::shared_ptr<std::atomic<std::uint64_t>> presented =
        std::make_shared<std::atomic<std::uint64_t>>(0);
    std::shared_ptr<std::atomic<std::uint64_t>> interpolated_presented =
        std::make_shared<std::atomic<std::uint64_t>>(0);
    std::shared_ptr<std::atomic<std::uint64_t>> last_presentation_us =
        std::make_shared<std::atomic<std::uint64_t>>(0);
    std::shared_ptr<std::atomic<std::uint64_t>> long_gaps =
        std::make_shared<std::atomic<std::uint64_t>>(0);
    std::shared_ptr<std::atomic<unsigned>> in_flight =
        std::make_shared<std::atomic<unsigned>>(0);

    ~State()
    {
        if (cache)
            CFRelease(cache);
    }
};

MetalVideoRenderer::MetalVideoRenderer(std::unique_ptr<State> state) : state_(std::move(state)) {}

MetalVideoRenderer::~MetalVideoRenderer() = default;

std::unique_ptr<MetalVideoRenderer> MetalVideoRenderer::Create(Filter filter)
{
    @autoreleasepool
    {
        auto state = std::make_unique<State>();
        state->filter = filter;
        state->device = MTLCreateSystemDefaultDevice();
        if (!state->device)
            return nullptr;
        state->queue = [state->device newCommandQueue];
        NSError* error = nil;
        id<MTLLibrary> library = [state->device newLibraryWithSource:[NSString stringWithUTF8String:kShader]
                                                             options:nil
                                                               error:&error];
        if (!library)
        {
            lunanx::LogRuntimeEvent("apple", "metal_unavailable",
                std::string("shader=") + (error.localizedDescription.UTF8String ?: "?"));
            return nullptr;
        }
        auto descriptor = [[MTLRenderPipelineDescriptor alloc] init];
        descriptor.vertexFunction = [library newFunctionWithName:@"video_vertex"];
        descriptor.fragmentFunction = [library newFunctionWithName:@"video_fragment"];
        descriptor.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        state->pipeline = [state->device newRenderPipelineStateWithDescriptor:descriptor error:&error];
#if TARGET_OS_TV
        // An optional second shader. A failure does not disable normal video.
        auto interpolation = [[MTLRenderPipelineDescriptor alloc] init];
        interpolation.vertexFunction = descriptor.vertexFunction;
        interpolation.fragmentFunction = [library newFunctionWithName:@"video_interpolated_fragment"];
        interpolation.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        if (interpolation.fragmentFunction)
            state->interpolator = [state->device newRenderPipelineStateWithDescriptor:interpolation error:&error];
#endif
        if (filter.deblock)
        {
            auto pass = [[MTLRenderPipelineDescriptor alloc] init];
            pass.vertexFunction = descriptor.vertexFunction;
            pass.fragmentFunction = [library newFunctionWithName:@"deblock_fragment"];
            pass.colorAttachments[0].pixelFormat = MTLPixelFormatR8Unorm;
            state->deblock = [state->device newRenderPipelineStateWithDescriptor:pass error:&error];
            // Without it, the picture is shown as the decoder made it.
            if (!state->deblock)
                lunanx::LogRuntimeEvent("apple", "deblock_unavailable",
                    std::string(error.localizedDescription.UTF8String ?: "?"));
        }
        if (!state->queue || !state->pipeline ||
            CVMetalTextureCacheCreate(kCFAllocatorDefault, nullptr, state->device, nullptr, &state->cache) !=
                kCVReturnSuccess)
        {
            lunanx::LogRuntimeEvent("apple", "metal_unavailable", "pipeline");
            return nullptr;
        }

        auto layer = [CAMetalLayer layer];
        layer.device = state->device;
        layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
        layer.framebufferOnly = YES;
        layer.opaque = YES;
        layer.backgroundColor = CGColorGetConstantColor(kCGColorBlack);
#if TARGET_OS_TV
        // One active GPU job below, but a spare drawable avoids blocking the
        // UI/gamepad thread while Core Animation is holding the front buffer.
        layer.maximumDrawableCount = 3;
#else
        layer.maximumDrawableCount = 2;
#endif
        // The shader writes BT.709-encoded values; let the system match them
        // to the display as AVFoundation does for video.
        if (const auto space = CGColorSpaceCreateWithName(kCGColorSpaceITUR_709))
        {
            layer.colorspace = space;
            CGColorSpaceRelease(space);
        }
#if TARGET_OS_OSX
        layer.displaySyncEnabled = YES;
#endif
        state->layer = layer;
        lunanx::LogRuntimeEvent("apple", "picture_renderer",
            "metal device=" + std::string(state->device.name.UTF8String ?: "?") +
            " denoise=" + std::to_string(filter.denoise) + " sharpen=" + std::to_string(filter.sharpen) +
            " deblock=" + (state->deblock ? "1" : "0"));
        return std::unique_ptr<MetalVideoRenderer>(new MetalVideoRenderer(std::move(state)));
    }
}

CALayer* MetalVideoRenderer::Layer() const
{
    return state_->layer;
}

void MetalVideoRenderer::SetSharpen(float amount)
{
    state_->filter.sharpen = std::clamp(amount, 0.0f, 1.0f);
}

void MetalVideoRenderer::SetMaximumDrawableSize(CGSize maximum)
{
    state_->maximum_drawable = maximum;
}

std::uint64_t MetalVideoRenderer::PresentedFrames() const
{
    return state_->presented->load(std::memory_order_relaxed);
}

std::uint64_t MetalVideoRenderer::InterpolatedPresentedFrames() const
{
    return state_->interpolated_presented->load(std::memory_order_relaxed);
}

std::uint64_t MetalVideoRenderer::LongPresentationGaps() const
{
    return state_->long_gaps->load(std::memory_order_relaxed);
}

bool MetalVideoRenderer::SupportsInterpolation() const
{
    return state_->interpolator != nil;
}

bool MetalVideoRenderer::CanRenderNow() const
{
#if TARGET_OS_TV
    return state_->in_flight->load(std::memory_order_acquire) == 0;
#else
    return true;
#endif
}

bool MetalVideoRenderer::Render(CVPixelBufferRef image, CVPixelBufferRef previous, bool* interpolated)
{
    if (interpolated)
        *interpolated = false;
    if (!CanRenderNow())
        return false;
    @autoreleasepool
    {
        auto& state = *state_;
        const OSType format = CVPixelBufferGetPixelFormatType(image);
        if (format != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange &&
            format != kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
            return false;
        const auto width = CVPixelBufferGetWidthOfPlane(image, 0);
        const auto height = CVPixelBufferGetHeightOfPlane(image, 0);
        const auto chroma_width = CVPixelBufferGetWidthOfPlane(image, 1);
        const auto chroma_height = CVPixelBufferGetHeightOfPlane(image, 1);
        if (!width || !height || !chroma_width || !chroma_height)
            return false;

        const CGSize bounds = state.layer.bounds.size;
        const CGFloat scale = state.layer.contentsScale;
        if (bounds.width <= 0 || bounds.height <= 0 || scale <= 0)
            return false;
        const double native_width = bounds.width * scale;
        const double native_height = bounds.height * scale;
        double cap = 1.0;
        if (state.maximum_drawable.width > 0 && state.maximum_drawable.height > 0)
            cap = std::min({1.0, state.maximum_drawable.width / native_width,
                                 state.maximum_drawable.height / native_height});
        const CGSize size = CGSizeMake(std::round(native_width * cap), std::round(native_height * cap));
        if (size.width < 1 || size.height < 1)
            return false;
        if (!CGSizeEqualToSize(state.layer.drawableSize, size))
            state.layer.drawableSize = size;

        CVMetalTextureRef luma = nullptr;
        CVMetalTextureRef chroma = nullptr;
        if (CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, state.cache, image, nullptr,
                MTLPixelFormatR8Unorm, width, height, 0, &luma) != kCVReturnSuccess)
            return false;
        if (CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, state.cache, image, nullptr,
                MTLPixelFormatRG8Unorm, chroma_width, chroma_height, 1, &chroma) != kCVReturnSuccess)
        {
            CFRelease(luma);
            return false;
        }
        CVMetalTextureRef prior_luma = nullptr, prior_chroma = nullptr;
        if (previous && state.interpolator && !state.deblock &&
            CVPixelBufferGetPixelFormatType(previous) == format &&
            CVPixelBufferGetWidthOfPlane(previous, 0) == width &&
            CVPixelBufferGetHeightOfPlane(previous, 0) == height &&
            CVPixelBufferGetWidthOfPlane(previous, 1) == chroma_width &&
            CVPixelBufferGetHeightOfPlane(previous, 1) == chroma_height &&
            MatrixFor(previous) == MatrixFor(image))
        {
            const auto prior_y = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault,
                state.cache, previous, nullptr, MTLPixelFormatR8Unorm, width, height, 0, &prior_luma);
            const auto prior_uv = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault,
                state.cache, previous, nullptr, MTLPixelFormatRG8Unorm, chroma_width, chroma_height, 1, &prior_chroma);
            if (prior_y != kCVReturnSuccess || prior_uv != kCVReturnSuccess)
            {
                if (prior_luma) CFRelease(prior_luma);
                if (prior_chroma) CFRelease(prior_chroma);
                prior_luma = prior_chroma = nullptr;
            }
        }
        const bool blended = prior_luma && prior_chroma;
        id<CAMetalDrawable> drawable = [state.layer nextDrawable];
        id<MTLCommandBuffer> commands = drawable ? [state.queue commandBuffer] : nil;
        if (!drawable || !commands)
        {
            CFRelease(luma);
            CFRelease(chroma);
            if (prior_luma) CFRelease(prior_luma);
            if (prior_chroma) CFRelease(prior_chroma);
            return false;
        }

        Uniforms uniforms {};
        const float* matrix = MatrixFor(image);
        std::memcpy(uniforms.column0, matrix, 3 * sizeof(float));
        std::memcpy(uniforms.column1, matrix + 3, 3 * sizeof(float));
        std::memcpy(uniforms.column2, matrix + 6, 3 * sizeof(float));
        // Limited range even when full range is flagged, as LunaNX does.
        uniforms.offset[0] = 16.0f / 255.0f;
        uniforms.offset[1] = 128.0f / 255.0f;
        uniforms.offset[2] = 128.0f / 255.0f;
        uniforms.quality[0] = 1.0f / static_cast<float>(width);
        uniforms.quality[1] = 1.0f / static_cast<float>(height);
        uniforms.quality[2] = state.filter.denoise;
        uniforms.quality[3] = state.filter.sharpen;

        auto pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = drawable.texture;
        pass.colorAttachments[0].loadAction = MTLLoadActionClear;
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1.0);

        id<MTLTexture> luma_texture = CVMetalTextureGetTexture(luma);
        if (state.deblock)
        {
            if (!state.deblocked || state.deblocked.width != width || state.deblocked.height != height)
            {
                auto description = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm
                                                                                      width:width
                                                                                     height:height
                                                                                  mipmapped:NO];
                description.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
                description.storageMode = MTLStorageModePrivate;
                state.deblocked = [state.device newTextureWithDescriptor:description];
            }
            if (state.deblocked)
            {
                auto target = [MTLRenderPassDescriptor renderPassDescriptor];
                target.colorAttachments[0].texture = state.deblocked;
                target.colorAttachments[0].loadAction = MTLLoadActionDontCare;
                target.colorAttachments[0].storeAction = MTLStoreActionStore;
                id<MTLRenderCommandEncoder> deblock = [commands renderCommandEncoderWithDescriptor:target];
                [deblock setViewport:(MTLViewport){0, 0, static_cast<double>(width), static_cast<double>(height), 0, 1}];
                [deblock setRenderPipelineState:state.deblock];
                [deblock setFragmentTexture:luma_texture atIndex:0];
                [deblock drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
                [deblock endEncoding];
                luma_texture = state.deblocked;
            }
        }
        id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
        const double fit = std::min(size.width / static_cast<double>(width), size.height / static_cast<double>(height));
        const double shown_width = std::round(width * fit);
        const double shown_height = std::round(height * fit);
        [encoder setViewport:(MTLViewport){std::floor((size.width - shown_width) / 2),
                                           std::floor((size.height - shown_height) / 2),
                                           shown_width, shown_height, 0.0, 1.0}];
        [encoder setRenderPipelineState:blended ? state.interpolator : state.pipeline];
        [encoder setFragmentTexture:luma_texture atIndex:0];
        [encoder setFragmentTexture:CVMetalTextureGetTexture(chroma) atIndex:1];
        if (blended)
        {
            [encoder setFragmentTexture:CVMetalTextureGetTexture(prior_luma) atIndex:2];
            [encoder setFragmentTexture:CVMetalTextureGetTexture(prior_chroma) atIndex:3];
        }
        [encoder setFragmentBytes:&uniforms length:sizeof(uniforms) atIndex:0];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        [encoder endEncoding];
#if TARGET_OS_TV
        const auto presented = state.presented;
        const auto generated = state.interpolated_presented;
        const auto last_us = state.last_presentation_us;
        const auto long_gaps = state.long_gaps;
        [drawable addPresentedHandler:^(id<MTLDrawable> shown) {
            const double time = shown.presentedTime;
            if (time > 0.0 && std::isfinite(time))
            {
                const auto us = static_cast<std::uint64_t>(time * 1'000'000.0);
                // Don't move the clock backwards if handlers arrive out of order.
                auto previous = last_us->load(std::memory_order_relaxed);
                while (us > previous)
                {
                    if (last_us->compare_exchange_weak(previous, us, std::memory_order_relaxed))
                    {
                        if (previous != 0 && us - previous > 25'000)
                            long_gaps->fetch_add(1, std::memory_order_relaxed);
                        break;
                    }
                }
                presented->fetch_add(1, std::memory_order_relaxed);
                if (blended)
                    generated->fetch_add(1, std::memory_order_relaxed);
            }
        }];
#endif
        [commands presentDrawable:drawable];

        // The decoded surface must outlive the GPU work that samples it.
        CVPixelBufferRetain(image);
        CVPixelBufferRef retained_previous = blended ? CVPixelBufferRetain(previous) : nullptr;
#if TARGET_OS_TV
        const auto in_flight = state.in_flight;
        in_flight->fetch_add(1, std::memory_order_acq_rel);
#endif
        [commands addCompletedHandler:^(id<MTLCommandBuffer>) {
            CFRelease(luma);
            CFRelease(chroma);
            if (prior_luma) CFRelease(prior_luma);
            if (prior_chroma) CFRelease(prior_chroma);
            if (retained_previous) CVPixelBufferRelease(retained_previous);
            CVPixelBufferRelease(image);
#if TARGET_OS_TV
            in_flight->fetch_sub(1, std::memory_order_release);
#endif
        }];
        [commands commit];
        if (interpolated)
            *interpolated = blended;
        return true;
    }
}

} // namespace lunaone::apple
