#import <AppKit/AppKit.h>
#import <MetalFX/MetalFX.h>
#import "CFrameGeneration.h"
#include <assert.h>

static void testCadence(void) {
    assert(fx_framegen_fits(1.0/30, 60));
    assert(fx_framegen_fits(1.0/60, 120));
    assert(!fx_framegen_fits(1.0/60, 60));
    assert(!fx_framegen_fits(1.0/80, 120));
    assert(!fx_framegen_fits(0.4, 120));
    assert(!fx_framegen_fits(0, 120));
    assert(!fx_framegen_fits(NAN, 120));
}

static void testWindow(BOOL scanout, MTLPixelFormat format) {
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
    layer.pixelFormat = format;
    layer.displaySyncEnabled = scanout;
    layer.drawableSize = CGSizeMake(640, 360);
    layer.frame = view.bounds;
    view.layer = layer;
    [window makeKeyAndOrderFront:nil];
    [NSApp activate];
    layer.maximumDrawableCount = scanout ? 3 : 2;
    fx_framegen_configure(layer, window, 42);
    double rate = window.screen.maximumFramesPerSecond;
    if (rate <= 0) rate = 60;
    // Leave room for the generated frame on any display with at least 60 Hz.
    const double interval = 3 / rate;
    id<MTLCommandQueue> gameQueue = [layer.device newCommandQueue];
    __block unsigned completed = 0;
    for (unsigned i = 0; i < 145; ++i) {
        @autoreleasepool {
            NSDate *next = [NSDate dateWithTimeIntervalSinceNow:interval];
            layer.hidden = i == 45;
            layer.wantsExtendedDynamicRangeContent = i == 70;
            if (i == 110) fx_framegen_configure(layer, nil, 0);
            if (i == 115) fx_framegen_configure(layer, window, 43);
            id<MTLCommandBuffer> cb = [gameQueue commandBuffer];
            void (^draw)(id<MTLTexture>) = ^(id<MTLTexture> target) {
                MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
                pass.colorAttachments[0].texture = target;
                pass.colorAttachments[0].loadAction = MTLLoadActionClear;
                pass.colorAttachments[0].storeAction = MTLStoreActionStore;
                double shade = 0.2 + 0.012 * (i % 25);
                pass.colorAttachments[0].clearColor = MTLClearColorMake(shade, 0.3, 0.4, 1);
                [[cb renderCommandEncoderWithDescriptor:pass] endEncoding];
            };
            BOOL taken;
            id<CAMetalDrawable> drawable = nil;
            if (scanout) {
                if (i == 95) fx_framegen_invalidate(layer); // plain window redraw
                taken = i != 95 && fx_framegen_scanout(layer, cb, 0, draw, ^(double at) {
                    dispatch_async(dispatch_get_main_queue(), ^{ ++completed; });
                });
            } else {
                drawable = [layer nextDrawable];
                assert(drawable);
                draw(drawable.texture);
                taken = [fx_framegen_for_layer(layer) submitDrawable:drawable buffer:cb duration:0 bypass:i == 95];
            }
            if (i == 45 || i == 70 || i == 95 || (i >= 110 && i < 115))
                assert(!taken && layer.maximumDrawableCount == (scanout ? 3 : 2));
            if (i == 48 || i == 73 || i == 98 || i == 118) assert(taken && layer.maximumDrawableCount == 3);
            if (!taken) {
                if (!drawable) {
                    drawable = [layer nextDrawable];
                    assert(drawable);
                    draw(drawable.texture);
                }
                fx_framegen_trace(drawable, 0, NO);
                [cb presentDrawable:drawable];
            }
            [cb commit];
            [[NSRunLoop currentRunLoop] runUntilDate:next];
        }
    }
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.35]];
    if (scanout) assert(completed > 0 && completed <= 137);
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
        if (argc < 2 || (strcmp(argv[1], "window") && strcmp(argv[1], "scanout"))) return 0;
        if (@available(macOS 26, *)) {
            id<MTLDevice> device = MTLCreateSystemDefaultDevice();
            if (![MTLFXFrameInterpolatorDescriptor supportsDevice:device]) return 77;
            setenv("WMTR_PRESENT_TRACE", "1", 1);
            testWindow(!strcmp(argv[1], "scanout"), MTLPixelFormatBGRA8Unorm);
            // Unreal Engine's D3D11 swap chain (Boltgun): it was refused, and nothing said so
            if (!strcmp(argv[1], "window")) testWindow(NO, MTLPixelFormatRGB10A2Unorm);
            return 0;
        }
        return 77;
    }
}
