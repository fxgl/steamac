#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
@class NSWindow;

// Called on the main thread when the launcher attaches a DXMT game layer.
void wmtr_framegen_attach(CAMetalLayer *layer, NSWindow *window);
// Called by the executor before committing the game's command buffer. YES means the host
// will present that real frame (and any generated frames); NO keeps the game's normal present.
BOOL wmtr_framegen_submit(id<MTLCommandBuffer> buffer, id<CAMetalDrawable> drawable, double duration, BOOL bypass);

// Largest requested power of two that fits the measured input interval and host refresh.
unsigned wmtr_framegen_factor(unsigned requested, double inputInterval, double refreshHz);

// Shared with the executor's original presents, for WMTR_PRESENT_TRACE.
void wmtr_framegen_trace(id<MTLDrawable> drawable, double duration, BOOL generated);
