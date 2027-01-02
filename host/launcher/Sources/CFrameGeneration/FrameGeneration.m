#import <AppKit/AppKit.h>
#import <MetalFX/MetalFX.h>
#import <objc/runtime.h>
#import "CFrameGeneration.h"
#include <stdatomic.h>
#include <sys/event.h>
#include <unistd.h>

// The two waits run on different threads. Coalescing a half-frame sleep by even
// a millisecond makes the next interval shorter by the same amount. Use a
// one-shot timer for this wait only. Never spin or change the calling thread's QoS.
static void waitForFrame(double target) {
    if (target <= CACurrentMediaTime()) return;
    int fd = kqueue();
    if (fd >= 0) {
        double left = target - CACurrentMediaTime();
        struct kevent64_s timer = {
            .ident = 1, .filter = EVFILT_TIMER, .flags = EV_ADD | EV_ONESHOT,
            .fflags = NOTE_NSECONDS | NOTE_CRITICAL, .data = (int64_t)(left * NSEC_PER_SEC)
        }, result;
        BOOL fired = timer.data <= 0 || (kevent64(fd, &timer, 1, &result, 1, 0, NULL) == 1 &&
                                         !(result.flags & EV_ERROR));
        close(fd);
        if (fired) return;
    }
    // Resource pressure or an interrupted wait: only sleep the time left.
    double remaining = target - CACurrentMediaTime();
    if (remaining > 0) [NSThread sleepForTimeInterval:remaining];
}

BOOL fx_framegen_fits(double inputInterval, double refreshHz) {
    // Allow a small timing margin at the exact multiple (60 fps on a 120 Hz display).
    return isfinite(inputInterval) && isfinite(refreshHz) && inputInterval > 0 && inputInterval <= 0.125 &&
        inputInterval * refreshHz * 1.04 >= 2;
}

double fx_framegen_cap(double refreshHz) { return refreshHz >= 100 ? refreshHz / 2 : 0; }

// 8 bits a channel; 10 bits, Unreal Engine's default on D3D11 and HDR10; 16-bit float, linear SDR and scRGB HDR.
// MetalFX keeps float values above 1 and below 0, so HDR needs no conversion.
static BOOL supportedFormat(MTLPixelFormat format) {
    return format == MTLPixelFormatBGRA8Unorm || format == MTLPixelFormatRGB10A2Unorm ||
        format == MTLPixelFormatBGR10A2Unorm || format == MTLPixelFormatRGBA16Float;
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

// One frame on the game's GPU queue while the worker shows the one before it, and one to spare: a busy GPU is uneven.
enum { MAX_IN_FLIGHT = 3 };
// How long a game may outrun the screen before its frames go out untouched.
static const double TOO_FAST_GRACE = 0.5;

@class FXFrameGenerator;

// What a DXMT game draws into instead of a drawable. A layer has three, and a game keeps its own from encoding until the
// GPU has drawn the frame: Boltgun left none for the generated frames, and lost half of its real ones waiting.
API_AVAILABLE(macos(26.0))
@interface FXFrame : NSObject <FXFrameStandIn> {
@public
    FXFrameGenerator *generator;
    id<MTLTexture> texture;
    CAMetalLayer *layer;
}
@end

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
    double lastFrame, frameInterval, tooFastSince; // the thread's that brings the game's frames
    BOOL accepted, hdr;
    atomic_bool paced; // the frames can be interpolated: hold the game to the cap
    double nextStart;  // the cap's schedule, of the one thread that waits for it
    atomic_uint ready; // finished by the GPU and waiting for the worker
    atomic_uint submissions;                 // since the last status
    atomic_uint generatedFrames, realFrames; // and the ones the system has shown
    atomic_int refusal; // FXFrameGenState
    double statusTime;
    atomic_uint refreshHz;
    id screenObserver, modeObserver;
    dispatch_queue_t worker;
    id<MTLCommandQueue> queue;
    dispatch_group_t reads;    // the GPU work on the frame the worker is on
    dispatch_queue_t releases; // serial: slots free up in frame order
    id<MTLTexture> snapshots[MAX_IN_FLIGHT + 1]; // and the previous frame
    unsigned snapshotIndex;
    id<MTLTexture> previous;
    FXFrame *previousFrame; // if the game drew it into one
    NSMutableArray<id<MTLTexture>> *spare; // of released frames, guarded by slots
    atomic_bool taking;     // the last frame was taken: give the game frames, not drawables
    double previousTime, lastShown;
    unsigned previousRevision;

    id<MTLFXFrameInterpolator> interpolator;
    id<MTLTexture> depth, motion, midpoint;
    unsigned metalFXFrames;
}
- (instancetype)initWithDevice:(id<MTLDevice>)device window:(NSWindow *)window;
- (void)waitForSlot;
- (void)recycle:(id<MTLTexture>)texture;
- (FXFrameGenResult)capture:(id<MTLTexture>)image frame:(FXFrame *)frame buffer:(id<MTLCommandBuffer>)buffer layer:(CAMetalLayer *)layer
       duration:(double)duration draw:(void (NS_NOESCAPE ^)(id<MTLTexture>))draw presented:(void (^)(double))presented;
