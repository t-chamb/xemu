/*
 * Frame interpolation for macOS and iOS via VideoToolbox or MetalFX.
 *
 * A serial worker generates midpoints from a ring of captured real frames.
 * Double-buffered output ensures tear-free reads.
 *
 * Copyright (c) 2025 xemu contributors
 *
 * This library is free software; you can redistribute it and/or
 * modify it under the terms of the GNU Lesser General Public
 * License as published by the Free Software Foundation; either
 * version 2 of the License, or (at your option) any later version.
 *
 * This library is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
 * Lesser General Public License for more details.
 *
 * You should have received a copy of the GNU Lesser General Public
 * License along with this library; if not, see <http://www.gnu.org/licenses/>.
 */

#import <Foundation/Foundation.h>
#import <VideoToolbox/VTFrameProcessor.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <IOSurface/IOSurfaceRef.h>
#import <Accelerate/Accelerate.h>
#if __has_include(<MetalFX/MTLFXFrameInterpolator.h>)
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#endif
#include <stdatomic.h>

#include "frame-interp-macos.h"

// The serial worker may hold two frames for several input periods.
// Keep two more slots for the latest real frame and the next upload.
#define RING_SIZE 4

/* Interpolation resolution adapts at runtime. Two caps apply on top of the
 * source dimensions:
 *
 *  - The display drawable size: midpoints are only ever presented at window
 *    resolution, so interpolating above it is wasted inference.
 *  - A performance rung, moved along the ladder below. The consumer
 *    queries results just before pushing the next real frame, so a
 *    midpoint has one full 30fps period (~33ms) from push to consumption;
 *    past that it goes stale and cadence degrades to 30fps. Inference has
 *    a large fixed ANE overhead, so cost is only weakly elastic in
 *    resolution — stepping down on inference time alone destroys quality
 *    without buying anything. The rung therefore steps down only when
 *    midpoints measurably go stale (miss-rate EMA), and steps up only
 *    when misses are absent and the inference-time EMA, scaled by the
 *    area ratio of the next rung (a conservative overestimate given the
 *    fixed overhead), still fits the budget.
 *
 * Adaptation state deliberately lives outside g_interp: session re-inits
 * memset g_interp, and the learned rung must survive them.
 */
static const int adapt_ladder[] = { 640, 960, 1280, 1600, 1920, 2560, 3200 };
#define ADAPT_LADDER_LEN ((int)(sizeof(adapt_ladder) / sizeof(adapt_ladder[0])))
#define ADAPT_START_IDX 2            /* 1280: known safe on every ANE */
#define ADAPT_MIN_SAMPLES 60         /* pairs (~2s) between rung decisions */
#define ADAPT_AUTO_FLOOR_IDX 1       /* auto never drops below 960 */
#define ADAPT_MISS_STEP_DOWN 0.30    /* miss-rate EMA to step down */
#define ADAPT_MISS_STEP_UP 0.02      /* miss-rate EMA to allow step up */
#define ADAPT_BUDGET_MS 30.0         /* usable slice of the ~33ms period */

static struct {
    _Atomic int perf_idx;            /* ladder index; render thread writes */
    _Atomic int display_w;           /* last known drawable size */
    _Atomic int display_h;
    _Atomic int ema_us;              /* inference EMA, written on worker queue */
    double miss_ema;                 /* render thread only */
    int samples;                     /* render thread only */
    _Atomic bool pinned;             /* UI pinned a rung; stop adapting */
} g_adapt = { .perf_idx = ADAPT_START_IDX };

/* Round a display dimension up to a ladder rung so live window resizing
 * only changes the target when it crosses a rung boundary. */
static int ladder_ceil(int dim)
{
    for (int i = 0; i < ADAPT_LADDER_LEN; i++) {
        if (adapt_ladder[i] >= dim) {
            return adapt_ladder[i];
        }
    }
    return adapt_ladder[ADAPT_LADDER_LEN - 1];
}

static void compute_interp_dims(int src_w, int src_h, int *out_w, int *out_h)
{
    int cap = adapt_ladder[atomic_load(&g_adapt.perf_idx)];
    int disp_w = atomic_load(&g_adapt.display_w);
    int disp_h = atomic_load(&g_adapt.display_h);
    if (disp_w > 0 && disp_h > 0) {
        cap = MIN(cap, ladder_ceil(MAX(disp_w, disp_h)));
    }

    int w = src_w, h = src_h;
    int max_dim = MAX(w, h);
    if (max_dim > cap) {
        float scale = (float)cap / max_dim;
        w = (int)(w * scale) & ~1; /* keep even */
        h = (int)(h * scale) & ~1;
    }
    *out_w = w;
    *out_h = h;
}

