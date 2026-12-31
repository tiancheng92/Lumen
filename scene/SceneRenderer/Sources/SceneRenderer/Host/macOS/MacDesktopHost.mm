#import "MacDesktopHost.h"
#include "../../Gpu/Metal/MetalBridge.h"
#import <objc/runtime.h>

#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CGWindowLevel.h>
#import <IOKit/graphics/IOGraphicsTypes.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <QuartzCore/CATransaction.h>
#import <QuartzCore/CADisplayLink.h>
#import <QuartzCore/CAMetalLayer.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <condition_variable>
#include <mutex>
#include <unordered_map>

// --- media-status routing --------------------------------------------------
//
// Runtime media-status support lives on `sr::SceneWallpaper::setMediaStatus`.
// It propagates the snapshot into scenescript as `mediaPlaybackChanged`,
// `mediaPropertiesChanged`, and `mediaThumbnailChanged` callbacks. This
// MacDesktopHost is a generic desktop-window/input host and intentionally does
// not own the wallpaper instance; app-level code that observes macOS
// now-playing state should construct `sr::MediaStatus` and call that runtime
// entry point directly.

#ifdef LUMEN_SCENE_MEASURE
#import "../../../../Tests/MeasuredMetalLayer.h"
#else
using MeasuredMetalLayer = CAMetalLayer;
#endif

@interface SceneRendererWallpaperWindow : NSPanel
@end

// Each display owns a short sample. Late callbacks keep only their own counters alive.
@interface SRFrameSample : NSObject {
@public
    std::atomic<double> start;
    double gpuTime;
    unsigned presented;
    unsigned completed;
}
@end
@implementation SRFrameSample
@end

@implementation SceneRendererWallpaperWindow
- (BOOL)canBecomeKeyWindow {
    return NO;
}
- (BOOL)canBecomeMainWindow {
    return NO;
}
- (NSRect)constrainFrameRect:(NSRect)frameRect toScreen:(NSScreen*)screen {
    return frameRect;
}
@end

// Weakly-held wrapper to safely pass a C++ host pointer into NSTimer blocks.
// NSTimer retains its block strongly; by wrapping the C++ pointer in an ObjC
// object that the host owns, we can nil out the pointer before the host is
// freed, preventing use-after-free in timer/dispatch_async callbacks.
@interface SRHostRef : NSObject {
@public
    std::uint16_t fps;
    bool timed_present;
    double deadline, previous, input_deadline;
}
@property (nonatomic, assign) void* hostPtr;
- (void)tick:(CADisplayLink*)link;
@end

