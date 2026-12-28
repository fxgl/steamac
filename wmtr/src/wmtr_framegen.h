#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
@class NSWindow;

// Called on the main thread when the launcher attaches a DXMT game layer.
void wmtr_framegen_attach(CAMetalLayer *layer, NSWindow *window);
// Called by the executor before committing the game's command buffer. YES means the host
// will present that real frame (and a generated one before it); NO keeps the game's normal present.
BOOL wmtr_framegen_submit(id<MTLCommandBuffer> buffer, id<CAMetalDrawable> drawable, double duration, BOOL bypass);

// Called before the game's nextDrawable, on a thread that may block: holds the game to the rate the host presents at.
void wmtr_framegen_wait(CAMetalLayer *layer);

// Whether the host refresh leaves room for a generated frame between real ones at the measured input interval.
BOOL wmtr_framegen_fits(double inputInterval, double refreshHz);

// Shared with the executor's original presents, for WMTR_PRESENT_TRACE.
void wmtr_framegen_trace(id<MTLDrawable> drawable, double duration, BOOL generated);