@end

@implementation FXFrame
- (id<MTLTexture>)texture { return texture; }
- (CAMetalLayer *)layer { return layer; }
- (id<FXFramePresenting>)frameGenerator { return generator; }
- (NSUInteger)drawableID { return 0; }
- (CFTimeInterval)presentedTime { return 0; }
// Only the generator shows it.
- (void)present {}
- (void)presentAtTime:(CFTimeInterval)time {}
- (void)presentAfterMinimumDuration:(CFTimeInterval)duration {}
- (void)addPresentedHandler:(MTLDrawablePresentedHandler)handler {}
- (void)dealloc { [generator recycle:texture]; }
@end

@implementation FXFrameGenerator

- (nullable id<CAMetalDrawable>)nextFrame:(CAMetalLayer *)layer {
    if (!atomic_load(&taking) || atomic_load(&detached)) return nil;
    MTLPixelFormat format = layer.pixelFormat;
    NSUInteger width = layer.drawableSize.width, height = layer.drawableSize.height;
    FXFrame *frame = [FXFrame new];
    [slots lock];
    while (!frame->texture && spare.count) {
        id<MTLTexture> last = spare.lastObject;
        [spare removeLastObject];
        if (last.pixelFormat == format && last.width == width && last.height == height) frame->texture = last;
    }
    [slots unlock];
    if (!frame->texture) frame->texture = texture(queue.device, format, width, height,
                                                  MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget);
    if (!frame->texture) return nil;
    frame->generator = self;
    frame->layer = layer;
    return frame;
}

- (void)recycle:(id<MTLTexture>)texture {
    if (!texture || atomic_load(&detached)) return;
    [slots lock];
    [spare addObject:texture];
    [slots unlock];
}