namespace
{

struct MacDesktopHost {
    SceneRendererMacDesktopCallbacks callbacks {};
    NSWindow*                        window { nil };
    CGDirectDisplayID                display_id { 0 };
    CADisplayLink*                   link { nil };
    NSTimer*                         input_timer { nil };
    bool                             input_paused { false };
    bool                             poll_on_tick { false };
    bool                             scripted { true };
    id                               geometry_observer { nil };
    SRHostRef*                       hostRef { nil };  // ObjC wrapper for safe weak reference
    CAMetalLayer*                    surface_layer { nil };
    CGSize                           panel_pixels {};
    NSUInteger                       last_buttons { 0 };
    NSPoint                          last_mouse { NAN, NAN };
    bool                             mouse_inside { false };
    bool                             sent_enter { false };
    bool                             playback_deferred { false };
    std::atomic<bool>                first_frame_presented { false };
    std::atomic<bool>                activation_requested { false };
    std::atomic<bool>                activation_confirmed { false };
    std::atomic<bool>                activation_frame_pending { false };
    std::atomic<bool>                activation_failure_pending { false };
    std::atomic<bool>                activation_failure_reported { false };
    std::atomic<bool>                deactivation_requested { false };
    std::atomic<bool>                deactivation_confirmed { false };
    std::atomic<bool>                metal_presenter_enabled { false };
    std::mutex                       present_mutex;
    id<MTLDevice>                    presenter_device { nil };
    id<MTLCommandQueue>              fallback_queue { nil };
    id<MTLRenderPipelineState>       present_pipeline { nil };
    id<MTLSamplerState>              present_sampler { nil };
    id<MTLFXSpatialScaler>           spatial_scaler { nil };
    id<MTLTexture>                   spatial_input { nil };
    id<MTLTexture>                   spatial_output { nil };
    MTLPixelFormat                   scaler_input_format { MTLPixelFormatInvalid };
    MTLPixelFormat                   scaler_output_format { MTLPixelFormatInvalid };
    NSUInteger                       scaler_input_width { 0 };
    NSUInteger                       scaler_input_height { 0 };
    NSUInteger                       scaler_output_width { 0 };
    NSUInteger                       scaler_output_height { 0 };
    bool                             scaler_attempted { false };
    bool                             metalfx_supported { false };
    bool                             logged_metalfx { false };
    bool                             logged_linear { false };
};

NSString* PresenterShaderSource() {
    return @"#include <metal_stdlib>\n"
            "using namespace metal;\n"
            "struct VSOut { float4 position [[position]]; float2 uv; };\n"
            "vertex VSOut vs_main(uint vid [[vertex_id]]) {\n"
            "    float2 pos[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };\n"
            "    float2 uv[3] = { float2(0.0, 1.0), float2(2.0, 1.0), float2(0.0, -1.0) };\n"
            "    VSOut value;\n"
            "    value.position = float4(pos[vid], 0.0, 1.0);\n"
            "    value.uv = uv[vid];\n"
            "    return value;\n"
            "}\n"
            "fragment float4 fs_main(VSOut value [[stage_in]], texture2d<float> texture [[texture(0)]], sampler texture_sampler [[sampler(0)]]) {\n"
            "    return texture.sample(texture_sampler, value.uv);\n"
            "}\n";
}

void ResetSpatialScaler(MacDesktopHost* host) {
    if (host == nullptr) return;
    if (host->spatial_scaler != nil) {
        [host->spatial_scaler release];
        host->spatial_scaler = nil;
    }
    if (host->spatial_input != nil) {
        [host->spatial_input release];
        host->spatial_input = nil;
    }
    if (host->spatial_output != nil) {
        [host->spatial_output release];
        host->spatial_output = nil;
    }
    host->scaler_input_format = MTLPixelFormatInvalid;
    host->scaler_output_format = MTLPixelFormatInvalid;
    host->scaler_input_width = 0;
    host->scaler_input_height = 0;
    host->scaler_output_width = 0;
    host->scaler_output_height = 0;
    host->scaler_attempted = false;
}

void ReleasePresenter(MacDesktopHost* host) {
    if (host == nullptr) return;
    ResetSpatialScaler(host);
    if (host->present_sampler != nil) {
        [host->present_sampler release];
        host->present_sampler = nil;
    }
    if (host->present_pipeline != nil) {
        [host->present_pipeline release];
        host->present_pipeline = nil;
    }
    if (host->fallback_queue != nil) {
        [host->fallback_queue release];
        host->fallback_queue = nil;
    }
    if (host->presenter_device != nil) {
        [host->presenter_device release];
        host->presenter_device = nil;
    }
    host->metalfx_supported = false;
}

struct SharedPresenterState {
    id<MTLRenderPipelineState> pipeline { nil };
    id<MTLSamplerState>        sampler { nil };
};

bool BuildPresenter(MacDesktopHost* host, id<MTLDevice> device) {
    if (host == nullptr || device == nil || host->surface_layer == nil) return false;
    if (host->presenter_device == device && host->fallback_queue != nil &&
        host->present_pipeline != nil && host->present_sampler != nil) return true;

    ReleasePresenter(host);
    host->presenter_device = [device retain];
    host->fallback_queue = [device newCommandQueue];
    if (host->fallback_queue == nil) return false;

    static std::mutex shared_mutex;
    static std::unordered_map<std::uint64_t, SharedPresenterState> shared_presenters;
    const std::uint64_t cache_key =
        (device.registryID ^ (static_cast<std::uint64_t>(host->surface_layer.pixelFormat) * 0x9E3779B97F4A7C15ULL));
    {
        std::lock_guard lock(shared_mutex);
        auto it = shared_presenters.find(cache_key);
        if (it != shared_presenters.end() && it->second.pipeline != nil &&
            it->second.sampler != nil && it->second.pipeline.device == device) {
            host->present_pipeline = [it->second.pipeline retain];
            host->present_sampler = [it->second.sampler retain];
            host->metalfx_supported = [MTLFXSpatialScalerDescriptor supportsDevice:device];
            return true;
        }
    }

    NSError* error = nil;
    id<MTLLibrary> library = [device newLibraryWithSource:PresenterShaderSource()
                                                  options:nil
                                                    error:&error];
    if (library == nil) {
        NSLog(@"SceneRenderer Metal presenter shader compile failed: %@", error);
        return false;
    }
    id<MTLFunction> vertex = [library newFunctionWithName:@"vs_main"];
    id<MTLFunction> fragment = [library newFunctionWithName:@"fs_main"];
    if (vertex == nil || fragment == nil) {
        [vertex release];
        [fragment release];
        [library release];
        return false;
    }

    MTLRenderPipelineDescriptor* pipeline_desc = [[MTLRenderPipelineDescriptor alloc] init];
    pipeline_desc.vertexFunction = vertex;
    pipeline_desc.fragmentFunction = fragment;
    pipeline_desc.colorAttachments[0].pixelFormat = host->surface_layer.pixelFormat;
    host->present_pipeline =
        [device newRenderPipelineStateWithDescriptor:pipeline_desc error:&error];
    [pipeline_desc release];
    [vertex release];
    [fragment release];
    [library release];
    if (host->present_pipeline == nil) {
        NSLog(@"SceneRenderer Metal presenter pipeline creation failed: %@", error);
        return false;
    }

    MTLSamplerDescriptor* sampler_desc = [[MTLSamplerDescriptor alloc] init];
    sampler_desc.minFilter = MTLSamplerMinMagFilterLinear;
    sampler_desc.magFilter = MTLSamplerMinMagFilterLinear;
    sampler_desc.sAddressMode = MTLSamplerAddressModeClampToEdge;
    sampler_desc.tAddressMode = MTLSamplerAddressModeClampToEdge;
    host->present_sampler = [device newSamplerStateWithDescriptor:sampler_desc];
    [sampler_desc release];
    host->metalfx_supported = [MTLFXSpatialScalerDescriptor supportsDevice:device];
    if (host->present_sampler != nil) {
        std::lock_guard lock(shared_mutex);
        auto& entry = shared_presenters[cache_key];
        if (entry.pipeline == nil) {
            entry.pipeline = [host->present_pipeline retain];
            entry.sampler = [host->present_sampler retain];
        }
    }
    return host->present_sampler != nil;
}

void SetPresenterDevice(MacDesktopHost* host, id<MTLDevice> device) {
    if (host == nullptr || device == nil || host->surface_layer == nil ||
        host->surface_layer.device == device) return;
    auto update = ^{
      host->surface_layer.device = device;
      host->surface_layer.framebufferOnly = NO;
    };
    if (NSThread.isMainThread) update();
    else dispatch_sync(dispatch_get_main_queue(), update);
}

bool EnsureSpatialScaler(MacDesktopHost* host, id<MTLTexture> source,
                         id<MTLTexture> destination) {
    if (host == nullptr || source == nil || destination == nil ||
        ! host->metalfx_supported) return false;
    const bool same_key = host->scaler_input_format == source.pixelFormat &&
                          host->scaler_output_format == destination.pixelFormat &&
                          host->scaler_input_width == source.width &&
                          host->scaler_input_height == source.height &&
                          host->scaler_output_width == destination.width &&
                          host->scaler_output_height == destination.height;
    if (same_key && host->scaler_attempted) return host->spatial_scaler != nil;

    ResetSpatialScaler(host);
    host->scaler_input_format = source.pixelFormat;
    host->scaler_output_format = destination.pixelFormat;
    host->scaler_input_width = source.width;
    host->scaler_input_height = source.height;
    host->scaler_output_width = destination.width;
    host->scaler_output_height = destination.height;
    host->scaler_attempted = true;

    MTLFXSpatialScalerDescriptor* desc = [[MTLFXSpatialScalerDescriptor alloc] init];
    desc.colorTextureFormat = source.pixelFormat;
    desc.outputTextureFormat = destination.pixelFormat;
    desc.inputWidth = source.width;
    desc.inputHeight = source.height;
    desc.outputWidth = destination.width;
    desc.outputHeight = destination.height;
    desc.colorProcessingMode = MTLFXSpatialScalerColorProcessingModePerceptual;
    host->spatial_scaler = [desc newSpatialScalerWithDevice:host->presenter_device];
    [desc release];
    return host->spatial_scaler != nil;
}

id<MTLTexture> EnsureSpatialInput(MacDesktopHost* host, id<MTLTexture> source) {
    if (host == nullptr || host->spatial_scaler == nil || source == nil) return nil;
    if (host->spatial_input != nil &&
        host->spatial_input.pixelFormat == source.pixelFormat &&
        host->spatial_input.width == source.width &&
        host->spatial_input.height == source.height) return host->spatial_input;
    if (host->spatial_input != nil) {
        [host->spatial_input release];
        host->spatial_input = nil;
    }
    MTLTextureDescriptor* desc =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:source.pixelFormat
                                                           width:source.width
                                                          height:source.height
                                                       mipmapped:NO];
    desc.storageMode = MTLStorageModePrivate;
    desc.usage = host->spatial_scaler.colorTextureUsage;
    host->spatial_input = [host->presenter_device newTextureWithDescriptor:desc];
    return host->spatial_input;
}

id<MTLTexture> EnsureSpatialOutput(MacDesktopHost* host, id<MTLTexture> destination) {
    if (host == nullptr || host->spatial_scaler == nil || destination == nil) return nil;
    if (host->spatial_output != nil &&
        host->spatial_output.pixelFormat == destination.pixelFormat &&
        host->spatial_output.width == destination.width &&
        host->spatial_output.height == destination.height) return host->spatial_output;
    if (host->spatial_output != nil) {
        [host->spatial_output release];
        host->spatial_output = nil;
    }
    MTLTextureDescriptor* desc =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:destination.pixelFormat
                                                           width:destination.width
                                                          height:destination.height
                                                       mipmapped:NO];
    desc.storageMode = MTLStorageModePrivate;
    desc.usage = host->spatial_scaler.outputTextureUsage | MTLTextureUsageShaderRead;
    host->spatial_output = [host->presenter_device newTextureWithDescriptor:desc];
    return host->spatial_output;
}

