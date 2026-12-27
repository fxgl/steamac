#import <AppKit/AppKit.h>
#import <MetalFX/MetalFX.h>
#import <VideoToolbox/VideoToolbox.h>
#import <objc/runtime.h>
#import "wmtr_framegen.h"
#include <stdatomic.h>

// Work on captured DXMT SDR drawables. VideoToolbox's low-latency processor accepts
// video-range NV12. Both conversions stay on the GPU, including scaling to its input limit.
static NSString *const frameShaders = @
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "kernel void toNV12(texture2d<float> src [[texture(0)]], texture2d<float, access::write> y [[texture(1)]],"
    " texture2d<float, access::write> uv [[texture(2)]], uint2 p [[thread_position_in_grid]]) {"
    " if (p.x >= uv.get_width() || p.y >= uv.get_height()) return;"
    " constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);"
    " float2 size = float2(y.get_width(), y.get_height()); float3 sum = 0;"
    " for (uint j=0; j<2; ++j) for (uint i=0; i<2; ++i) { uint2 q = p*2+uint2(i,j);"
    "  float3 rgb = src.sample(s,(float2(q)+0.5)/size).rgb; sum += rgb;"
    "  float l = dot(rgb, float3(0.2126,0.7152,0.0722)); y.write(float4((16+219*l)/255), q);"
    " }"
    " float3 rgb = sum*0.25; float l = dot(rgb,float3(0.2126,0.7152,0.0722));"
    " uv.write(float4((128+224*(rgb.b-l)/1.8556)/255,(128+224*(rgb.r-l)/1.5748)/255,0,1),p);"
    "}\n"
    "struct Raster { float4 pos [[position]]; float2 uv; };"
    "vertex Raster fullscreen(uint i [[vertex_id]]) { float2 u=float2((i<<1)&2,i&2);"
    " return {float4(u*float2(2,-2)+float2(-1,1),0,1),u}; }\n"
    "fragment float4 fromNV12(Raster in [[stage_in]], texture2d<float> y [[texture(0)]],"
    " texture2d<float> uv [[texture(1)]]) {"
    " constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);"
    " float l=(255*y.sample(s,in.uv).r-16)/219; float2 c=(255*uv.sample(s,in.uv).rg-128)/224;"
    " return float4(saturate(float3(l+1.5748*c.y,l-0.187324*c.x-0.468124*c.y,l+1.8556*c.x)),1);"
    "}";

unsigned wmtr_framegen_factor(unsigned requested, double inputInterval, double refreshHz) {
    if (!isfinite(inputInterval) || !isfinite(refreshHz) || inputInterval <= 0 ||
        inputInterval > 0.125 || refreshHz <= 0) return 1;
    // Allow a small timing margin at exact multiples (60 fps on a 120 Hz display).
    double available = inputInterval * refreshHz * 1.04;
    for (unsigned factor = 8; factor >= 2; factor /= 2)
        if (factor <= requested && factor <= available) return factor;
    return 1;
}

void wmtr_framegen_trace(id<MTLDrawable> drawable, double duration, BOOL generated) {
    static BOOL enabled;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ enabled = getenv("WMTR_PRESENT_TRACE") != NULL; });
    if (!enabled || ![drawable respondsToSelector:@selector(addPresentedHandler:)]) return;
    double submitted = CACurrentMediaTime();
    [drawable addPresentedHandler:^(id<MTLDrawable> shown) {
        double time = shown.presentedTime;
        fprintf(stderr, "wmtr: present timing: drawable=%llu submitted=%.9f presented=%.9f latency_ms=%.3f minimum_ms=%.3f generated=%d\n",
            (unsigned long long)shown.drawableID, submitted, time, time > 0 ? (time-submitted)*1000 : -1,
            duration*1000, generated);
    }];
}

static id<MTLTexture> texture(id<MTLDevice> device, MTLPixelFormat format, NSUInteger width,
                             NSUInteger height, MTLTextureUsage usage) {
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
        width:width height:height mipmapped:NO];
    desc.storageMode = MTLStorageModePrivate;
    desc.usage = usage;
    return [device newTextureWithDescriptor:desc];
}

