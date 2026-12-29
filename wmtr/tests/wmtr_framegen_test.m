#import <AppKit/AppKit.h>
#import <MetalFX/MetalFX.h>
#import "wmtr_framegen.h"
#include <assert.h>

static void testCadence(void) {
    assert(wmtr_framegen_fits(1.0/30, 60));
    assert(wmtr_framegen_fits(1.0/60, 120));
    assert(!wmtr_framegen_fits(1.0/60, 60));
    assert(!wmtr_framegen_fits(1.0/80, 120));
    assert(!wmtr_framegen_fits(0.4, 120));
    assert(!wmtr_framegen_fits(0, 120));
    assert(!wmtr_framegen_fits(NAN, 120));
}

static void testWindow(void) {
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(80, 80, 640, 360)
        styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:NO];
    window.title = @"WMTR frame generation test";
    NSView *view = window.contentView;
    view.wantsLayer = YES;
    CAMetalLayer *layer = [CAMetalLayer layer];
    layer.device = MTLCreateSystemDefaultDevice();
    layer.framebufferOnly = NO;
    layer.displaySyncEnabled = NO; // as DXMT's presenter sets it
    layer.drawableSize = CGSizeMake(640, 360);
    layer.frame = view.bounds;
    view.layer = layer;
    [window makeKeyAndOrderFront:nil];
    [NSApp activate];
    wmtr_framegen_attach(layer, window);
    double rate = window.screen.maximumFramesPerSecond;
    if (rate <= 0) rate = 60;
    // Leave room for the generated frame on any display with at least 60 Hz.
    const double interval = 3 / rate;
    id<MTLCommandQueue> gameQueue = [layer.device newCommandQueue];
    for (unsigned i = 0; i < 145; ++i) {
        @autoreleasepool {
            NSDate *next = [NSDate dateWithTimeIntervalSinceNow:interval];
            id<CAMetalDrawable> drawable = [layer nextDrawable];
            assert(drawable);
            id<MTLCommandBuffer> cb = [gameQueue commandBuffer];
            MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
            pass.colorAttachments[0].texture = drawable.texture;
            pass.colorAttachments[0].loadAction = MTLLoadActionClear;
            pass.colorAttachments[0].storeAction = MTLStoreActionStore;
            // A small brightness ramp avoids a scene cut.
            double shade = 0.2 + 0.012 * (i % 25);
            pass.colorAttachments[0].clearColor = MTLClearColorMake(shade, 0.3, 0.4, 1);
            [[cb renderCommandEncoderWithDescriptor:pass] endEncoding];
            if (!wmtr_framegen_submit(cb, drawable, 0, NO)) {
                wmtr_framegen_trace(drawable, 0, NO);
                [cb presentDrawable:drawable];
            }
            [cb commit];
            [[NSRunLoop currentRunLoop] runUntilDate:next];
        }
    }
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.35]];
    if (getenv("WMTR_TEST_HUD_CAPTURE")) {
        NSTask *shot = [NSTask new];
        shot.launchPath = @"/usr/sbin/screencapture";
        shot.arguments = @[@"-x", @"-l", @(window.windowNumber).stringValue,
                          [NSString stringWithUTF8String:getenv("WMTR_TEST_HUD_CAPTURE")]];
        [shot launch];
        [shot waitUntilExit];
    }
    [window orderOut:nil];
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        testCadence();
        if (argc < 2 || strcmp(argv[1], "window")) return 0;
        if (@available(macOS 26, *)) {
            id<MTLDevice> device = MTLCreateSystemDefaultDevice();
            if (![MTLFXFrameInterpolatorDescriptor supportsDevice:device]) return 77;
            setenv("STEAMAC_FRAME_GENERATION", "1", 1);
            setenv("WMTR_PRESENT_TRACE", "1", 1);
            testWindow();
            return 0;
        }
        return 77;
    }
}