void EncodeTexture(MacDesktopHost* host, id<MTLCommandBuffer> command_buffer,
                   id<MTLTexture> source, id<MTLTexture> destination) {
    MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = destination;
    pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> encoder =
        [command_buffer renderCommandEncoderWithDescriptor:pass];
    [encoder setRenderPipelineState:host->present_pipeline];
    [encoder setFragmentTexture:source atIndex:0];
    [encoder setFragmentSamplerState:host->present_sampler atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [encoder endEncoding];
}

void CaptureDiagnosticPresentation(id<MTLCommandBuffer> command_buffer, id<MTLTexture> texture) {
    static bool recorded = false;
    const char* directory = std::getenv("SCENERENDERER_DIAGNOSTICS_DIR");
    if (directory == nullptr || recorded || texture.pixelFormat != MTLPixelFormatBGRA8Unorm) return;
    NSString* root = [NSString stringWithUTF8String:directory];
    if (![NSFileManager.defaultManager fileExistsAtPath:[root stringByAppendingPathComponent:@"capture"]]) return;
    const NSUInteger width = texture.width;
    const NSUInteger height = texture.height;
    const NSUInteger row_bytes = (width * 4 + 255) & ~NSUInteger(255);
    if (height == 0 || row_bytes > 256 * 1024 * 1024 / height) return;
    id<MTLBuffer> buffer = [texture.device newBufferWithLength:row_bytes * height options:MTLResourceStorageModeShared];
    if (buffer == nil) return;
    id<MTLBlitCommandEncoder> blit = [command_buffer blitCommandEncoder];
    if (blit == nil) { [buffer release]; return; }
    [blit copyFromTexture:texture sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
              sourceSize:MTLSizeMake(width, height, 1) toBuffer:buffer destinationOffset:0
              destinationBytesPerRow:row_bytes destinationBytesPerImage:row_bytes * height];
    [blit endEncoding];
    recorded = true;
    NSString* destination = [root stringByAppendingPathComponent:@"metalfx-present.ppm"];
    [command_buffer addCompletedHandler:^(id<MTLCommandBuffer> completed) {
        if (completed.status == MTLCommandBufferStatusCompleted) {
            NSMutableData* data = [NSMutableData data];
            NSString* header = [NSString stringWithFormat:@"P6\n%lu %lu\n255\n", width, height];
            [data appendData:[header dataUsingEncoding:NSASCIIStringEncoding]];
            const auto* bytes = static_cast<const uint8_t*>(buffer.contents);
            for (NSUInteger y = 0; y < height; ++y) {
                for (NSUInteger x = 0; x < width; ++x) {
                    const auto* pixel = bytes + y * row_bytes + x * 4;
                    const uint8_t rgb[] = { pixel[2], pixel[1], pixel[0] };
                    [data appendBytes:rgb length:3];
                }
            }
            [data writeToFile:destination atomically:YES];
        }
    }];
    [buffer release];
}

void CopyTexture(id<MTLCommandBuffer> command_buffer, id<MTLTexture> source,
                 id<MTLTexture> destination) {
    id<MTLBlitCommandEncoder> encoder = [command_buffer blitCommandEncoder];
    [encoder copyFromTexture:source
                 sourceSlice:0
                 sourceLevel:0
                toTexture:destination
                 destinationSlice:0
                 destinationLevel:0
                 sliceCount:1
                 levelCount:1];
    [encoder endEncoding];
}

NSScreen* ResolveScreen(CGDirectDisplayID display_id) {
    if (display_id == 0) return nil;
    for (NSScreen* screen in NSScreen.screens) {
        NSNumber* number = screen.deviceDescription[@"NSScreenNumber"];
        if (number != nil && number.unsignedIntValue == display_id) return screen;
    }
    return nil;
}

double Clamp01(double value) {
    return std::clamp(value, 0.0, 1.0);
}

bool NearlyEqual(CGFloat lhs, CGFloat rhs) {
    return std::abs(lhs - rhs) <= 0.5;
}

bool AppKitRectMatches(NSRect lhs, NSRect rhs) {
    return NearlyEqual(NSMinX(lhs), NSMinX(rhs)) &&
           NearlyEqual(NSMinY(lhs), NSMinY(rhs)) &&
           NearlyEqual(NSWidth(lhs), NSWidth(rhs)) &&
           NearlyEqual(NSHeight(lhs), NSHeight(rhs));
}

bool CoreGraphicsRectMatches(CGRect lhs, CGRect rhs) {
    return NearlyEqual(CGRectGetMinX(lhs), CGRectGetMinX(rhs)) &&
           NearlyEqual(CGRectGetMinY(lhs), CGRectGetMinY(rhs)) &&
           NearlyEqual(CGRectGetWidth(lhs), CGRectGetWidth(rhs)) &&
           NearlyEqual(CGRectGetHeight(lhs), CGRectGetHeight(rhs));
}

bool SizeMatches(CGSize lhs, CGSize rhs) {
    return NearlyEqual(lhs.width, rhs.width) && NearlyEqual(lhs.height, rhs.height);
}

CGDirectDisplayID ScreenDisplayID(NSScreen* screen) {
    NSNumber* number = screen.deviceDescription[@"NSScreenNumber"];
    return number != nil ? number.unsignedIntValue : 0;
}

bool WindowServerState(NSWindow* window, CGRect& bounds, bool& onscreen, double& alpha) {
    if (window == nil || window.windowNumber <= 0) return false;
    CFArrayRef windows = CGWindowListCopyWindowInfo(
        kCGWindowListOptionIncludingWindow,
        static_cast<CGWindowID>(window.windowNumber));
    if (windows == nullptr || CFArrayGetCount(windows) != 1) {
        if (windows != nullptr) CFRelease(windows);
        return false;
    }
    auto info = static_cast<CFDictionaryRef>(CFArrayGetValueAtIndex(windows, 0));
    auto bounds_value = static_cast<CFDictionaryRef>(
        CFDictionaryGetValue(info, kCGWindowBounds));
    const bool has_bounds = bounds_value != nullptr &&
                            CGRectMakeWithDictionaryRepresentation(bounds_value, &bounds);
    auto onscreen_value = static_cast<CFBooleanRef>(
        CFDictionaryGetValue(info, kCGWindowIsOnscreen));
    onscreen = onscreen_value != nullptr && CFBooleanGetValue(onscreen_value);
    auto alpha_value = static_cast<CFNumberRef>(CFDictionaryGetValue(info, kCGWindowAlpha));
    alpha = 0.0;
    if (alpha_value != nullptr) {
        CFNumberGetValue(alpha_value, kCFNumberDoubleType, &alpha);
    }
    CFRelease(windows);
    return has_bounds;
}

// A scaled HiDPI desktop can have a much larger backing store than its panel.
CGSize PanelPixels(CGDirectDisplayID display) {
    if (CGDisplayIsInMirrorSet(display)) return {};
    CFArrayRef modes = CGDisplayCopyAllDisplayModes(display, nullptr);
    if (!modes) return {};
    CGSize pixels {};
    for (CFIndex i = 0; i < CFArrayGetCount(modes); ++i) {
        auto mode = (CGDisplayModeRef)CFArrayGetValueAtIndex(modes, i);
        if (!(CGDisplayModeGetIOFlags(mode) & kDisplayModeNativeFlag)) continue;
        const CGSize size = CGSizeMake(CGDisplayModeGetPixelWidth(mode), CGDisplayModeGetPixelHeight(mode));
        if (size.width == 0 || size.height == 0) continue;
        if (pixels.width && !CGSizeEqualToSize(size, pixels)) {
            pixels = {};
            break;
        }
        pixels = size;
    }
    CFRelease(modes);
    return pixels;
}

constexpr CGFloat SurfaceScale(CGSize points, CGFloat backing, CGSize panel) {
    if (points.width <= 0 || points.height <= 0 || panel.width <= 0 || panel.height <= 0)
        return backing;
    if ((points.width > points.height) != (panel.width > panel.height))
        std::swap(panel.width, panel.height);
    return std::min({backing, panel.width / points.width, panel.height / points.height});
}
static_assert(SurfaceScale({3360, 1890}, 2, {3840, 2160}) == 3840.0 / 3360);
static_assert(SurfaceScale({1169, 1800}, 2, {3024, 1964}) == 3024.0 / 1800);
static_assert(SurfaceScale({1920, 1080}, 1, {3840, 2160}) == 1);
static_assert(SurfaceScale({1920, 1080}, 2, {}) == 2);

CGFloat SurfaceScale(const MacDesktopHost* host, NSScreen* screen) {
    return SurfaceScale(screen.frame.size, screen.backingScaleFactor, host->panel_pixels);
}

CGSize SurfaceSize(const MacDesktopHost* host, NSScreen* screen) {
    const CGFloat scale = SurfaceScale(host, screen);
    return CGSizeMake(std::round(NSWidth(screen.frame) * scale), std::round(NSHeight(screen.frame) * scale));
}

bool NormalizeGeometry(MacDesktopHost* host) {
    if (host == nullptr || host->window == nil || host->surface_layer == nil) return false;
    NSScreen* screen = ResolveScreen(host->display_id);
    if (screen == nil || ScreenDisplayID(screen) != host->display_id) return false;
    NSRect frame = screen.frame;
    if (! std::isfinite(NSMinX(frame)) || ! std::isfinite(NSMinY(frame)) ||
        ! std::isfinite(NSWidth(frame)) || ! std::isfinite(NSHeight(frame)) ||
        NSWidth(frame) <= 0.0 || NSHeight(frame) <= 0.0) {
        return false;
    }
    if (! AppKitRectMatches(host->window.frame, frame)) {
        [host->window setFrame:frame display:YES];
    }
    NSView* content_view = host->window.contentView;
    if (content_view == nil) return false;
    [content_view layoutSubtreeIfNeeded];
    const NSRect bounds = content_view.bounds;
    host->surface_layer.frame = bounds;
    host->surface_layer.contentsScale = SurfaceScale(host, screen);
    host->surface_layer.drawableSize = SurfaceSize(host, screen);
    [host->window displayIfNeeded];
    [content_view displayIfNeeded];
    [CATransaction flush];
    return true;
}

bool ValidateGeometry(MacDesktopHost* host, bool activated) {
    if (host == nullptr || host->window == nil || host->surface_layer == nil) return false;
    NSScreen* screen = ResolveScreen(host->display_id);
    if (screen == nil || ScreenDisplayID(screen) != host->display_id) return false;
    if (! AppKitRectMatches(host->window.frame, screen.frame)) return false;
    NSView* content_view = host->window.contentView;
    if (content_view == nil) return false;
    const NSRect expected_bounds = NSMakeRect(
        0.0, 0.0, NSWidth(screen.frame), NSHeight(screen.frame));
    if (! AppKitRectMatches(content_view.bounds, expected_bounds) ||
        ! AppKitRectMatches(host->surface_layer.frame, content_view.bounds) ||
        ! NearlyEqual(host->surface_layer.contentsScale, SurfaceScale(host, screen))) {
        return false;
    }
    const CGSize expected_drawable = SurfaceSize(host, screen);
    if (! SizeMatches(host->surface_layer.drawableSize, expected_drawable)) return false;
    CGRect window_bounds = CGRectZero;
    bool onscreen = false;
    double alpha = 0.0;
    if (! WindowServerState(host->window, window_bounds, onscreen, alpha) ||
        ! CoreGraphicsRectMatches(window_bounds, CGDisplayBounds(host->display_id))) {
        return false;
    }
    if (activated && (! onscreen || alpha < 0.999 || host->window.alphaValue < 0.999 ||
                      ! host->window.opaque || ! host->surface_layer.opaque)) {
        return false;
    }
    return true;
}

bool ValidateHidden(MacDesktopHost* host) {
    if (host == nullptr || host->window == nil) return true;
    if (host->window.isVisible || host->window.alphaValue > 0.001) return false;
    CGRect window_bounds = CGRectZero;
    bool onscreen = false;
    double alpha = 0.0;
    // Once WindowServer drops the entry entirely, the window is necessarily no
    // longer composited. If it still has an entry, require both visibility and
    // alpha to have settled before acknowledging the handoff.
    if (! WindowServerState(host->window, window_bounds, onscreen, alpha)) return true;
    return ! onscreen && alpha <= 0.001;
}

void ConfirmDeactivated(SRHostRef* ref, int attempts_left) {
    auto* host = ref != nil ? static_cast<MacDesktopHost*>(ref.hostPtr) : nullptr;
    if (host == nullptr || ! host->deactivation_requested.load()) return;
    if (ValidateHidden(host)) {
        if (! host->deactivation_confirmed.exchange(true) &&
            host->callbacks.deactivated != nullptr) {
            host->callbacks.deactivated(host->callbacks.userdata);
        }
        return;
    }
    if (attempts_left <= 0) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{
      ConfirmDeactivated(ref, attempts_left - 1);
    });
}