static BOOL copyTexture(id<MTLCommandBuffer> buffer, id<MTLTexture> source, id<MTLTexture> target) {
    if (!buffer || !source || !target || source.width != target.width || source.height != target.height ||
        source.pixelFormat != target.pixelFormat) return NO;
    id<MTLBlitCommandEncoder> blit = [buffer blitCommandEncoder];
    if (!blit) return NO;
    [blit copyFromTexture:source toTexture:target];
    [blit endEncoding];
    return YES;
}

API_AVAILABLE(macos(26.0))
@interface WMTRFrameGeneration : NSObject {
@public
    atomic_bool busy;
    atomic_uint revision;
@private
    unsigned requested;
    atomic_uint refreshHz;
    id screenObserver, modeObserver;
    dispatch_queue_t worker;
    id<MTLCommandQueue> queue;
    id<MTLCommandBuffer> lastDisplayBuffer;
    id<MTLTexture> snapshots[2];
    unsigned snapshotIndex;
    id<MTLTexture> previous;
    double previousTime, inputInterval;
    unsigned previousRevision;

    id<MTLFXFrameInterpolator> interpolator;
    id<MTLTexture> depth, motion, midpoint;
    unsigned metalFXFrames;

    VTFrameProcessor *processor;
    VTLowLatencyFrameInterpolationConfiguration *configuration;
    id<MTLComputePipelineState> encodeNV12;
    id<MTLRenderPipelineState> decodeNV12;
    CVPixelBufferRef videoInputs[2], videoOutputs[7];
    NSUInteger failedVideoWidth, failedVideoHeight;
}
- (instancetype)initWithDevice:(id<MTLDevice>)device multiplier:(unsigned)mode window:(NSWindow *)window;
- (id<MTLTexture>)snapshotForTexture:(id<MTLTexture>)source;
- (void)finishCapture:(id<MTLCommandBuffer>)buffer source:(id<MTLTexture>)source layer:(CAMetalLayer *)layer
                  time:(double)time duration:(double)duration revision:(unsigned)ticket;
@end

@implementation WMTRFrameGeneration