static struct {
    bool initialized;
    atomic_bool using_metal;
    int src_width;   // source IOSurface dimensions
    int src_height;
    int width;       // interpolation dimensions (may be smaller than source)
    int height;
    bool needs_scale;

    id processor; // VTFrameProcessor * (macOS 15.4+)
    id config;    // VTFrameRateConversionConfiguration * (macOS 15.4+)

    CVPixelBufferRef ring[RING_SIZE];
    uint64_t capture_ns[RING_SIZE];
    int ring_head; // render thread only
    atomic_uint reading; // bit mask of slots owned by the worker
    int last_processed; // worker only
    unsigned int consecutive_misses;
    atomic_int frame_count;

    // Double-buffered async output
    CVPixelBufferRef interp_output[2];
    IOSurfaceRef interp_iosurface[2];
    // Packed publication: (result_fc << 1) | buffer_idx, or -1 for none.
    // A single atomic so the consumer can never pair a new index with a
    // stale frame count (or vice versa).
    atomic_int ready_state;
    dispatch_queue_t queue;    // serial queue for async processing
} g_interp;

static bool g_prefer_metalfx;

/* Dimensions of the most recent init attempt, so a failed adaptive
 * re-init (which tears the session down) can be retried instead of
 * leaving interpolation silently dead with the hold latency applied. */
static int g_last_init_w, g_last_init_h;

#if !TARGET_OS_SIMULATOR
/* worker queue thread: record inference wall time. */
static void adapt_note_sample(double ms)
{
    int prev = atomic_load(&g_adapt.ema_us);
    int cur = (int)(ms * 1000.0);
    atomic_store(&g_adapt.ema_us,
                 prev == 0 ? cur : prev + (cur - prev) / 5);
}

#endif

/* Render thread: record whether the previous pair's midpoint was ready in
 * time to be consumed (miss = it went stale), and move the rung. */
static void adapt_note_consumption(bool miss)
{
    if (atomic_load(&g_adapt.pinned)) {
        /* Ultra is a ceiling. If an entire second at 30 Hz produces no
         * usable midpoints, retry at High until the user changes presets.
         * Do not change the guest resolution or the saved preference. */
        int idx = atomic_load(&g_adapt.perf_idx);
        if (adapt_ladder[idx] == 2560 &&
            MAX(g_interp.width, g_interp.height) > adapt_ladder[idx - 1]) {
            g_interp.consecutive_misses =
                miss ? g_interp.consecutive_misses + 1 : 0;
            if (g_interp.consecutive_misses == 30) {
                atomic_store(&g_adapt.perf_idx, idx - 1);
                fprintf(stderr, "[frame-interp] Ultra missed 30 consecutive "
                        "midpoints, reducing interpolation cap to %d\n",
                        adapt_ladder[idx - 1]);
            }
        }
        return;
    }
    g_adapt.miss_ema += 0.1 * ((miss ? 1.0 : 0.0) - g_adapt.miss_ema);
    if (++g_adapt.samples < ADAPT_MIN_SAMPLES) {
        return;
    }

    int idx = atomic_load(&g_adapt.perf_idx);
    double ema_ms = atomic_load(&g_adapt.ema_us) / 1000.0;
    int session_dim = MAX(g_interp.width, g_interp.height);

    if (g_adapt.miss_ema > ADAPT_MISS_STEP_DOWN &&
        idx > ADAPT_AUTO_FLOOR_IDX) {
        atomic_store(&g_adapt.perf_idx, idx - 1);
        fprintf(stderr,
                "[frame-interp] midpoints stale (%.0f%%, %.1fms): "
                "cap %d -> %d\n",
                g_adapt.miss_ema * 100.0, ema_ms, adapt_ladder[idx],
                adapt_ladder[idx - 1]);
        g_adapt.miss_ema = 0.0;
    } else if (g_adapt.miss_ema < ADAPT_MISS_STEP_UP &&
               idx + 1 < ADAPT_LADDER_LEN &&
               session_dim >= adapt_ladder[idx]) {
        /* Only raise while the rung is the binding constraint, and only
         * when the next rung's estimated cost (area-scaled — conservative,
         * since much of the cost is fixed overhead) still fits the budget.
         */
        double ratio = (double)adapt_ladder[idx + 1] * adapt_ladder[idx + 1] /
                       ((double)adapt_ladder[idx] * adapt_ladder[idx]);
        if (ema_ms > 0.0 && ema_ms * ratio < ADAPT_BUDGET_MS) {
            atomic_store(&g_adapt.perf_idx, idx + 1);
            fprintf(stderr,
                    "[frame-interp] headroom (%.1fms): cap %d -> %d\n",
                    ema_ms, adapt_ladder[idx], adapt_ladder[idx + 1]);
            g_adapt.miss_ema = 0.0;
        }
    }
    g_adapt.samples = 0;
}