void ConfirmActivationFailed(SRHostRef* ref, int attempts_left) {
    auto* host = ref != nil ? static_cast<MacDesktopHost*>(ref.hostPtr) : nullptr;
    if (host == nullptr || ! host->activation_failure_pending.load()) return;
    if (ValidateHidden(host)) {
        host->activation_failure_pending.store(false);
        if (! host->activation_failure_reported.exchange(true) &&
            host->callbacks.activation_failed != nullptr) {
            host->callbacks.activation_failed(host->callbacks.userdata);
        }
        return;
    }
    if (attempts_left <= 0) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{
      ConfirmActivationFailed(ref, attempts_left - 1);
    });
}

void BeginActivationFailure(SRHostRef* ref) {
    auto* host = ref != nil ? static_cast<MacDesktopHost*>(ref.hostPtr) : nullptr;
    if (host == nullptr || host->window == nil ||
        host->activation_failure_pending.exchange(true)) return;
    host->activation_requested.store(false);
    host->activation_confirmed.store(false);
    host->window.alphaValue = 0.0;
    [host->window orderOut:nil];
    [CATransaction flush];
    ConfirmActivationFailed(ref, 200);
}

void ReportVisibleWindow(MacDesktopHost* host) {
    if (host->activation_confirmed.exchange(true)) return;
    auto callback = host->playback_deferred ? host->callbacks.presented : host->callbacks.activated;
    if (callback != nullptr) {
        callback(static_cast<std::uint32_t>(host->window.windowNumber), host->callbacks.userdata);
    }
}

void ConfirmActivated(SRHostRef* ref, int attempts_left) {
    auto* host = ref != nil ? static_cast<MacDesktopHost*>(ref.hostPtr) : nullptr;
    if (host == nullptr || ! host->activation_requested.load() ||
        host->activation_confirmed.load()) return;
    // WindowServer can lag AppKit during a display change. Retry while still hidden.
    if (host->window.alphaValue == 0 && ValidateGeometry(host, false)) {
        host->window.alphaValue = 1.0;
        [CATransaction flush];
    }
    if (host->window.alphaValue > 0 && ValidateGeometry(host, true)) {
        ReportVisibleWindow(host);
        return;
    }
    if (attempts_left <= 0) {
        BeginActivationFailure(ref);
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{
      ConfirmActivated(ref, attempts_left - 1);
    });
}