- (instancetype)initWithDevice:(id<MTLDevice>)device window:(NSWindow *)window {
    if ((self = [super init])) {
        worker = dispatch_queue_create("steamac.frame-generation", dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
        releases = dispatch_queue_create("steamac.frame-generation.release", DISPATCH_QUEUE_SERIAL);
        reads = dispatch_group_create();
        queue = [device newCommandQueue];
        queue.label = @"SteamAC frame generation and presentation";
        slots = [NSCondition new];
        atomic_init(&revision, 0);
        atomic_init(&detached, false);
        atomic_init(&refreshHz, 0);
        atomic_init(&paced, false);
        atomic_init(&ready, 0);
        atomic_init(&submissions, 0);
        atomic_init(&generatedFrames, 0);
        atomic_init(&realFrames, 0);
        atomic_init(&taking, false);
        spare = [NSMutableArray new];
        atomic_init(&refusal, FXFrameGenStateIdle);
        statusTime = CACurrentMediaTime();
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
    double cap = atomic_load(&paced) ? fx_framegen_cap(atomic_load(&refreshHz)) : 0;
    if (cap == 0) return;
    double now = CACurrentMediaTime(), start = fmax(now, nextStart);
    nextStart = start + 1 / cap;
    if (start > now) waitForFrame(start);
}

// A guest frame may come a quarter of a period early: its clock is not the screen's.
- (double)scanoutDelay {
    double cap = atomic_load(&paced) ? fx_framegen_cap(atomic_load(&refreshHz)) : 0;
    return cap == 0 ? 0 : fmax(0, nextStart - 0.25 / cap - CACurrentMediaTime());
}

- (void)scanoutSubmitted {
    double cap = fx_framegen_cap(atomic_load(&refreshHz));
    if (cap > 0) nextStart = fmax(CACurrentMediaTime(), nextStart) + 1 / cap;
}

- (FXFrameGenStatus)status {
    double now = CACurrentMediaTime(), hz = atomic_load(&refreshHz);
    unsigned frames = atomic_exchange(&submissions, 0), generated = atomic_exchange(&generatedFrames, 0);
    unsigned real = atomic_exchange(&realFrames, 0);
    double elapsed = fmax(now - statusTime, 0.001);
    FXFrameGenStatus status = { FXFrameGenStateIdle, frames / elapsed, (real + generated) / elapsed, hz / 2 };
    statusTime = now;
    if (generated) status.state = FXFrameGenStateOn;
    else if (frames) {
        status.state = (FXFrameGenState)atomic_load(&refusal);
        if (status.state == FXFrameGenStateIdle && status.fps < 8) status.state = FXFrameGenStateTooSlow;
    }
    return status;
}

// Every frame of the game, also one that finds no slot: measured on the frames taken, a queue that is full once
// looks like a slower game, is emptied more slowly, and stays full.
- (void)frameArrived {
    double now = CACurrentMediaTime(), interval = now - lastFrame;
    lastFrame = now;
    frameInterval = interval > 0.125 ? 0 : frameInterval > 0 ? 0.75 * frameInterval + 0.25 * interval : interval;
}

- (FXFrameGenResult)refuse:(FXFrameGenState)why {
    atomic_store(&refusal, why);
    if (why != FXFrameGenStateTooFast) atomic_store(&paced, false); // only the cap can slow a fast game down
    return FXFrameGenResultRefused;
}

// The game's rate settles over several frames: a few early ones do not turn generation off, and a game that is
// too fast from the start never turns it on.
- (BOOL)accept:(double)period at:(double)now {
    if (frameInterval == 0) return YES;
    if (fx_framegen_fits(period, atomic_load(&refreshHz))) {
        tooFastSince = 0;
        return accepted = YES;
    }
    if (tooFastSince == 0) tooFastSince = now;
    if (now - tooFastSince > TOO_FAST_GRACE) accepted = NO;
    return accepted;
}

- (BOOL)hasSlot {
    [slots lock];
    BOOL free = inFlight < MAX_IN_FLIGHT;
    [slots unlock];
    return free;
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

- (FXFrameGenResult)capture:(id<MTLTexture>)image frame:(FXFrame *)frame buffer:(id<MTLCommandBuffer>)buffer layer:(CAMetalLayer *)layer
       duration:(double)duration draw:(void (NS_NOESCAPE ^)(id<MTLTexture>))draw presented:(void (^)(double))presented {
    if (atomic_load(&detached) || layer.hidden) return [self refuse:FXFrameGenStateIdle];
    // A 10-bit swap chain keeps its format when it turns HDR10: do not mix the two encodings.
    if (hdr != layer.wantsExtendedDynamicRangeContent) {
        hdr = !hdr;
        atomic_fetch_add(&revision, 1);
    }
    unsigned ticket = atomic_load(&revision);
    NSUInteger width = image ? image.width : layer.drawableSize.width;
    NSUInteger height = image ? image.height : layer.drawableSize.height;
    if (layer.framebufferOnly || !supportedFormat(layer.pixelFormat) || width < 128 || height < 128 ||
        (image && (image.framebufferOnly || image.device != buffer.device || image.pixelFormat != layer.pixelFormat))) {
        atomic_fetch_add(&submissions, 1);
        return [self refuse:FXFrameGenStateFormat];
    }
    if (!image && ![self hasSlot]) return FXFrameGenResultBusy;
    atomic_store(&paced, true);
    atomic_fetch_add(&submissions, 1);
    double now = CACurrentMediaTime(), cap = fx_framegen_cap(atomic_load(&refreshHz));
    double period = fmax(fmax(duration, frameInterval), cap > 0 ? 1 / cap : 0);
    // No room for generated frames: leave the present to the game's own path.
    if (![self accept:period at:now]) return [self refuse:FXFrameGenStateTooFast];
    if (atomic_load(&refusal) != FXFrameGenStateFailed) atomic_store(&refusal, FXFrameGenStateIdle);
    if (![self takeSlot]) return FXFrameGenResultBusy;
    id<MTLTexture> snapshot = frame ? image : [self snapshotForFormat:layer.pixelFormat width:width height:height];
    if (!snapshot || (image && !frame && !copyTexture(buffer, image, snapshot))) {
        [self releaseSlot];
        return [self refuse:FXFrameGenStateFailed];
    }
    if (draw) draw(snapshot);
    [buffer addCompletedHandler:^(id<MTLCommandBuffer> finished) {
        atomic_fetch_add(&self->ready, 1);
        dispatch_async(self->worker, ^{
            @autoreleasepool {
                atomic_fetch_sub(&self->ready, 1);
                FXFrame *read = self->previousFrame; // by the interpolation below
                if (finished.status == MTLCommandBufferStatusCompleted && atomic_load(&self->revision) == ticket) {
                    self->previousFrame = frame;
                    [self showFrame:snapshot layer:layer time:now period:period duration:duration revision:ticket presented:presented];
                }
                // The game captures on a different Metal queue and can re-use a snapshot: not before the GPU has
                // read it. The worker does not wait for that, the next frame may be due.
                dispatch_group_notify(self->reads, self->releases, ^{
                    (void)read;
                    (void)frame;
                    [self releaseSlot];
                });
                self->reads = dispatch_group_create();
            }
        });
    }];
    return FXFrameGenResultTaken;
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
    if (!buffer || ![self prepareMetalFX:current buffer:buffer]) {
        atomic_store(&refusal, FXFrameGenStateFailed);
        return NO;
    }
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
    [self commit:buffer];
    // The first two submissions after a reset can copy the real image. Let these warm up
    // without counting them as generated frames.
    return ++metalFXFrames > 2;
}

- (void)commit:(id<MTLCommandBuffer>)buffer {
    dispatch_group_t group = reads;
    dispatch_group_enter(group);
    [buffer addCompletedHandler:^(id<MTLCommandBuffer> done) { dispatch_group_leave(group); }];
    [buffer commit];
}

// Wait here instead of using presentDrawable:atTime: or afterMinimumDuration:. DXMT turns display sync off, and
// these bring its queue back: drawables stay with the compositor for 17-30 ms, and 55 rendered fps gave 57
// presents, not 110.
- (void)present:(id<MTLTexture>)image layer:(CAMetalLayer *)layer time:(double)time
      generated:(BOOL)generated revision:(unsigned)ticket presented:(void (^)(double))presented {
    waitForFrame(time);
    if (layer.hidden || atomic_load(&revision) != ticket) return;
    id<CAMetalDrawable> drawable = [layer nextDrawable];
    if (!drawable || atomic_load(&revision) != ticket) return;
    id<MTLCommandBuffer> buffer = [queue commandBuffer];
    if (!copyTexture(buffer, image, drawable.texture)) return;
    // One real CAMetalDrawable per output. The Metal HUD and presented handlers observe
    // these as display presents. Guest frame accounting stays tied to the game's command buffer.
    fx_framegen_trace(drawable, 0, generated);
    if (presented) [drawable addPresentedHandler:^(id<MTLDrawable> shown) { presented(shown.presentedTime); }];
    [drawable addPresentedHandler:^(id<MTLDrawable> shown) { // zero: the system dropped it
        if (shown.presentedTime > 0) atomic_fetch_add(generated ? &self->generatedFrames : &self->realFrames, 1);
    }];
    @synchronized (self) {
        if (atomic_load(&revision) != ticket) return;
        [buffer presentDrawable:drawable];
        [self commit:buffer];
    }
}

- (void)showFrame:(id<MTLTexture>)current layer:(CAMetalLayer *)layer time:(double)time period:(double)period
         duration:(double)duration revision:(unsigned)ticket presented:(void (^)(double))presented {
    double interval = time - previousTime;
    BOOL continuous = previous && previousRevision == ticket && interval > 0 && interval <= 0.125 &&
        previous.width == current.width && previous.height == current.height &&
        previous.pixelFormat == current.pixelFormat;
    if (!continuous) {
        metalFXFrames = 0;
        lastShown = 0; // no deadline from the previous size, screen or generation
    }
    // The generated frame goes out as soon as the game's vsync interval (duration) allows, the real one half a
    // frame later. A frame that has to wait for the one before it is behind: a fifth less between them until it has
    // caught up. At the full interval the worker kept pace with the game but never got back to it: after its first hitch
    // the next frame was always waiting, and none was generated any more.
    // On a busy GPU the screen gives its drawables back too slowly for twice the frames. The game's own come first:
    // with the next one already waiting, this one goes out at once and alone.
    BOOL made = continuous && [self generateMidpoint:current interval:interval];
    if (made && atomic_load(&ready) == 0) {
        double now = CACurrentMediaTime(), start = fmax(now, lastShown + 0.4 * duration);
        [self present:midpoint layer:layer time:start generated:YES revision:ticket presented:nil];
        lastShown = start + (start > now ? 0.4 : 0.5) * period;
    } else {
        lastShown = fmax(CACurrentMediaTime(), lastShown + 0.8 * duration);
    }
    [self present:current layer:layer time:lastShown generated:NO revision:ticket presented:presented];
    previous = current;
    previousTime = time;
    previousRevision = ticket;
}

- (BOOL)submitDrawable:(id<CAMetalDrawable>)drawable buffer:(id<MTLCommandBuffer>)buffer
              duration:(double)duration bypass:(BOOL)bypass {
    CAMetalLayer *layer = drawable.layer;
    FXFrame *frame = [drawable isKindOfClass:FXFrame.class] ? (FXFrame *)drawable : nil;
    [self frameArrived];
    if (bypass) atomic_fetch_add(&submissions, 1);
    FXFrameGenResult result = bypass ? [self refuse:FXFrameGenStateBypassed] :
        [self capture:drawable.texture frame:frame buffer:buffer layer:layer duration:duration draw:nil presented:nil];
    // waitForSlot already waited: the GPU is several frames behind. Skip this frame, the next one replaces it;
    // presenting it natively would overtake the two in the queue.
    if (result == FXFrameGenResultBusy) return YES;
    BOOL taken = result == FXFrameGenResultTaken;
    atomic_store(&taking, taken);
    if (!taken) atomic_fetch_add(&revision, 1);
    // DXMT normally uses two drawables; only interpolation needs a third.
    NSUInteger count = taken ? 3 : ownDrawables;
    if (layer.maximumDrawableCount != count) {
        @synchronized (self) {
            if (!atomic_load(&detached)) layer.maximumDrawableCount = count;
        }
    }
    if (!taken && frame) { // generation has just ended: show this one as the game would have
        id<CAMetalDrawable> native = [layer nextDrawable];
        if (native && !native.texture.framebufferOnly && copyTexture(buffer, frame->texture, native.texture))
            [buffer presentDrawable:native];
        return YES;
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

FXFrameGenStatus fx_framegen_status(CAMetalLayer *layer) {
    if (@available(macOS 26, *)) {
        FXFrameGenerator *state = (FXFrameGenerator *)fx_framegen_for_layer(layer);
        if (state) return [state status];
    }
    return (FXFrameGenStatus){ FXFrameGenStateIdle, 0, 0 };
}

void fx_framegen_scanout_arrived(CAMetalLayer *layer) {
    if (@available(macOS 26, *)) [(FXFrameGenerator *)fx_framegen_for_layer(layer) frameArrived];
}

double fx_framegen_scanout_delay(CAMetalLayer *layer) {
    if (@available(macOS 26, *)) return [(FXFrameGenerator *)fx_framegen_for_layer(layer) scanoutDelay];
    return 0;
}

FXFrameGenResult fx_framegen_scanout(CAMetalLayer *layer, id<MTLCommandBuffer> buffer, double duration,
                         void (NS_NOESCAPE ^draw)(id<MTLTexture>), void (^presented)(double)) {
    if (@available(macOS 26, *)) {
        FXFrameGenerator *state = (FXFrameGenerator *)fx_framegen_for_layer(layer);
        if (!state) return FXFrameGenResultRefused;
        FXFrameGenResult result = [state capture:nil frame:nil buffer:buffer layer:layer duration:duration draw:draw presented:presented];
        if (result != FXFrameGenResultBusy) [state scanoutSubmitted];
        if (result == FXFrameGenResultRefused) atomic_fetch_add(&state->revision, 1);
        return result;
    }
    return FXFrameGenResultRefused;
}
