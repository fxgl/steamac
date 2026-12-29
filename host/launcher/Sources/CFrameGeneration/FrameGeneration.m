#import <AppKit/AppKit.h>
#import <MetalFX/MetalFX.h>
#import <objc/runtime.h>
#import "CFrameGeneration.h"
#include <stdatomic.h>

BOOL fx_framegen_fits(double inputInterval, double refreshHz) {
    // Allow a small timing margin at the exact multiple (60 fps on a 120 Hz display).
    return isfinite(inputInterval) && isfinite(refreshHz) && inputInterval > 0 && inputInterval <= 0.125 &&
        inputInterval * refreshHz * 1.04 >= 2;
}

// SDR swap chains: 8 bits a channel, and 10 bits, Unreal Engine's default on D3D11.
static BOOL supportedFormat(MTLPixelFormat format) {
    return format == MTLPixelFormatBGRA8Unorm || format == MTLPixelFormatRGB10A2Unorm ||
        format == MTLPixelFormatBGR10A2Unorm;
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

// One frame on the game's GPU queue while the worker shows the one before it.
enum { MAX_IN_FLIGHT = 2 };

API_AVAILABLE(macos(26.0))
@interface FXFrameGenerator : NSObject <FXFramePresenting> {
@public
    NSInteger appID;
    atomic_bool detached;
    atomic_uint revision;
    NSUInteger ownDrawables; // the layer's count without generated frames
@private
    NSCondition *slots;
    unsigned inFlight; // captured frames the worker has not finished, guarded by slots
    double lastSubmit, submitInterval; // the executor's
    atomic_uint refreshHz;
    id screenObserver, modeObserver;
    dispatch_queue_t worker;
    id<MTLCommandQueue> queue;
    id<MTLCommandBuffer> lastDisplayBuffer;
    id<MTLTexture> snapshots[MAX_IN_FLIGHT + 1]; // and the previous frame
    unsigned snapshotIndex;
    id<MTLTexture> previous;
    double previousTime, lastShown;
    unsigned previousRevision;

    id<MTLFXFrameInterpolator> interpolator;
    id<MTLTexture> depth, motion, midpoint;
    unsigned metalFXFrames;
}
- (instancetype)initWithDevice:(id<MTLDevice>)device window:(NSWindow *)window;
- (void)waitForSlot;
- (BOOL)capture:(id<MTLTexture>)image buffer:(id<MTLCommandBuffer>)buffer layer:(CAMetalLayer *)layer
       duration:(double)duration draw:(void (NS_NOESCAPE ^)(id<MTLTexture>))draw presented:(void (^)(double))presented;
@end

@implementation FXFrameGenerator

- (instancetype)initWithDevice:(id<MTLDevice>)device window:(NSWindow *)window {
    if ((self = [super init])) {
        worker = dispatch_queue_create("steamac.frame-generation", dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
        queue = [device newCommandQueue];
        queue.label = @"SteamAC frame generation and presentation";
        slots = [NSCondition new];
        atomic_init(&revision, 0);
        atomic_init(&detached, false);
        atomic_init(&refreshHz, 0);
        if (!queue) return nil;
        [self updateRefresh:window.screen];
        __weak FXFrameGenerator *weakSelf = self;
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

// The game's drawable goes back to the layer as soon as its frame is copied, so nextDrawable no longer holds the
// game to its present rate. This does, or a game with vsync outruns the worker.
- (void)waitForSlot {
    NSDate *limit = [NSDate dateWithTimeIntervalSinceNow:0.1];
    [slots lock];
    while (inFlight == MAX_IN_FLIGHT && [slots waitUntilDate:limit]) {}
    [slots unlock];
}

- (BOOL)takeSlot {
    [slots lock];
    BOOL free = inFlight < MAX_IN_FLIGHT;
    if (free) ++inFlight;
    [slots unlock];
    return free;
}

- (void)releaseSlot {
    [slots lock];
    --inFlight;
    [slots signal];
    [slots unlock];
}

- (BOOL)capture:(id<MTLTexture>)image buffer:(id<MTLCommandBuffer>)buffer layer:(CAMetalLayer *)layer
       duration:(double)duration draw:(void (NS_NOESCAPE ^)(id<MTLTexture>))draw presented:(void (^)(double))presented {
    unsigned ticket = atomic_load(&revision);
    NSUInteger width = image ? image.width : layer.drawableSize.width;
    NSUInteger height = image ? image.height : layer.drawableSize.height;
    if (atomic_load(&detached) || layer.hidden || layer.framebufferOnly || layer.wantsExtendedDynamicRangeContent ||
        !supportedFormat(layer.pixelFormat) || width < 128 || height < 128 ||
        (image && (image.device != buffer.device || image.pixelFormat != layer.pixelFormat))) return NO;
    double now = CACurrentMediaTime(), interval = now - lastSubmit;
    lastSubmit = now;
    submitInterval = interval > 0.125 ? 0 : submitInterval > 0 ? 0.75 * submitInterval + 0.25 * interval : interval;
    double period = fmax(duration, submitInterval);
    // No room for generated frames: leave the present to the game's own path.
    if (submitInterval > 0 && !fx_framegen_fits(period, atomic_load(&refreshHz))) return NO;
    if (![self takeSlot]) return NO;
    id<MTLTexture> snapshot = [self snapshotForFormat:layer.pixelFormat width:width height:height];
    if (!snapshot || (image && !copyTexture(buffer, image, snapshot))) {
        [self releaseSlot];
        return NO;
    }
    if (draw) draw(snapshot);
    [buffer addCompletedHandler:^(id<MTLCommandBuffer> finished) {
        dispatch_async(self->worker, ^{
            @autoreleasepool {
                if (finished.status == MTLCommandBufferStatusCompleted && atomic_load(&self->revision) == ticket)
                    [self showFrame:snapshot layer:layer time:now period:period duration:duration revision:ticket presented:presented];
                // The game captures on a different Metal queue and can re-use a snapshot.
                [self->lastDisplayBuffer waitUntilCompleted];
                self->lastDisplayBuffer = nil;
                [self releaseSlot];
            }
        });
    }];
    return YES;
}

- (id<MTLTexture>)snapshotForFormat:(MTLPixelFormat)format width:(NSUInteger)width height:(NSUInteger)height {
    id<MTLTexture> current = snapshots[snapshotIndex];
    if (!current || current.width != width || current.height != height || current.pixelFormat != format) {
        current = texture(queue.device, format, width, height,
                          MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget);
        snapshots[snapshotIndex] = current;
    }
    if (current) snapshotIndex = (snapshotIndex + 1) % (MAX_IN_FLIGHT + 1);
    return current;
}

- (void)dealloc {
    if (screenObserver) [NSNotificationCenter.defaultCenter removeObserver:screenObserver];
    if (modeObserver) [NSNotificationCenter.defaultCenter removeObserver:modeObserver];
}

- (BOOL)prepareMetalFX:(id<MTLTexture>)current buffer:(id<MTLCommandBuffer>)buffer {
    if (interpolator && midpoint.width == current.width && midpoint.height == current.height &&
        midpoint.pixelFormat == current.pixelFormat) return YES;
    interpolator = nil;
    metalFXFrames = 0;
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
    // Both paths present finished color. Use neutral depth and motion so the interpolator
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

// Wait here instead of using presentDrawable:atTime: or afterMinimumDuration:. DXMT turns display sync off, and
// these bring its queue back: drawables stay with the compositor for 17-30 ms, and 55 rendered fps gave 57
// presents, not 110.
- (void)present:(id<MTLTexture>)image layer:(CAMetalLayer *)layer time:(double)time
      generated:(BOOL)generated revision:(unsigned)ticket presented:(void (^)(double))presented {
    double wait = time - CACurrentMediaTime();
    if (wait > 0) [NSThread sleepForTimeInterval:wait];
    if (layer.hidden || atomic_load(&revision) != ticket) return;
    id<CAMetalDrawable> drawable = [layer nextDrawable];
    if (!drawable || atomic_load(&revision) != ticket) return;
    id<MTLCommandBuffer> buffer = [queue commandBuffer];
    if (!copyTexture(buffer, image, drawable.texture)) return;
    // One real CAMetalDrawable per output. The Metal HUD and presented handlers observe
    // these as display presents. Guest frame accounting stays tied to the game's command buffer.
    fx_framegen_trace(drawable, 0, generated);
    if (presented) [drawable addPresentedHandler:^(id<MTLDrawable> shown) { presented(shown.presentedTime); }];
    @synchronized (self) {
        if (atomic_load(&revision) != ticket) return;
        [buffer presentDrawable:drawable];
        [buffer commit];
        lastDisplayBuffer = buffer;
    }
}

- (void)showFrame:(id<MTLTexture>)current layer:(CAMetalLayer *)layer time:(double)time period:(double)period
         duration:(double)duration revision:(unsigned)ticket presented:(void (^)(double))presented {
    double interval = time - previousTime;
    BOOL continuous = previous && previousRevision == ticket && interval > 0 && interval <= 0.125 &&
        previous.width == current.width && previous.height == current.height &&
        previous.pixelFormat == current.pixelFormat;
    if (!continuous) metalFXFrames = 0;
    // The generated frame goes out as soon as the game's vsync interval (duration) allows, the real one half a
    // frame later.
    if (continuous && [self generateMidpoint:current interval:interval]) {
        double start = fmax(CACurrentMediaTime(), lastShown + duration / 2);
        [self present:midpoint layer:layer time:start generated:YES revision:ticket presented:nil];
        lastShown = start + period / 2;
    } else {
        lastShown = fmax(CACurrentMediaTime(), lastShown + duration);
    }
    [self present:current layer:layer time:lastShown generated:NO revision:ticket presented:presented];
    previous = current;
    previousTime = time;
    previousRevision = ticket;
}

- (BOOL)submitDrawable:(id<CAMetalDrawable>)drawable buffer:(id<MTLCommandBuffer>)buffer
              duration:(double)duration bypass:(BOOL)bypass {
    CAMetalLayer *layer = drawable.layer;
    BOOL taken = !bypass && !drawable.texture.framebufferOnly &&
        [self capture:drawable.texture buffer:buffer layer:layer duration:duration draw:nil presented:nil];
    if (!taken) atomic_fetch_add(&revision, 1);
    // DXMT normally uses two drawables; only interpolation needs a third.
    NSUInteger count = taken ? 3 : ownDrawables;
    if (layer.maximumDrawableCount != count) {
        @synchronized (self) {
            if (!atomic_load(&detached)) layer.maximumDrawableCount = count;
        }
    }
    return taken;
}
@end

void fx_framegen_configure(CAMetalLayer *layer, NSWindow *window, NSInteger appID) {
    if (@available(macOS 26, *)) {
        FXFrameGenerator *old = (FXFrameGenerator *)fx_framegen_for_layer(layer);
        if (old && old->appID == appID && window) return;
        if (old) {
            @synchronized (old) {
                atomic_store(&old->detached, true);
                atomic_fetch_add(&old->revision, 1);
                if (layer.maximumDrawableCount != old->ownDrawables) layer.maximumDrawableCount = old->ownDrawables;
            }
            objc_setAssociatedObject(layer, fx_framegen_key(), nil, OBJC_ASSOCIATION_RETAIN);
        }
        if (!window || !layer.device || ![MTLFXFrameInterpolatorDescriptor supportsDevice:layer.device]) return;
        FXFrameGenerator *state = [[FXFrameGenerator alloc] initWithDevice:layer.device window:window];
        if (!state) return;
        state->appID = appID;
        state->ownDrawables = layer.maximumDrawableCount;
        objc_setAssociatedObject(layer, fx_framegen_key(), state, OBJC_ASSOCIATION_RETAIN);
    }
}

void fx_framegen_invalidate(CAMetalLayer *layer) {
    if (@available(macOS 26, *)) {
        FXFrameGenerator *state = (FXFrameGenerator *)fx_framegen_for_layer(layer);
        if (state) atomic_fetch_add(&state->revision, 1);
    }
}

BOOL fx_framegen_scanout(CAMetalLayer *layer, id<MTLCommandBuffer> buffer, double duration,
                         void (NS_NOESCAPE ^draw)(id<MTLTexture>), void (^presented)(double)) {
    if (@available(macOS 26, *)) {
        FXFrameGenerator *state = (FXFrameGenerator *)fx_framegen_for_layer(layer);
        if ([state capture:nil buffer:buffer layer:layer duration:duration draw:draw presented:presented]) return YES;
        if (state) atomic_fetch_add(&state->revision, 1);
    }
    return NO;
}