void FramePresented(SRHostRef* ref) {
    auto* host = ref != nil ? static_cast<MacDesktopHost*>(ref.hostPtr) : nullptr;
    if (host == nullptr) return;
    if (!NormalizeGeometry(host)) {
        if (!host->activation_confirmed.load()) BeginActivationFailure(ref);
        return;
    }
    if (! host->first_frame_presented.exchange(true) &&
        host->callbacks.first_frame_presented != nullptr) {
        host->callbacks.first_frame_presented(static_cast<std::uint32_t>(host->window.windowNumber),
                                             host->callbacks.userdata);
    }
    if (host->activation_requested.load() && host->activation_frame_pending.exchange(false)) {
        ConfirmActivated(ref, 200);
    }
}

void ScheduleFramePresented(SRHostRef* ref) {
    if (ref == nil) return;
    dispatch_async(dispatch_get_main_queue(), ^{
      FramePresented(ref);
    });
}

bool application_stopping = false;
std::mutex desktop_mutex;
std::condition_variable desktop_changed;
bool desktop_finished = false;
void StopApplicationOnMainThread();

void EmitMouseEnter(MacDesktopHost* host, bool entered) {
    if (host == nullptr) return;
    if (host->sent_enter && host->mouse_inside == entered) return;
    host->sent_enter   = true;
    host->mouse_inside = entered;
    if (!entered) host->last_mouse = NSMakePoint(NAN, NAN);
    if (host->callbacks.mouse_enter != nullptr) {
        host->callbacks.mouse_enter(entered ? 1 : 0, host->callbacks.userdata);
    }
}

void PollInput(MacDesktopHost* host) {
    if (host == nullptr || host->window == nil) return;

    const NSPoint mouse = NSEvent.mouseLocation;
    const NSUInteger buttons = NSEvent.pressedMouseButtons;
    if (NSEqualPoints(mouse, host->last_mouse) && buttons == host->last_buttons) return;

    NSScreen* screen = ResolveScreen(host->display_id);
    if (screen == nil) {
        [host->window orderOut:nil];
        if (host->callbacks.closed) host->callbacks.closed(host->callbacks.userdata);
        else StopApplicationOnMainThread();
        return;
    }

    if (! host->activation_confirmed.load() || host->playback_deferred) {
        EmitMouseEnter(host, false);
        host->last_buttons = 0;
        return;
    }

    const NSRect frame = screen.frame;
    if (!AppKitRectMatches(host->window.frame, frame) ||
        !NearlyEqual(host->surface_layer.contentsScale, SurfaceScale(host, screen)))
        NormalizeGeometry(host);

    const bool    inside =
        NSWidth(frame) > 0.0 && NSHeight(frame) > 0.0 && NSPointInRect(mouse, frame);
    EmitMouseEnter(host, inside);

    if (inside && !NSEqualPoints(mouse, host->last_mouse) && host->callbacks.mouse_move != nullptr) {
        const double x = Clamp01((mouse.x - NSMinX(frame)) / NSWidth(frame));
        const double y = Clamp01(1.0 - ((mouse.y - NSMinY(frame)) / NSHeight(frame)));
        host->callbacks.mouse_move(x, y, host->callbacks.userdata);
    }

    host->last_mouse = mouse;
    for (int button = 0; button < 3; ++button) {
        const NSUInteger mask    = static_cast<NSUInteger>(1u << button);
        const bool       was_down = (host->last_buttons & mask) != 0;
        const bool       is_down  = (buttons & mask) != 0;
        if (was_down == is_down) continue;
        if (host->callbacks.mouse_button != nullptr) {
            host->callbacks.mouse_button(button, is_down ? 1 : 0, host->callbacks.userdata);
        }
    }
    host->last_buttons = buttons;
}

void StopApplicationOnMainThread() {
    dispatch_async(dispatch_get_main_queue(), ^{
      application_stopping = true;
      [NSApp postEvent:[NSEvent otherEventWithType:NSEventTypeApplicationDefined
                            location:NSZeroPoint modifierFlags:0 timestamp:0 windowNumber:0
                             context:nil subtype:0 data1:0 data2:0] atStart:YES];
    });
}

} // namespace

extern "C" bool lumen_tick_due(double now, double period, double tick, double* next);
struct DisplayClock {
    int64_t rate;
    bool share_input;
    bool timed_present;
};
extern "C" DisplayClock lumen_display_clock(std::uint16_t fps, int64_t hz, double input, bool scripted);
static void SyncDisplayClock(MacDesktopHost* host);

@implementation SRHostRef
- (void)tick:(CADisplayLink*)link {
    auto* host = static_cast<MacDesktopHost*>(self.hostPtr);
    if (!host || !fps) return;
    const double interval = 1.0 / fps;
    const double now = link.targetTimestamp;
    const double tick = now - link.timestamp;
    const bool draw = lumen_tick_due(now, interval, tick, &deadline);
#ifdef LUMEN_SCENE_MEASURE
    if (draw) [(MeasuredMetalLayer*)host->surface_layer recordTick:now];
#endif
    if (host->poll_on_tick && !host->input_paused) {
        const bool poll = host->scripted || fps > 60
            ? lumen_tick_due(now, 1.0 / 60, tick, &input_deadline) : draw;
        if (poll) PollInput(host);
    }
    if (!draw) return;
    double step = now - previous;
    if (!previous || step <= 0 || step > 3 * interval) step = interval;
    if (host->callbacks.display_tick(step, timed_present ? now : 0.0, host->callbacks.userdata)) previous = now;
}
@end

// Only the stdin reader attaches or drops displays. Never join it behind an unserviced main queue.
bool SceneRendererMacDesktopPerform(const std::function<void()>& action) {
    if (NSThread.isMainThread) {
        action();
        return true;
    }
    std::unique_lock lock(desktop_mutex);
    if (desktop_finished) return false;
    bool done = false;
    auto* completed = &done;
    dispatch_async(dispatch_get_main_queue(), ^{
        std::lock_guard guard(desktop_mutex);
        if (desktop_finished) return;
        action();
        *completed = true;
        desktop_changed.notify_one();
    });
    desktop_changed.wait(lock, [&] { return desktop_finished || done; });
    return done;
}