static CVPixelBufferRef create_iosurface_pixel_buffer(int width, int height)
{
    NSDictionary *attrs = @{
        (NSString *)kCVPixelBufferWidthKey: @(width),
        (NSString *)kCVPixelBufferHeightKey: @(height),
        (NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
        (NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (NSString *)kCVPixelBufferMetalCompatibilityKey: @YES,
    };

    CVPixelBufferRef buffer = NULL;
    CVReturn status = CVPixelBufferCreate(
        kCFAllocatorDefault, width, height,
        kCVPixelFormatType_32BGRA,
        (__bridge CFDictionaryRef)attrs,
        &buffer);

    if (status != kCVReturnSuccess) {
        fprintf(stderr, "[frame-interp] Failed to create pixel buffer: %d\n",
                status);
        return NULL;
    }
    return buffer;
}

#if __has_include(<MetalFX/MTLFXFrameInterpolator.h>)
/* The ring owns the backing IOSurfaces. Only the serial worker submits
 * commands, and it waits for the final blit before publishing the slot. */
static struct {
    id<MTLCommandQueue> queue;
    id interpolator;
    id<MTLTexture> inputs[RING_SIZE];
    id<MTLTexture> outputs[2];
} metal;

static bool metal_supported(void)
{
    static dispatch_once_t once;
    static bool supported;
    dispatch_once(&once, ^{
        if (@available(macOS 26.0, iOS 26.0, *)) {
            id<MTLDevice> device = MTLCreateSystemDefaultDevice();
            supported = device && [MTLFXFrameInterpolatorDescriptor supportsDevice:device];
            [device release];
        }
    });
    return supported;
}

static void destroy_metal(void)
{
    [metal.interpolator release];
    [metal.queue release];
    for (int i = 0; i < RING_SIZE; i++) {
        [metal.inputs[i] release];
    }
    for (int i = 0; i < 2; i++) {
        [metal.outputs[i] release];
    }
    memset(&metal, 0, sizeof(metal));
}

static id<MTLTexture> new_texture(MTLPixelFormat format, MTLTextureUsage usage,
                                  CVPixelBufferRef buffer)
{
    MTLTextureDescriptor *desc = [MTLTextureDescriptor
        texture2DDescriptorWithPixelFormat:format width:g_interp.width
                                   height:g_interp.height mipmapped:NO];
    desc.usage = usage;
    if (buffer) {
        desc.storageMode = MTLStorageModeShared;
        return [metal.queue.device newTextureWithDescriptor:desc
            iosurface:CVPixelBufferGetIOSurface(buffer) plane:0];
    }
    desc.storageMode = MTLStorageModePrivate;
    return [metal.queue.device newTextureWithDescriptor:desc];
}

static bool metal_finish(id<MTLCommandBuffer> cmd)
{
    [cmd commit];
    [cmd waitUntilCompleted];
    if (cmd.status != MTLCommandBufferStatusCompleted) {
        fprintf(stderr, "[frame-interp] MetalFX command failed: %s\n",
                cmd.error.localizedDescription.UTF8String ?: "no command buffer");
        return false;
    }
    return true;
}

static bool start_metal(void) API_AVAILABLE(macos(26.0), ios(26.0))
{
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    metal.queue = [device newCommandQueue];
    [device release];
    if (!metal.queue) {
        return false;
    }
    MTLFXFrameInterpolatorDescriptor *desc =
        [[[MTLFXFrameInterpolatorDescriptor alloc] init] autorelease];
    desc.inputWidth = desc.outputWidth = g_interp.width;
    desc.inputHeight = desc.outputHeight = g_interp.height;
    desc.colorTextureFormat = desc.outputTextureFormat = MTLPixelFormatBGRA8Unorm;
    desc.uiTextureFormat = MTLPixelFormatBGRA8Unorm;
    desc.motionTextureFormat = MTLPixelFormatRG16Float;
    desc.depthTextureFormat = MTLPixelFormatDepth32Float;
    id<MTLFXFrameInterpolator> fx =
        [desc newFrameInterpolatorWithDevice:metal.queue.device];
    metal.interpolator = fx;
    if (!fx) {
        return false;
    }
    for (int i = 0; i < RING_SIZE; i++) {
        metal.inputs[i] = new_texture(desc.colorTextureFormat, fx.colorTextureUsage,
                                      g_interp.ring[i]);
        if (!metal.inputs[i]) {
            return false;
        }
    }
    for (int i = 0; i < 2; i++) {
        metal.outputs[i] = new_texture(desc.outputTextureFormat, MTLTextureUsageUnknown,
                                       g_interp.interp_output[i]);
        if (!metal.outputs[i]) {
            return false;
        }
    }

    // The composited guest framebuffer provides neither vectors nor depth.
    // Give MetalFX zero motion and a constant far background for every pair.
    fx.depthReversed = NO;
    fx.nearPlane = 0.1f;
    fx.farPlane = 100.0f;
    fx.fieldOfView = 60.0f;
    fx.aspectRatio = (float)g_interp.width / g_interp.height;
    fx.motionVectorScaleX = fx.motionVectorScaleY = 1.0f;
    fx.motionTexture = [new_texture(desc.motionTextureFormat,
        fx.motionTextureUsage | MTLTextureUsageRenderTarget, NULL) autorelease];
    fx.depthTexture = [new_texture(desc.depthTextureFormat,
        fx.depthTextureUsage | MTLTextureUsageRenderTarget, NULL) autorelease];
    fx.outputTexture = [new_texture(desc.outputTextureFormat,
        fx.outputTextureUsage, NULL) autorelease];
    if (!fx.motionTexture || !fx.depthTexture || !fx.outputTexture) {
        return false;
    }
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = fx.motionTexture;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    pass.depthAttachment.texture = fx.depthTexture;
    pass.depthAttachment.loadAction = MTLLoadActionClear;
    pass.depthAttachment.storeAction = MTLStoreActionStore;
    pass.depthAttachment.clearDepth = 0.95;
    id<MTLCommandBuffer> cmd = [metal.queue commandBuffer];
    id<MTLRenderCommandEncoder> encoder = [cmd renderCommandEncoderWithDescriptor:pass];
    if (!encoder) {
        return false;
    }
    [encoder endEncoding];
    return metal_finish(cmd);
}

static bool metal_process(int prev, int curr, int dest, uint64_t delta_ns,
                          bool reset)
    API_AVAILABLE(macos(26.0), ios(26.0))
{
    id<MTLFXFrameInterpolator> fx = metal.interpolator;
    fx.prevColorTexture = metal.inputs[prev];
    fx.colorTexture = metal.inputs[curr];
    fx.deltaTime = reset ? 1.0f / 30 : delta_ns / 1e9f;
    fx.shouldResetHistory = reset;
    id<MTLCommandBuffer> cmd = [metal.queue commandBuffer];
    if (!cmd) {
        return false;
    }
    [fx encodeToCommandBuffer:cmd];
    // MetalFX requires a private output. Present the shared IOSurface.
    id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
    if (!blit) {
        return false;
    }
    [blit copyFromTexture:fx.outputTexture toTexture:metal.outputs[dest]];
    [blit endEncoding];
    return metal_finish(cmd);
}
#else
static bool metal_supported(void)
{
    return false;
}
#endif

bool frame_interp_is_available(bool prefer_metalfx)
{
    if (prefer_metalfx && metal_supported()) {
        return true;
    }
    if (@available(macOS 15.4, iOS 26.0, *)) {
#if TARGET_OS_SIMULATOR
        return false;
#elif TARGET_OS_IOS || __MAC_OS_X_VERSION_MAX_ALLOWED >= 260000
        return [VTFrameRateConversionConfiguration isSupported];
#else
        return [VTFrameRateConversionConfiguration processorSupported];
#endif
    }
    return false;
}

/* Only the render thread touches this handle. During a size change the
 * background task owns the session, and the renderer uses real frames. */
static dispatch_group_t g_resize;

static bool resize_pending(dispatch_time_t timeout)
{
    if (!g_resize) {
        return false;
    }
    if (dispatch_group_wait(g_resize, timeout) != 0) {
        return true;
    }
    dispatch_release(g_resize);
    g_resize = NULL;
    return false;
}

static void destroy_session(void);

static bool start_vt(void)
{
#if !TARGET_OS_SIMULATOR
    if (@available(macOS 15.4, iOS 26.0, *)) {
        if (!frame_interp_is_available(false)) {
            return false;
        }
        // Create frame rate conversion configuration
        VTFrameRateConversionConfiguration *config =
            [[VTFrameRateConversionConfiguration alloc]
                initWithFrameWidth:g_interp.width
                       frameHeight:g_interp.height
                usePrecomputedFlow:NO
             qualityPrioritization:VTFrameRateConversionConfigurationQualityPrioritizationNormal
                          revision:VTFrameRateConversionConfigurationRevision1];
        g_interp.config = config;
        if (!config) {
            fprintf(stderr, "[frame-interp] Failed to create FRC config\n");
            return false;
        }

        // Create processor and start session
        VTFrameProcessor *processor = [[VTFrameProcessor alloc] init];
        g_interp.processor = processor;
        NSError *error = nil;
        BOOL ok = [processor
            startSessionWithConfiguration:config
                                    error:&error];
        if (!ok) {
            fprintf(stderr, "[frame-interp] Failed to start session: %s\n",
                    error.localizedDescription.UTF8String);
            [processor release];
            g_interp.processor = nil;
            [config release];
            g_interp.config = nil;
            return false;
        }
        return true;
    }
#endif
    return false;
}

static bool init_session(int width, int height)
{
    // MRC: pool for the autoreleased literals created below; the render
    // thread calling this has no pool of its own.
    @autoreleasepool {
    g_last_init_w = width;
    g_last_init_h = height;
    if (g_interp.initialized) {
        destroy_session();
    }

    memset(&g_interp, 0, sizeof(g_interp));
    atomic_store(&g_interp.ready_state, -1);

    if (!frame_interp_is_available(g_prefer_metalfx)) {
        fprintf(stderr, "[frame-interp] VTFrameRateConversion not available\n");
        return false;
    }

    if (@available(macOS 15.4, iOS 26.0, *)) {
        g_interp.src_width = width;
        g_interp.src_height = height;

        int interp_w, interp_h;
        compute_interp_dims(width, height, &interp_w, &interp_h);
        g_interp.width = interp_w;
        g_interp.height = interp_h;
        g_interp.needs_scale = (interp_w != width || interp_h != height);

        // Allocate ring buffer CVPixelBuffers at interpolation resolution
        for (int i = 0; i < RING_SIZE; i++) {
            g_interp.ring[i] =
                create_iosurface_pixel_buffer(interp_w, interp_h);
            if (!g_interp.ring[i]) {
                destroy_session();
                return false;
            }
        }

        // Allocate double-buffered output
        for (int i = 0; i < 2; i++) {
            g_interp.interp_output[i] =
                create_iosurface_pixel_buffer(interp_w, interp_h);
            if (!g_interp.interp_output[i]) {
                destroy_session();
                return false;
            }
            g_interp.interp_iosurface[i] =
                CVPixelBufferGetIOSurface(g_interp.interp_output[i]);
        }

#if __has_include(<MetalFX/MTLFXFrameInterpolator.h>)
        if (@available(macOS 26.0, iOS 26.0, *)) {
            if (g_prefer_metalfx && metal_supported()) {
                g_interp.using_metal = start_metal();
                if (!g_interp.using_metal) {
                    destroy_metal();
                }
            }
        }
#endif
        if (!g_interp.using_metal && !start_vt()) {
            destroy_session();
            return false;
        }

        // Create serial dispatch queue for async processing
        g_interp.queue = dispatch_queue_create(
            "org.xemu.frame-interp", DISPATCH_QUEUE_SERIAL);

        g_interp.initialized = true;
        atomic_store(&g_interp.frame_count, 0);
        atomic_init(&g_interp.reading, 0);

        fprintf(stderr,
                "[frame-interp] %s session started: %dx%d source, %dx%d "
                "interpolation%s\n",
                g_interp.using_metal ? "MetalFX" : "VideoToolbox",
                width, height, interp_w, interp_h,
                g_interp.needs_scale ? " (downscaled)" : "");
        return true;
    }

    return false;
    } // @autoreleasepool
}

static void destroy_session(void)
{
    // Wait for any pending async work to complete
    if (g_interp.queue) {
        dispatch_sync(g_interp.queue, ^{});
    }

#if __has_include(<MetalFX/MTLFXFrameInterpolator.h>)
    destroy_metal();
#endif
    if (@available(macOS 15.4, iOS 26.0, *)) {
        if (g_interp.processor) {
            [(VTFrameProcessor *)g_interp.processor endSession];
            [(VTFrameProcessor *)g_interp.processor release];
            g_interp.processor = nil;
        }
        [(id)g_interp.config release];
        g_interp.config = nil;
    }

    for (int i = 0; i < 2; i++) {
        if (g_interp.interp_output[i]) {
            CVPixelBufferRelease(g_interp.interp_output[i]);
            g_interp.interp_output[i] = NULL;
        }
        g_interp.interp_iosurface[i] = NULL;
    }

    for (int i = 0; i < RING_SIZE; i++) {
        if (g_interp.ring[i]) {
            CVPixelBufferRelease(g_interp.ring[i]);
            g_interp.ring[i] = NULL;
        }
    }

    if (g_interp.queue) {
        dispatch_release(g_interp.queue);
        g_interp.queue = nil;
    }

    atomic_store(&g_interp.ready_state, -1);
    g_interp.initialized = false;
}

bool frame_interp_init(int width, int height, bool prefer_metalfx)
{
    resize_pending(DISPATCH_TIME_FOREVER);
    g_prefer_metalfx = prefer_metalfx;
    return init_session(width, height);
}

void frame_interp_finalize(void)
{
    resize_pending(DISPATCH_TIME_FOREVER);
    destroy_session();
}

// Both input slots are reserved until this synchronous call returns.
static void process_pair(int prev_idx, int curr_idx, int fc)
{
    @autoreleasepool {
    if (@available(macOS 15.4, iOS 26.0, *)) {
#if !TARGET_OS_SIMULATOR
        // Write to the buffer NOT currently being displayed
        int ready = atomic_load(&g_interp.ready_state);
        int write_idx = (ready >= 0 && (ready & 1) == 0) ? 1 : 0;

#if __has_include(<MetalFX/MTLFXFrameInterpolator.h>)
        if (@available(macOS 26.0, iOS 26.0, *)) {
            if (g_interp.using_metal) {
                uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
                uint64_t delta = g_interp.capture_ns[curr_idx] -
                                 g_interp.capture_ns[prev_idx];
                bool reset = g_interp.last_processed != fc - 1 ||
                             delta > 250000000ull;
                if (metal_process(prev_idx, curr_idx, write_idx, delta, reset)) {
                    g_interp.last_processed = fc;
                    adapt_note_sample((clock_gettime_nsec_np(CLOCK_UPTIME_RAW) -
                                       start) / 1e6);
                    // On a history reset MetalFX may copy the current frame.
                    if (!reset) {
                        atomic_store(&g_interp.ready_state, (fc << 1) | write_idx);
                    }
                    return;
                }
                fprintf(stderr, "[frame-interp] MetalFX failed, trying VideoToolbox\n");
                destroy_metal();
                g_interp.using_metal = false;
                g_interp.last_processed = 0;
                if (!start_vt()) {
                    return;
                }
            }
        }
#endif
        if (!g_interp.processor) {
            return;
        }
        CMTime prev_time = CMTimeMake(fc - 1, 30);
        CMTime curr_time = CMTimeMake(fc, 30);

        // MRC: everything created here is autoreleased and drained by the
        // enclosing pool when this (synchronous) VT pass returns.
        VTFrameProcessorFrame *src_frame =
            [[[VTFrameProcessorFrame alloc]
                initWithBuffer:g_interp.ring[prev_idx]
                presentationTimeStamp:prev_time] autorelease];
        VTFrameProcessorFrame *next_frame =
            [[[VTFrameProcessorFrame alloc]
                initWithBuffer:g_interp.ring[curr_idx]
                presentationTimeStamp:curr_time] autorelease];

        if (!src_frame || !next_frame) {
            return;
        }

        VTFrameProcessorFrame *dest_frame =
            [[[VTFrameProcessorFrame alloc]
                initWithBuffer:g_interp.interp_output[write_idx]
                presentationTimeStamp:CMTimeMake(fc * 2 - 1, 60)] autorelease];

        if (!dest_frame) {
            return;
        }

        // Coalescing may have skipped a pair. Invalidate VT's cached
        // references when the previous submission was not adjacent.
        VTFrameRateConversionParametersSubmissionMode mode =
            g_interp.last_processed == 0 || g_interp.last_processed == fc - 1
            ? VTFrameRateConversionParametersSubmissionModeSequential
            : VTFrameRateConversionParametersSubmissionModeRandom;
        VTFrameRateConversionParameters *params =
            [[[VTFrameRateConversionParameters alloc]
                initWithSourceFrame:src_frame
                          nextFrame:next_frame
                        opticalFlow:nil
                 interpolationPhase:@[@0.5]
                     submissionMode:mode
                  destinationFrames:@[dest_frame]] autorelease];

        if (!params) {
            return;
        }

        NSError *error = nil;
        VTFrameProcessor *processor =
            (VTFrameProcessor *)g_interp.processor;
        uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        BOOL ok = [processor processWithParameters:params
                                             error:&error];
        if (ok) {
            g_interp.last_processed = fc;
            adapt_note_sample(
                (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0) / 1e6);
            // Atomically publish the new result with its frame count
            atomic_store(&g_interp.ready_state, (fc << 1) | write_idx);
        }
#endif
    }
    } // @autoreleasepool
}

bool frame_interp_get_size(int *width, int *height)
{
    if (resize_pending(DISPATCH_TIME_NOW) || !g_interp.initialized) {
        return false;
    }
    *width = g_interp.width;
    *height = g_interp.height;
    return true;
}

// Copy IOSurface data into the ring buffer slot (with optional downscale).
// Must be called from the dispatch queue.
static void do_push_copy(IOSurfaceRef surface, int head)
{
    CVPixelBufferRef dst = g_interp.ring[head];

    // Decide per surface: the caller may hand us a GPU-downscaled
    // companion already at interpolation size, in which case the copy is
    // a plain memcpy regardless of the session's source dimensions.
    bool needs_scale =
        (int)IOSurfaceGetWidth(surface) != g_interp.width ||
        (int)IOSurfaceGetHeight(surface) != g_interp.height;

    IOSurfaceLock(surface, kIOSurfaceLockReadOnly, NULL);
    CVPixelBufferLockBaseAddress(dst, 0);

    if (needs_scale) {
        vImage_Buffer src_buf = {
            .data = IOSurfaceGetBaseAddress(surface),
            .width = (vImagePixelCount)IOSurfaceGetWidth(surface),
            .height = (vImagePixelCount)IOSurfaceGetHeight(surface),
            .rowBytes = IOSurfaceGetBytesPerRow(surface),
        };
        vImage_Buffer dst_buf = {
            .data = CVPixelBufferGetBaseAddress(dst),
            .width = (vImagePixelCount)g_interp.width,
            .height = (vImagePixelCount)g_interp.height,
            .rowBytes = CVPixelBufferGetBytesPerRow(dst),
        };
        vImageScale_ARGB8888(&src_buf, &dst_buf, NULL, kvImageNoFlags);
    } else {
        void *src_ptr = IOSurfaceGetBaseAddress(surface);
        void *dst_ptr = CVPixelBufferGetBaseAddress(dst);
        size_t src_stride = IOSurfaceGetBytesPerRow(surface);
        size_t dst_stride = CVPixelBufferGetBytesPerRow(dst);
        size_t copy_height = MIN((size_t)g_interp.height,
                                 IOSurfaceGetHeight(surface));
        size_t copy_width_bytes = MIN(src_stride, dst_stride);

        for (size_t y = 0; y < copy_height; y++) {
            memcpy((uint8_t *)dst_ptr + y * dst_stride,
                   (uint8_t *)src_ptr + y * src_stride,
                   copy_width_bytes);
        }
    }

    CVPixelBufferUnlockBaseAddress(dst, 0);
    IOSurfaceUnlock(surface, kIOSurfaceLockReadOnly, NULL);
}

void frame_interp_set_display_size(int width, int height)
{
    if (width > 0 && height > 0) {
        atomic_store(&g_adapt.display_w, width);
        atomic_store(&g_adapt.display_h, height);
    }
}

/* Auto adapts continuously. Ultra can step down after persistent misses. */
void frame_interp_set_quality_cap(int max_dim)
{
    static int applied = -1;
    if (max_dim == applied) {
        return;
    }
    applied = max_dim;
    g_adapt.pinned = max_dim > 0;
    if (g_adapt.pinned) {
        int idx = 0;
        while (idx + 1 < ADAPT_LADDER_LEN && adapt_ladder[idx + 1] <= max_dim) {
            idx++;
        }
        atomic_store(&g_adapt.perf_idx, idx);
    }
}

void frame_interp_push_frame(IOSurfaceRef surface)
{
    if (!surface || resize_pending(DISPATCH_TIME_NOW)) {
        return;
    }
    if (!g_interp.initialized) {
        if (g_last_init_w <= 0) {
            return;
        }
        static uint64_t last_retry_ns;
        uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        if (now - last_retry_ns < 1000000000ull) {
            return;
        }
        last_retry_ns = now;
        if (!frame_interp_init(g_last_init_w, g_last_init_h, g_prefer_metalfx)) {
            return;
        }
    }

    // Re-init the session when the adaptive target (perf rung, display
    // size, or a UI-pinned cap) no longer matches the session dimensions.
    // Rate-limit live resize and keep model loading off the render thread.
    int want_w, want_h;
    compute_interp_dims(g_interp.src_width, g_interp.src_height, &want_w,
                        &want_h);
    if (want_w != g_interp.width || want_h != g_interp.height) {
        static uint64_t last_reinit_ns;
        uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        if (now - last_reinit_ns > 1000000000ull) {
            last_reinit_ns = now;
            int width = g_interp.src_width, height = g_interp.src_height;
            g_resize = dispatch_group_create();
            dispatch_group_async(g_resize,
                dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                    init_session(width, height);
                });
            return;
        }
    }

    // Did the previous pair's midpoint complete in time to be consumed?
    // (The consumer queried it just before this call.)
    int fc_old = atomic_load(&g_interp.frame_count);
    if (fc_old >= 2) {
        int state = atomic_load(&g_interp.ready_state);
        adapt_note_consumption(state < 0 || (state >> 1) != fc_old);
    }

    // Invalidate queued pairs before inspecting the worker's reservation.
    // With sequentially consistent operations, either we see its slots
    // or it sees the newer frame count and skips the stale job.
    int fc = atomic_fetch_add(&g_interp.frame_count, 1) + 1;
    int prev = g_interp.ring_head;
    unsigned int busy = atomic_load(&g_interp.reading) | (1u << prev);
    int head = (prev + 1) % RING_SIZE;
    while (busy & (1u << head)) {
        head = (head + 1) % RING_SIZE;
    }
    g_interp.ring_head = head;
    g_interp.capture_ns[head] = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);

    // Copy the pixels NOW, while the caller still holds the display
    // surface between nv2a_get_framebuffer_surface and its release —
    // a deferred copy could read a surface Vulkan has already overwritten.
    do_push_copy(surface, head);

    if (fc < 2) {
        return;
    }

    // Only interpolation runs async. Capture head and fc by value —
    // the queue may run this block after further pushes have advanced
    // the live counters.
    dispatch_async(g_interp.queue, ^{
        if (!g_interp.initialized) {
            return;
        }

        // Reserve before checking freshness, including when processing falls
        // several frames behind. Only one block runs at a time.
        atomic_store(&g_interp.reading, (1u << prev) | (1u << head));
        if (atomic_load(&g_interp.frame_count) == fc) {
            process_pair(prev, head, fc);
        }
        atomic_store(&g_interp.reading, 0);
    });
}

bool frame_interp_uses_metalfx(void)
{
    return !resize_pending(DISPATCH_TIME_NOW) && g_interp.initialized &&
           atomic_load(&g_interp.using_metal);
}

int frame_interp_frame_count(void)
{
    if (resize_pending(DISPATCH_TIME_NOW) || !g_interp.initialized) {
        return 0;
    }
    return atomic_load(&g_interp.frame_count);
}

IOSurfaceRef frame_interp_get_interpolated(int *out_fc)
{
    if (resize_pending(DISPATCH_TIME_NOW) || !g_interp.initialized ||
        atomic_load(&g_interp.frame_count) < 2) {
        return NULL;
    }

    // Non-blocking. Only return the midpoint of the newest pushed pair:
    // any older midpoint lies temporally behind a frame the caller has
    // already displayed and would step motion backwards.
    int state = atomic_load(&g_interp.ready_state);
    if (state < 0) {
        return NULL;
    }
    int result_fc = state >> 1;
    if (result_fc != atomic_load(&g_interp.frame_count)) {
        return NULL;
    }
    if (out_fc) {
        *out_fc = result_fc;
    }
    return g_interp.interp_iosurface[state & 1];
}
