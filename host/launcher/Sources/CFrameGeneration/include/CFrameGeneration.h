#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <objc/runtime.h>
@class NSWindow;

NS_ASSUME_NONNULL_BEGIN

// The launcher owns the generator. DXMT can use it without linking a second
// copy or loading the optional executor for Vulkan and Neptune games.
@protocol FXFramePresenting <NSObject>
- (void)waitForSlot;
// The game's next frame, in place of a drawable; nil while its frames are not taken: use the layer's.
- (nullable id<CAMetalDrawable>)nextFrame:(CAMetalLayer *)layer;
- (BOOL)submitDrawable:(id<CAMetalDrawable>)drawable buffer:(id<MTLCommandBuffer>)buffer
              duration:(double)duration bypass:(BOOL)bypass;
@end

// Selectors are interned across the launcher and the dynamically loaded executor.
static inline const void *fx_framegen_key(void) {
    SEL key = @selector(submitDrawable:buffer:duration:bypass:);
    return key;
}
static inline id<FXFramePresenting> _Nullable fx_framegen_for_layer(CAMetalLayer *layer) {
    return objc_getAssociatedObject(layer, fx_framegen_key());
}

// The stand-in's generator, which must also present it if the layer has lost it since.
@protocol FXFrameStandIn <CAMetalDrawable>
- (id<FXFramePresenting>)frameGenerator;
@end
static inline id<FXFramePresenting> _Nullable fx_framegen_for_drawable(id<CAMetalDrawable> drawable) {
    if ([drawable respondsToSelector:@selector(frameGenerator)]) return [(id<FXFrameStandIn>)drawable frameGenerator];
    return fx_framegen_for_layer(drawable.layer);
}

// Main thread. A change of focused game discards queued frames and history. The generator times the frames itself: the
// layer must not have display sync.
void fx_framegen_configure(CAMetalLayer *layer, NSWindow * _Nullable window, NSInteger appID);
void fx_framegen_invalidate(CAMetalLayer *layer);
BOOL fx_framegen_fits(double inputInterval, double refreshHz);
// The input rate the game is held to: half the refresh. 0 on slower screens, where a 60 fps game
// would drop to 30 to be shown at 60 again.
double fx_framegen_cap(double refreshHz);

typedef NS_ENUM(NSInteger, FXFrameGenState) {
    FXFrameGenStateIdle,     // no frames since the last call
    FXFrameGenStateOn,
    FXFrameGenStateTooFast,
    FXFrameGenStateTooSlow,
    FXFrameGenStateFormat,
    FXFrameGenStateFailed,
    FXFrameGenStateBypassed, // VR
};
typedef struct { FXFrameGenState state; double fps, shown, limit; } FXFrameGenStatus; // drawn by the game, on the screen
// Main thread: what the generator did with the game's frames since the last call.
FXFrameGenStatus fx_framegen_status(CAMetalLayer *layer);

typedef NS_ENUM(NSInteger, FXFrameGenResult) {
    FXFrameGenResultRefused, // present it yourself
    FXFrameGenResultTaken,
    FXFrameGenResultBusy,    // the GPU is behind: try again shortly, the history is kept
};
// A new guest picture, also one that will wait or be replaced: this is the game's rate.
void fx_framegen_scanout_arrived(CAMetalLayer *layer);
// Seconds the guest picture must wait to keep to the cap; 0 = submit it now.
double fx_framegen_scanout_delay(CAMetalLayer *layer);
// Render the guest picture directly into the next snapshot, not an extra drawable.
FXFrameGenResult fx_framegen_scanout(CAMetalLayer *layer, id<MTLCommandBuffer> buffer, double duration,
                         void (NS_NOESCAPE ^draw)(id<MTLTexture>),
                         void (^ _Nullable presented)(double));

static inline void fx_framegen_trace(id<MTLDrawable> drawable, double duration, BOOL generated) {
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
NS_ASSUME_NONNULL_END