extern "C" void* SceneRendererMacDesktopCreate(const SceneRendererMacDesktopConfig* config,
                                               SceneRendererMacDesktopCallbacks callbacks) {
    @autoreleasepool {
        NSApplication* app = NSApplication.sharedApplication;
        // Finish launching without a foreground request. Only the desktop panel needs UI.
        if (app.activationPolicy != NSApplicationActivationPolicyAccessory) {
            [app setActivationPolicy:NSApplicationActivationPolicyProhibited];
            [app finishLaunching];
            if (! [app setActivationPolicy:NSApplicationActivationPolicyAccessory]) return nullptr;
        }

        NSScreen* screen = nil;
        CGDirectDisplayID display_id = config != nullptr ? config->display_id : 0;
        if (display_id != 0) {
            screen = ResolveScreen(display_id);
        } else {
            NSArray<NSScreen*>* screens = NSScreen.screens;
            const std::uint32_t screen_index = config != nullptr ? config->screen_index : 0;
            if (screen_index < screens.count) screen = screens[screen_index];
            NSNumber* number = screen.deviceDescription[@"NSScreenNumber"];
            if (number != nil) display_id = number.unsignedIntValue;
        }
        if (screen == nil || display_id == 0) return nullptr;

        auto* host     = new MacDesktopHost();
        host->callbacks = callbacks;
        host->display_id = display_id;
        host->panel_pixels = PanelPixels(display_id);

        NSString* title = @"SceneRenderer Wallpaper";
        if (config != nullptr && config->title != nullptr && config->title[0] != '\0') {
            title = [NSString stringWithUTF8String:config->title];
        }

        // With an explicit screen, AppKit adds the screen origin to the content rect.
        const NSRect content_rect = { NSZeroPoint, screen.frame.size };
        SceneRendererWallpaperWindow* window =
            [[SceneRendererWallpaperWindow alloc] initWithContentRect:content_rect
                                                             styleMask:(NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel)
                                                               backing:NSBackingStoreBuffered
                                                                 defer:NO
                                                                screen:screen];
        window.hidesOnDeactivate     = NO;
        window.floatingPanel         = NO;
        window.animationBehavior     = NSWindowAnimationBehaviorNone;
        window.title                 = title;
        window.level                 = CGWindowLevelForKey(kCGDesktopIconWindowLevelKey) - 1;
        window.collectionBehavior    = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                    NSWindowCollectionBehaviorStationary |
                                    NSWindowCollectionBehaviorIgnoresCycle;
        const bool diagnostic = std::getenv("SCENERENDERER_DIAGNOSTICS_DIR") != nullptr;
        if (diagnostic) window.level = NSNormalWindowLevel + 1;
        const bool deferred_show     = config != nullptr && config->deferred_show;
        host->activation_confirmed.store(! deferred_show);
        window.opaque                = deferred_show ? NO : YES;
        window.backgroundColor       = deferred_show ? NSColor.clearColor : NSColor.blackColor;
        window.alphaValue            = deferred_show ? 0.0 : 1.0;
        window.hasShadow             = NO;
        window.ignoresMouseEvents    = YES;
        window.releasedWhenClosed    = NO;
        window.canHide               = NO;
        window.acceptsMouseMovedEvents = NO;
        window.restorable            = NO;

        host->window = window;
        [window orderFrontRegardless];

        NSView* content_view = window.contentView;
        content_view.wantsLayer = YES;
        CAMetalLayer* surface_layer = [MeasuredMetalLayer layer];
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        surface_layer.device = device;
        [device release];
        surface_layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
        // 60 Hz displays never use timed presentation, so double buffering saves a full drawable.
        if (screen.maximumFramesPerSecond > 0 && screen.maximumFramesPerSecond < 120) {
            surface_layer.maximumDrawableCount = 2;
        }
        surface_layer.framebufferOnly = YES;
        surface_layer.opaque = deferred_show ? NO : YES;
        surface_layer.contentsScale = SurfaceScale(host, screen);
        surface_layer.frame = content_view.bounds;
        surface_layer.drawableSize = SurfaceSize(host, screen);
        content_view.layer = surface_layer;
        host->surface_layer = surface_layer;
        if (surface_layer.device == nil) {
            [window close];
            [window release];
            delete host;
            return nullptr;
        }

        const std::uint32_t hz =
            config != nullptr && config->input_hz > 0 ? config->input_hz : 60u;
        const NSTimeInterval interval = 1.0 / static_cast<NSTimeInterval>(std::min(hz, 240u));

        // Use SRHostRef as a weak-like indirection: the block captures the ObjC
        // object (retained), but hostPtr is set to nullptr before the C++ host
        // is freed. This prevents use-after-free from NSTimer callbacks that
        // fire during or after teardown.
        host->hostRef = [[SRHostRef alloc] init];
        host->hostRef.hostPtr = host;
        if (callbacks.display_tick) {
            host->link = [[screen displayLinkWithTarget:host->hostRef selector:@selector(tick:)] retain];
            host->link.paused = YES;
            [host->link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
        }
        SRHostRef* ref = host->hostRef;
        host->input_timer = [NSTimer timerWithTimeInterval:interval
                                                   repeats:YES
                                                     block:^(NSTimer*) {
                                                       MacDesktopHost* h = static_cast<MacDesktopHost*>(ref.hostPtr);
                                                       @autoreleasepool { if (h != nullptr) PollInput(h); }
                                                     }];
        host->input_timer.tolerance = interval * 0.1;
        [NSRunLoop.mainRunLoop addTimer:host->input_timer forMode:NSRunLoopCommonModes];
        host->geometry_observer = [[NSNotificationCenter.defaultCenter
            addObserverForName:NSApplicationDidChangeScreenParametersNotification
                        object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification*) {
                auto* current = static_cast<MacDesktopHost*>(ref.hostPtr);
                if (current != nullptr) {
                    current->last_mouse = NSMakePoint(NAN, NAN);
                    current->panel_pixels = PanelPixels(current->display_id);
                    SyncDisplayClock(current);
                    NormalizeGeometry(current);
                    if (current->callbacks.redraw_requested)
                        current->callbacks.redraw_requested(current->callbacks.userdata);
                }
            }] retain];
        PollInput(host);
        return host;
    }
}

extern "C" void SceneRendererMacDesktopDestroy(void* handle) {
    auto* host = static_cast<MacDesktopHost*>(handle);
    if (host == nullptr) return;

    // Nil out the ObjC wrapper BEFORE freeing the host so any in-flight async
    // blocks (PollInput timer, SchedulePresent dispatch) see nullptr and
    // short-circuit, preventing use-after-free.
    if (host->hostRef != nil) {
        host->hostRef.hostPtr = nullptr;
    }
    {
        std::scoped_lock lock(host->present_mutex);
        ReleasePresenter(host);
    }

    auto cleanup = ^{
      if (host->geometry_observer != nil) {
          [NSNotificationCenter.defaultCenter removeObserver:host->geometry_observer];
          [host->geometry_observer release];
          host->geometry_observer = nil;
      }
      if (host->link != nil) {
          [host->link invalidate];
          [host->link release];
          host->link = nil;
      }
      [host->hostRef release];
      if (host->input_timer != nil) {
          [host->input_timer invalidate];
          host->input_timer = nil;
      }
      host->surface_layer = nil;
      if (host->window != nil) {
          host->window.alphaValue = 0.0;
          [host->window orderOut:nil];
          [host->window close];
          [CATransaction flush];
          [host->window release];
          host->window = nil;
      }
    };
    if (NSThread.isMainThread) {
        cleanup();
    } else {
        dispatch_sync(dispatch_get_main_queue(), cleanup);
    }
    delete host;
}

extern "C" int SceneRendererMacDesktopRun(void* handle) {
    auto* host = static_cast<MacDesktopHost*>(handle);
    if (host == nullptr) return 0;
    @autoreleasepool {
        // Deliver AppKit screen changes without asking to activate the desktop helper.
        while (!application_stopping) {
            @autoreleasepool {
                NSEvent* event = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:NSDate.distantFuture
                                                       inMode:NSDefaultRunLoopMode dequeue:YES];
                if (event && !application_stopping) [NSApp sendEvent:event];
            }
        }
        std::lock_guard lock(desktop_mutex);
        desktop_finished = true;
        desktop_changed.notify_all();
        return 1;
    }
}

extern "C" void SceneRendererMacDesktopStop(void*) { StopApplicationOnMainThread(); }

extern "C" bool SceneRendererMacDesktopHasDisplayClock(void* handle) {
    return static_cast<MacDesktopHost*>(handle)->link != nil;
}