- (instancetype)initWithDevice:(id<MTLDevice>)device multiplier:(unsigned)mode window:(NSWindow *)window {
    if ((self = [super init])) {
        requested = mode;
        worker = dispatch_queue_create("wmtr.frame-generation", dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
        queue = [device newCommandQueue];
        queue.label = @"SteamAC frame generation and presentation";
        atomic_init(&busy, false);
        atomic_init(&revision, 0);
        atomic_init(&refreshHz, 0);
        if (!queue) return nil;
        [self updateRefresh:window.screen];
        __weak WMTRFrameGeneration *weakSelf = self;
        __weak NSWindow *weakWindow = window;
        void (^screenChanged)(NSNotification *) = ^(NSNotification *note) {
            [weakSelf updateRefresh:weakWindow.screen];
        };
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        screenObserver = [center addObserverForName:NSWindowDidChangeScreenNotification object:window
            queue:NSOperationQueue.mainQueue usingBlock:screenChanged];
        modeObserver = [center addObserverForName:NSApplicationDidChangeScreenParametersNotification object:nil
            queue:NSOperationQueue.mainQueue usingBlock:screenChanged];
    }
    return self;
}

- (void)updateRefresh:(NSScreen *)screen {
    unsigned hz = screen.maximumFramesPerSecond > 0 ? (unsigned)screen.maximumFramesPerSecond : 60;
    if (atomic_exchange(&refreshHz, hz) != hz) atomic_fetch_add(&revision, 1);
}

- (id<MTLTexture>)snapshotForTexture:(id<MTLTexture>)source {
    id<MTLTexture> current = snapshots[snapshotIndex];
    if (!current || current.width != source.width || current.height != source.height) {
        current = texture(queue.device, source.pixelFormat, source.width, source.height, MTLTextureUsageShaderRead);
        snapshots[snapshotIndex] = current;
    }
    if (current) snapshotIndex ^= 1;
    return current;
}

- (void)clearVideo {
    [processor endSession];
    processor = nil;
    configuration = nil;
    for (NSUInteger i = 0; i < 2; ++i) if (videoInputs[i]) {
        CVPixelBufferRelease(videoInputs[i]);
        videoInputs[i] = NULL;
    }
    for (NSUInteger i = 0; i < 7; ++i) if (videoOutputs[i]) {
        CVPixelBufferRelease(videoOutputs[i]);
        videoOutputs[i] = NULL;
    }
}

- (void)dealloc {
    if (screenObserver) [NSNotificationCenter.defaultCenter removeObserver:screenObserver];
    if (modeObserver) [NSNotificationCenter.defaultCenter removeObserver:modeObserver];
    [self clearVideo];
}

- (BOOL)prepareMetalFX:(id<MTLTexture>)current buffer:(id<MTLCommandBuffer>)buffer {
    if (interpolator && midpoint.width == current.width && midpoint.height == current.height) return YES;
    interpolator = nil;
    metalFXFrames = 0;
    if (![MTLFXFrameInterpolatorDescriptor supportsDevice:queue.device]) return NO;
    MTLFXFrameInterpolatorDescriptor *d = [MTLFXFrameInterpolatorDescriptor new];
    d.inputWidth = d.inputHeight = 16;
    d.outputWidth = current.width;
    d.outputHeight = current.height;
    d.colorTextureFormat = d.outputTextureFormat = current.pixelFormat;
    d.depthTextureFormat = MTLPixelFormatR32Float;
    d.motionTextureFormat = MTLPixelFormatRG16Float;
    id<MTLFXFrameInterpolator> effect = [d newFrameInterpolatorWithDevice:queue.device];
    if (!effect || (current.usage & effect.colorTextureUsage) != effect.colorTextureUsage) return NO;
    depth = texture(queue.device, d.depthTextureFormat, 16, 16, effect.depthTextureUsage | MTLTextureUsageRenderTarget);
    motion = texture(queue.device, d.motionTextureFormat, 16, 16, effect.motionTextureUsage | MTLTextureUsageRenderTarget);
    midpoint = texture(queue.device, d.outputTextureFormat, d.outputWidth, d.outputHeight, effect.outputTextureUsage);
    if (!depth || !motion || !midpoint) return NO;
    // DXMT presents finished color. Use neutral depth and motion so the interpolator
    // can derive motion from the images. There is no guest depth or motion-vector feed.
    for (id<MTLTexture> input in @[depth, motion]) {
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = input;
        pass.colorAttachments[0].loadAction = MTLLoadActionClear;
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        pass.colorAttachments[0].clearColor = MTLClearColorMake(input == depth ? 1 : 0, 0, 0, 0);
        [[buffer renderCommandEncoderWithDescriptor:pass] endEncoding];
    }
    interpolator = effect;
    return YES;
}

- (BOOL)generateMidpoint:(id<MTLTexture>)current interval:(double)interval {
    id<MTLCommandBuffer> buffer = [queue commandBuffer];
    if (!buffer || ![self prepareMetalFX:current buffer:buffer]) return NO;
    interpolator.prevColorTexture = previous;
    interpolator.colorTexture = current;
    interpolator.depthTexture = depth;
    interpolator.motionTexture = motion;
    interpolator.motionVectorScaleX = interpolator.motionVectorScaleY = 0;
    interpolator.nearPlane = 0.1f;
    interpolator.farPlane = 1000;
    interpolator.fieldOfView = 60;
    interpolator.aspectRatio = (float)current.width / current.height;
    interpolator.deltaTime = (float)interval;
    interpolator.shouldResetHistory = metalFXFrames == 0;
    interpolator.outputTexture = midpoint;
    [interpolator encodeToCommandBuffer:buffer];
    [buffer commit];
    // The first two submissions after a reset can copy the real image. Let these warm up
    // without counting them as generated frames.
    return ++metalFXFrames > 2;
}

static CVPixelBufferRef videoBuffer(NSUInteger width, NSUInteger height, NSDictionary *requirements) {
    NSMutableDictionary *attributes = [requirements mutableCopy];
    attributes[(__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey] = @{};
    attributes[(__bridge NSString *)kCVPixelBufferMetalCompatibilityKey] = @YES;
    CVPixelBufferRef result = NULL;
    CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                        (__bridge CFDictionaryRef)attributes, &result);
    return result;
}

- (BOOL)prepareVideoWidth:(NSUInteger)width height:(NSUInteger)height {
    if (configuration && width == configuration.frameWidth && height == configuration.frameHeight) return YES;
    if (width == failedVideoWidth && height == failedVideoHeight) return NO;
    [self clearVideo];
    if (![VTLowLatencyFrameInterpolationConfiguration isSupported]) return NO;
    if (!encodeNV12 || !decodeNV12) {
        id<MTLLibrary> library = [queue.device newLibraryWithSource:frameShaders options:nil error:NULL];
        encodeNV12 = [queue.device newComputePipelineStateWithFunction:[library newFunctionWithName:@"toNV12"] error:NULL];
        MTLRenderPipelineDescriptor *desc = [MTLRenderPipelineDescriptor new];
        desc.vertexFunction = [library newFunctionWithName:@"fullscreen"];
        desc.fragmentFunction = [library newFunctionWithName:@"fromNV12"];
        desc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        if (desc.vertexFunction && desc.fragmentFunction)
            decodeNV12 = [queue.device newRenderPipelineStateWithDescriptor:desc error:NULL];
        if (!encodeNV12 || !decodeNV12) return NO;
    }

    configuration = [[VTLowLatencyFrameInterpolationConfiguration alloc] initWithFrameWidth:width frameHeight:height
        numberOfInterpolatedFrames:3];
    if (configuration) {
        processor = [VTFrameProcessor new];
        if ([processor startSessionWithConfiguration:configuration error:NULL]) {
            for (NSUInteger i = 0; i < 2; ++i)
                videoInputs[i] = videoBuffer(width, height, configuration.sourcePixelBufferAttributes);
            for (NSUInteger i = 0; i < 7; ++i)
                videoOutputs[i] = videoBuffer(width, height, configuration.destinationPixelBufferAttributes);
            BOOL usable = videoInputs[0] && videoInputs[1];
            for (NSUInteger i = 0; i < 7; ++i) usable = usable && videoOutputs[i];
            if (usable) return YES;
        }
    }
    [self clearVideo];
    failedVideoWidth = width;
    failedVideoHeight = height;
    return NO;
}

- (id<MTLTexture>)videoPlane:(NSUInteger)plane buffer:(CVPixelBufferRef)buffer usage:(MTLTextureUsage)usage {
    MTLTextureDescriptor *desc = [MTLTextureDescriptor
        texture2DDescriptorWithPixelFormat:(plane == 0 ? MTLPixelFormatR8Unorm : MTLPixelFormatRG8Unorm)
        width:CVPixelBufferGetWidthOfPlane(buffer, plane) height:CVPixelBufferGetHeightOfPlane(buffer, plane) mipmapped:NO];
    desc.storageMode = MTLStorageModeShared;
    desc.usage = usage;
    return [queue.device newTextureWithDescriptor:desc iosurface:CVPixelBufferGetIOSurface(buffer) plane:plane];
}

- (BOOL)generateVideo:(id<MTLTexture>)current factor:(unsigned)factor interval:(double)interval {
    double scale = fmin(1, 1920.0 / fmax(current.width, current.height));
    scale = fmin(scale, sqrt(2073600.0 / ((double)current.width * current.height)));
    NSUInteger width = (NSUInteger)(current.width * scale) & ~(NSUInteger)1;
    NSUInteger height = (NSUInteger)(current.height * scale) & ~(NSUInteger)1;
    if (width < 128 || height < 128 || ![self prepareVideoWidth:width height:height]) return NO;

    id<MTLCommandBuffer> convert = [queue commandBuffer];
    id<MTLComputeCommandEncoder> encoder = [convert computeCommandEncoder];
    if (!encoder) return NO;
    [encoder setComputePipelineState:encodeNV12];
    for (NSUInteger i = 0; i < 2; ++i) {
        id<MTLTexture> y = [self videoPlane:0 buffer:videoInputs[i] usage:MTLTextureUsageShaderWrite];
        id<MTLTexture> uv = [self videoPlane:1 buffer:videoInputs[i] usage:MTLTextureUsageShaderWrite];
        if (!y || !uv) {
            [encoder endEncoding];
            return NO;
        }
        [encoder setTexture:(i == 0 ? previous : current) atIndex:0];
        [encoder setTexture:y atIndex:1];
        [encoder setTexture:uv atIndex:2];
        [encoder dispatchThreads:MTLSizeMake(width / 2, height / 2, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    }
    [encoder endEncoding];
    [convert commit];
    [convert waitUntilCompleted];
    if (convert.status != MTLCommandBufferStatusCompleted) return NO;

    CMTime t = CMTimeMakeWithSeconds(previousTime, 600000);
    VTFrameProcessorFrame *prior = [[VTFrameProcessorFrame alloc] initWithBuffer:videoInputs[0] presentationTimeStamp:t];
    VTFrameProcessorFrame *source = [[VTFrameProcessorFrame alloc] initWithBuffer:videoInputs[1]
        presentationTimeStamp:CMTimeAdd(t, CMTimeMakeWithSeconds(interval, 600000))];
    if (!prior || !source) return NO;
    NSMutableArray *phases = [NSMutableArray arrayWithCapacity:factor - 1];
    NSMutableArray *outputs = [NSMutableArray arrayWithCapacity:factor - 1];
    for (unsigned i = 1; i < factor; ++i) {
        float phase = (float)i / factor;
        VTFrameProcessorFrame *output = [[VTFrameProcessorFrame alloc] initWithBuffer:videoOutputs[i-1]
            presentationTimeStamp:CMTimeAdd(t, CMTimeMakeWithSeconds(interval * phase, 600000))];
        if (!output) return NO;
        [phases addObject:@(phase)];
        [outputs addObject:output];
    }
    VTLowLatencyFrameInterpolationParameters *parameters = [[VTLowLatencyFrameInterpolationParameters alloc]
        initWithSourceFrame:source previousFrame:prior interpolationPhase:phases destinationFrames:outputs];
    return parameters && [processor processWithParameters:parameters error:NULL];
}

- (BOOL)present:(CAMetalLayer *)layer real:(id<MTLTexture>)real video:(CVPixelBufferRef)video
           time:(double)time duration:(double)duration generated:(BOOL)generated revision:(unsigned)ticket {
    if (layer.hidden || atomic_load(&revision) != ticket) return NO;
    id<CAMetalDrawable> drawable = [layer nextDrawable];
    if (!drawable || atomic_load(&revision) != ticket) return NO;
    id<MTLCommandBuffer> buffer = [queue commandBuffer];
    if (!buffer) return NO;
    if (video) {
        id<MTLTexture> y = [self videoPlane:0 buffer:video usage:MTLTextureUsageShaderRead];
        id<MTLTexture> uv = [self videoPlane:1 buffer:video usage:MTLTextureUsageShaderRead];
        if (!y || !uv || drawable.texture.pixelFormat != MTLPixelFormatBGRA8Unorm) return NO;
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = drawable.texture;
        pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> encoder = [buffer renderCommandEncoderWithDescriptor:pass];
        if (!encoder) return NO;
        [encoder setRenderPipelineState:decodeNV12];
        [encoder setFragmentTexture:y atIndex:0];
        [encoder setFragmentTexture:uv atIndex:1];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [encoder endEncoding];
    } else if (!copyTexture(buffer, real, drawable.texture)) {
        return NO;
    }
    // One real CAMetalDrawable per output. The Metal HUD and presented handlers observe
    // these as display presents. Guest frame accounting stays tied to the game's command buffer.
    wmtr_framegen_trace(drawable, duration, generated);
    if (time > 0) [buffer presentDrawable:drawable atTime:time];
    else if (duration > 0) [buffer presentDrawable:drawable afterMinimumDuration:duration];
    else [buffer presentDrawable:drawable];
    [buffer commit];
    lastDisplayBuffer = buffer;
    return YES;
}

- (void)finishCapture:(id<MTLCommandBuffer>)buffer source:(id<MTLTexture>)current layer:(CAMetalLayer *)layer
                  time:(double)time duration:(double)duration revision:(unsigned)ticket {
    [buffer addCompletedHandler:^(id<MTLCommandBuffer> finished) {
        dispatch_async(self->worker, ^{
            @autoreleasepool {
                self->lastDisplayBuffer = nil;
                if (finished.status == MTLCommandBufferStatusCompleted && atomic_load(&self->revision) == ticket)
                    [self showFrame:current layer:layer time:time duration:duration revision:ticket];
                // The next game capture is on a different Metal queue and can re-use a snapshot.
                [self->lastDisplayBuffer waitUntilCompleted];
                self->lastDisplayBuffer = nil;
                atomic_store_explicit(&self->busy, false, memory_order_release);
            }
        });
    }];
}

- (void)showFrame:(id<MTLTexture>)current layer:(CAMetalLayer *)layer time:(double)time
         duration:(double)duration revision:(unsigned)ticket {
    double interval = time - previousTime;
    BOOL continuous = previous && previousRevision == ticket && interval > 0 && interval <= 0.125 &&
        previous.width == current.width && previous.height == current.height;
    if (continuous)
        inputInterval = inputInterval > 0 ? 0.75 * inputInterval + 0.25 * interval : interval;
    else
        inputInterval = 0;
    double period = fmax(duration, inputInterval);
    double hz = atomic_load(&refreshHz);
    unsigned factor = continuous ? wmtr_framegen_factor(requested, period, hz) : 1u;
    double started = CACurrentMediaTime();
    BOOL usingVideo = factor > 2;
    if (usingVideo && ![self generateVideo:current factor:factor interval:interval]) {
        // The processor may reject a size or run out of resources after a mode switch.
        usingVideo = NO;
        factor = 2;
    }
    if (factor == 1) metalFXFrames = 0;

    // The midpoint comes from MetalFX in every active mode, so Apple's HUD can report
    // the actual use of the interpolator. VideoToolbox supplies the other phases.
    BOOL midpointReady = factor > 1 && [self generateMidpoint:current interval:interval];
    if (factor == 2 && !midpointReady) factor = 1;
    double step = factor > 1 ? fmax(period / factor, 1 / hz) : 0;
    double target = started + (factor > 1 ? step : 0);
    for (unsigned i = 1; i < factor; ++i, target += step) {
        if (atomic_load(&revision) != ticket) break;
        // Skip missed intermediate frames. Keep the real one so the input lag does not grow.
        if (CACurrentMediaTime() > target + step) continue;
        BOOL useVideo = usingVideo && !(i == factor / 2 && midpointReady);
        [self present:layer real:useVideo ? nil : midpoint video:useVideo ? videoOutputs[i-1] : NULL
                time:target duration:step generated:YES revision:ticket];
    }
    [self present:layer real:current video:NULL time:factor > 1 ? fmax(target, CACurrentMediaTime()) : 0
        duration:factor > 1 ? step : duration generated:NO revision:ticket];
    previous = current;
    previousTime = time;
    previousRevision = ticket;
}
@end

static char stateKey;

void wmtr_framegen_attach(CAMetalLayer *layer, NSWindow *window) {
    if (@available(macOS 26, *)) {
        const char *value = getenv("STEAMAC_FRAME_GENERATION");
        unsigned multiplier = value ? (unsigned)strtoul(value, NULL, 10) : 1;
        if (multiplier != 2 && multiplier != 4 && multiplier != 8) return;
        if (![MTLFXFrameInterpolatorDescriptor supportsDevice:layer.device]) return;
        WMTRFrameGeneration *state = [[WMTRFrameGeneration alloc] initWithDevice:layer.device
            multiplier:multiplier window:window];
        if (!state) return;
        layer.maximumDrawableCount = 3;
        objc_setAssociatedObject(layer, &stateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

BOOL wmtr_framegen_submit(id<MTLCommandBuffer> buffer, id<CAMetalDrawable> drawable, double duration, BOOL bypass) {
    if (@available(macOS 26, *)) {
        WMTRFrameGeneration *state = objc_getAssociatedObject(drawable.layer, &stateKey);
        if (!state || !buffer) return NO;
        id<MTLTexture> image = drawable.texture;
        if (bypass || drawable.layer.hidden || drawable.layer.wantsExtendedDynamicRangeContent ||
            image.framebufferOnly || image.pixelFormat != MTLPixelFormatBGRA8Unorm ||
            image.width < 128 || image.height < 128 || image.device != buffer.device ||
            atomic_exchange_explicit(&state->busy, true, memory_order_acquire)) {
            atomic_fetch_add(&state->revision, 1);
            return NO;
        }
        unsigned ticket = atomic_load(&state->revision);
        id<MTLTexture> snapshot = [state snapshotForTexture:image];
        if (!copyTexture(buffer, image, snapshot)) {
            atomic_fetch_add(&state->revision, 1);
            atomic_store_explicit(&state->busy, false, memory_order_release);
            return NO;
        }
        [state finishCapture:buffer source:snapshot layer:drawable.layer time:CACurrentMediaTime()
                    duration:duration revision:ticket];
        return YES;
    }
    return NO;
}