static void SyncDisplayClock(MacDesktopHost* host) {
    if (host == nullptr || host->link == nil) return;
    auto* ref = host->hostRef;
    const NSInteger hz = ResolveScreen(host->display_id).maximumFramesPerSecond;
    const auto clock = lumen_display_clock(ref->fps, hz > 0 ? hz : 60,
                                           host->input_timer.timeInterval, host->scripted);
    ref->timed_present = clock.timed_present;
    ref->input_deadline = ref->previous = ref->deadline = 0;
    if (clock.rate)
        host->link.preferredFrameRateRange = CAFrameRateRangeMake(clock.rate, clock.rate, clock.rate);
    host->link.paused = !clock.rate;
    const bool pause_timer = host->input_paused || clock.rate == 0 || clock.share_input;
    host->poll_on_tick = clock.share_input;
    host->input_timer.fireDate = pause_timer ? NSDate.distantFuture : NSDate.date;
}

extern "C" void SceneRendererMacDesktopSetScripted(void* handle, bool scripted) {
    SRHostRef* ref = static_cast<MacDesktopHost*>(handle)->hostRef;
    dispatch_async(dispatch_get_main_queue(), ^{
        auto* host = static_cast<MacDesktopHost*>(ref.hostPtr);
        if (!host || host->scripted == scripted) return;
        host->scripted = scripted;
        SyncDisplayClock(host);
    });
}

extern "C" void SceneRendererMacDesktopSetDisplayRate(void* handle, std::uint16_t fps) {
    SRHostRef* ref = static_cast<MacDesktopHost*>(handle)->hostRef;
    dispatch_async(dispatch_get_main_queue(), ^{
        auto* host = static_cast<MacDesktopHost*>(ref.hostPtr);
        if (!host) return;
        if (ref->fps == fps) return;
        ref->fps = fps;
        SyncDisplayClock(host);
    });
}

extern "C" void SceneRendererMacDesktopSetPaused(void* handle, bool paused) {
    auto* host = static_cast<MacDesktopHost*>(handle);
    if (host == nullptr || host->hostRef == nil) return;
    SRHostRef* ref = host->hostRef;
    dispatch_async(dispatch_get_main_queue(), ^{
        auto* current = static_cast<MacDesktopHost*>(ref.hostPtr);
        if (current == nullptr || current->input_timer == nil) return;
        if (!paused) current->last_mouse = NSMakePoint(NAN, NAN);
        current->input_paused = paused;
        const bool stopped = current->link != nil && current->link.paused && current->hostRef->fps == 0;
        current->input_timer.fireDate =
            paused || stopped || current->poll_on_tick ? NSDate.distantFuture : NSDate.date;
    });
}

extern "C" void SceneRendererMacDesktopWake(void* handle) {
    auto* host = static_cast<MacDesktopHost*>(handle);
    if (host == nullptr || host->hostRef == nil) return;
    // Geometry changes and activation have their own AppKit notifications.
    if (host->metal_presenter_enabled.load()) return;
    if (host->first_frame_presented.load() &&
        (!host->activation_requested.load() || host->activation_confirmed.load())) return;
    ScheduleFramePresented(host->hostRef);
}

extern "C" void SceneRendererMacDesktopActivate(void* handle, bool defer_playback) {
    auto* host = static_cast<MacDesktopHost*>(handle);
    if (host == nullptr) return;
    auto activate = ^{
      if (host->window == nil) return;
      if (! NormalizeGeometry(host)) {
          BeginActivationFailure(host->hostRef);
          return;
      }
      host->deactivation_requested.store(false);
      host->deactivation_confirmed.store(false);
      host->activation_confirmed.store(false);
      host->last_mouse = NSMakePoint(NAN, NAN);
      host->activation_failure_pending.store(false);
      host->activation_failure_reported.store(false);
      host->activation_requested.store(true);
      host->activation_frame_pending.store(true);
      host->playback_deferred = defer_playback;
      host->window.backgroundColor = NSColor.blackColor;
      host->window.opaque          = YES;
      if (host->surface_layer != nil) host->surface_layer.opaque = YES;

      // A standby has been orderOut'ed, so geometry cannot be checked against
      // WindowServer until it is registered again. Re-register it at alpha 0,
      // validate the exact target-display bounds, and reveal only afterwards.
      // This keeps a stale or misplaced window from ever becoming visible.
      host->window.alphaValue = 0.0;
      [host->window orderFrontRegardless];
      [CATransaction flush];
      if (host->callbacks.redraw_requested)
          host->callbacks.redraw_requested(host->callbacks.userdata);
    };
    SceneRendererMacDesktopPerform([&] { activate(); });
}

extern "C" void SceneRendererMacDesktopCommitActivation(void* handle) {
    auto* host = static_cast<MacDesktopHost*>(handle);
    if (host == nullptr) return;
    auto commit = ^{
      if (! host->activation_confirmed.load() || ! host->playback_deferred) return;
      if (! ValidateGeometry(host, true)) {
          BeginActivationFailure(host->hostRef);
          return;
      }
      host->playback_deferred = false;
      if (host->callbacks.activated != nullptr) {
          host->callbacks.activated(static_cast<std::uint32_t>(host->window.windowNumber),
                                    host->callbacks.userdata);
      }
    };
    SceneRendererMacDesktopPerform([&] { commit(); });
}

extern "C" void SceneRendererMacDesktopDeactivate(void* handle, bool keep_visible) {
    auto* host = static_cast<MacDesktopHost*>(handle);
    if (host == nullptr) return;
    auto deactivate = ^{
      if (host->window == nil) return;
      if (keep_visible) {
          host->playback_deferred = true;
          EmitMouseEnter(host, false);
          host->last_buttons = 0;
          return;
      }
      host->activation_requested.store(false);
      host->activation_confirmed.store(false);
      host->activation_failure_pending.store(false);
      host->deactivation_confirmed.store(false);
      host->deactivation_requested.store(true);
      host->window.alphaValue = 0.0;
      [host->window orderOut:nil];
      [CATransaction flush];
      ConfirmDeactivated(host->hostRef, 200);
    };
    SceneRendererMacDesktopPerform([&] { deactivate(); });
}

extern "C" bool SceneRendererMacDesktopPrepareMetalFX(void* handle) {
    auto* host = static_cast<MacDesktopHost*>(handle);
    if (host == nullptr || host->surface_layer == nil || host->surface_layer.device == nil)
        return false;
    std::scoped_lock lock(host->present_mutex);
    const bool ready = BuildPresenter(host, host->surface_layer.device) && host->metalfx_supported;
    if (! ready) {
        host->metal_presenter_enabled.store(false);
        host->surface_layer.framebufferOnly = YES;
        ReleasePresenter(host);
        return false;
    }
    host->surface_layer.framebufferOnly = NO;
    host->metal_presenter_enabled.store(true);
    if (ready) {
        NSLog(@"SceneRenderer MetalFX presenter prepared on %@, supported=%@",
              host->surface_layer.device.name,
              host->metalfx_supported ? @"YES" : @"NO");
    }
    return ready;
}

extern "C" void SceneRendererMacDesktopPresentMetalFrame(
    void* handle, void* texture, void* command_queue, std::uint32_t source_width,
    std::uint32_t source_height) {
    auto* host = static_cast<MacDesktopHost*>(handle);
    if (host == nullptr || texture == nullptr || ! host->metal_presenter_enabled.load()) return;

    @autoreleasepool {
        std::scoped_lock lock(host->present_mutex);
        if (! host->metal_presenter_enabled.load() || host->surface_layer == nil) return;

        id<MTLTexture> source = (__bridge id<MTLTexture>)texture;
        SetPresenterDevice(host, source.device);
        if (source == nil || ! BuildPresenter(host, source.device)) return;
        id<CAMetalDrawable> drawable = [host->surface_layer nextDrawable];
        if (drawable == nil || drawable.texture == nil) return;

        id<MTLCommandQueue> imported_queue =
            command_queue != nullptr ? (__bridge id<MTLCommandQueue>)command_queue : nil;
        const bool shared_queue = imported_queue != nil && imported_queue.device == source.device;
        id<MTLCommandQueue> queue = shared_queue ? imported_queue : host->fallback_queue;
        id<MTLCommandBuffer> command_buffer = [queue commandBuffer];
        if (command_buffer == nil) return;

        const NSUInteger content_width =
            std::min<NSUInteger>(source_width == 0 ? source.width : source_width, source.width);
        const NSUInteger content_height =
            std::min<NSUInteger>(source_height == 0 ? source.height : source_height, source.height);
        bool used_metalfx = false;
        bool used_direct_input = false;
        if (content_width > 0 && content_height > 0 &&
            drawable.texture.width >= content_width &&
            drawable.texture.height >= content_height &&
            EnsureSpatialScaler(host, source, drawable.texture)) {
            const MTLTextureUsage input_usage = host->spatial_scaler.colorTextureUsage;
            const MTLTextureUsage output_usage = host->spatial_scaler.outputTextureUsage;
            const bool source_is_valid_input =
                source.storageMode == MTLStorageModePrivate &&
                (source.usage & input_usage) == input_usage;
            id<MTLTexture> input =
                source_is_valid_input ? source : EnsureSpatialInput(host, source);
            const bool valid_input = input != nil && (input.usage & input_usage) == input_usage;
            id<MTLTexture> output = nil;
            if ((drawable.texture.usage & output_usage) == output_usage &&
                drawable.texture.storageMode == MTLStorageModePrivate) {
                output = drawable.texture;
            } else {
                output = EnsureSpatialOutput(host, drawable.texture);
            }
            if (valid_input && output != nil) {
                if (input != source) {
                    CopyTexture(command_buffer, source, input);
                } else {
                    used_direct_input = true;
                }
                host->spatial_scaler.inputContentWidth = content_width;
                host->spatial_scaler.inputContentHeight = content_height;
                host->spatial_scaler.colorTexture = input;
                host->spatial_scaler.outputTexture = output;
                [host->spatial_scaler encodeToCommandBuffer:command_buffer];
                host->spatial_scaler.colorTexture = nil;
                host->spatial_scaler.outputTexture = nil;
                if (output != drawable.texture) {
                    EncodeTexture(host, command_buffer, output, drawable.texture);
                }
                used_metalfx = true;
            }
        }
        if (! used_metalfx) {
            EncodeTexture(host, command_buffer, source, drawable.texture);
        }

        if (used_metalfx && ! host->logged_metalfx) {
            host->logged_metalfx = true;
            NSLog(@"SceneRenderer MetalFX Spatial active: %lux%lu -> %lux%lu, input=%@",
                  content_width, content_height, drawable.texture.width,
                  drawable.texture.height, used_direct_input ? @"direct" : @"copy");
        } else if (! used_metalfx && ! host->logged_linear) {
            host->logged_linear = true;
            NSLog(@"SceneRenderer MetalFX Spatial unavailable for this frame; using linear fallback");
        }

        CaptureDiagnosticPresentation(command_buffer, drawable.texture);
        if (! host->first_frame_presented.load() ||
            (host->activation_requested.load() && ! host->activation_confirmed.load())) {
            SRHostRef* ref = host->hostRef;
            [drawable addPresentedHandler:^(id<MTLDrawable>) {
              ScheduleFramePresented(ref);
            }];
        }
        [command_buffer presentDrawable:drawable];
        [command_buffer commit];
        if (! shared_queue) [command_buffer waitUntilCompleted];
    }
}

extern "C" void* SceneRendererMacDesktopMetalLayer(void* handle) {
    auto* host = static_cast<MacDesktopHost*>(handle);
    return host != nullptr && host->surface_layer != nil
               ? (__bridge void*)host->surface_layer
               : nullptr;
}

static std::atomic<double> sampleDeadline { 0 };
static constexpr double sampleLifetime = 3;

static void ObserveFrame(const void* buffer, const void* frame) {
    const auto now = CACurrentMediaTime();
    if (now >= sampleDeadline.load(std::memory_order_relaxed)) return;
    id<CAMetalDrawable> drawable = (__bridge id<CAMetalDrawable>)frame;
    SRFrameSample* sample = objc_getAssociatedObject(drawable.layer, &sampleDeadline);
    if (!sample || now - sample->start.load(std::memory_order_relaxed) >= sampleLifetime) return;
    id<MTLCommandBuffer> command = (__bridge id<MTLCommandBuffer>)buffer;
    [command addCompletedHandler:^(id<MTLCommandBuffer> done) {
        const double start = done.GPUStartTime;
        const double elapsed = done.GPUEndTime - start;
        if (done.status == MTLCommandBufferStatusCompleted && start > 0 && elapsed > 0 && std::isfinite(elapsed)) {
            @synchronized(sample) {
                sample->gpuTime += elapsed;
                ++sample->completed;
            }
        }
    }];
    [drawable addPresentedHandler:^(id<MTLDrawable> shown) {
        if (shown.presentedTime > 0) {
            @synchronized(sample) { ++sample->presented; }
        }
    }];
}

extern "C" bool SceneRendererMacDesktopTiming(void* handle, double* fps, double* gpu_ms) {
    auto* host = static_cast<MacDesktopHost*>(handle);
    if (!host || !host->surface_layer || !fps || !gpu_ms) return false;
    @autoreleasepool {
        SRFrameSample* sample = objc_getAssociatedObject(host->surface_layer, &sampleDeadline);
        if (!sample) {
            sample = [[[SRFrameSample alloc] init] autorelease];
            objc_setAssociatedObject(host->surface_layer, &sampleDeadline, sample, OBJC_ASSOCIATION_RETAIN);
        }
        const auto now = CACurrentMediaTime();
        sampleDeadline.store(now + sampleLifetime, std::memory_order_relaxed);
        lumen_metal_observe(ObserveFrame);
        @synchronized(sample) {
            const double elapsed = now - sample->start.exchange(now, std::memory_order_relaxed);
            const bool valid = elapsed >= 0.25 && elapsed < sampleLifetime && sample->completed;
            if (valid) {
                *fps = sample->presented / elapsed;
                *gpu_ms = 1000 * sample->gpuTime / sample->completed;
            }
            sample->presented = sample->completed = 0;
            sample->gpuTime = 0;
            return valid;
        }
    }
}

extern "C" std::uint32_t SceneRendererMacDesktopPixelWidth(void* handle) {
    auto* host = static_cast<MacDesktopHost*>(handle);
    if (host == nullptr || host->window == nil) return 0;
    return static_cast<std::uint32_t>(std::lround(host->surface_layer.drawableSize.width));
}

extern "C" std::uint32_t SceneRendererMacDesktopPixelHeight(void* handle) {
    auto* host = static_cast<MacDesktopHost*>(handle);
    if (host == nullptr || host->window == nil) return 0;
    return static_cast<std::uint32_t>(std::lround(host->surface_layer.drawableSize.height));
}

extern "C" std::uint32_t SceneRendererMacDesktopMaxFPS(void* handle) {
    auto* host = static_cast<MacDesktopHost*>(handle);
    if (host == nullptr) return 60;
    NSScreen* screen = ResolveScreen(host->display_id);
    const NSInteger hz = screen != nil ? screen.maximumFramesPerSecond : 60;
    return hz > 0 ? static_cast<std::uint32_t>(hz) : 60u;
}
