#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h> // key codes
#import <MetalFX/MetalFX.h>
#import "CFrameGeneration.h"
#import "framegen_scene.h"
#include <assert.h>
#include <stdatomic.h>

static void testCadence(void) {
    assert(fx_framegen_fits(1.0/30, 60));
    assert(fx_framegen_fits(1.0/60, 120));
    assert(!fx_framegen_fits(1.0/60, 60));
    assert(!fx_framegen_fits(1.0/80, 120));
    assert(!fx_framegen_fits(0.4, 120));
    assert(!fx_framegen_fits(0, 120));
    assert(!fx_framegen_fits(NAN, 120));
    assert(fx_framegen_cap(120) == 60);
    assert(fx_framegen_cap(60) == 0); // never down to 30
}

static CAMetalLayer *sizedLayer(NSWindow **shown, MTLPixelFormat format, CGSize size) {
    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(80, 80, size.width, size.height)
        styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:NO];
    CAMetalLayer *layer = [CAMetalLayer layer];
    layer.device = MTLCreateSystemDefaultDevice();
    layer.framebufferOnly = NO;
    layer.pixelFormat = format;
    layer.displaySyncEnabled = NO;
    layer.maximumDrawableCount = 2;
    layer.drawableSize = size;
    layer.frame = window.contentView.bounds;
    window.contentView.wantsLayer = YES;
    window.contentView.layer = layer;
    [window makeKeyAndOrderFront:nil];
    fx_framegen_configure(layer, window, 42);
    *shown = window;
    return layer;
}

static CAMetalLayer *testLayer(NSWindow **shown, MTLPixelFormat format) {
    return sizedLayer(shown, format, CGSizeMake(640, 360));
}

// One DXMT frame: wait, take a drawable, submit it.
static BOOL submitScene(CAMetalLayer *layer, id<MTLCommandQueue> queue, SceneFrame frame) {
    @autoreleasepool {
        id<FXFramePresenting> generator = fx_framegen_for_layer(layer);
        [generator waitForSlot];
        id<CAMetalDrawable> drawable = [generator nextFrame:layer] ?: [layer nextDrawable];
        assert(drawable);
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        [Scene.shared draw:frame into:drawable.texture buffer:cb];
        BOOL taken = [generator submitDrawable:drawable buffer:cb duration:0 bypass:NO];
        if (!taken) [cb presentDrawable:drawable];
        [cb commit];
        [[NSRunLoop currentRunLoop] runUntilDate:NSDate.date];
        return taken;
    }
}

static BOOL gameFrame(CAMetalLayer *layer, id<MTLCommandQueue> queue, unsigned i) {
    return submitScene(layer, queue, sceneFrame(i, 12));
}

// A game without a limit of its own (Boltgun drew 90 fps): held to half the refresh and interpolated on a
// 120 Hz screen, left alone on a 60 Hz one.
static void testFastGame(void) {
    NSWindow *window;
    CAMetalLayer *layer = testLayer(&window, MTLPixelFormatRGB10A2Unorm);
    id<MTLCommandQueue> queue = [layer.device newCommandQueue];
    double hz = window.screen.maximumFramesPerSecond, cap = fx_framegen_cap(hz);
    unsigned i = 0, taken = 0;
    for (double end = CACurrentMediaTime() + 1; CACurrentMediaTime() < end;) {
        gameFrame(layer, queue, i++);
        if (!cap) [NSThread sleepForTimeInterval:1 / hz];
    }
    fx_framegen_status(layer);
    unsigned first = i;
    for (double end = CACurrentMediaTime() + 2; CACurrentMediaTime() < end;) {
        taken += gameFrame(layer, queue, i++);
        if (!cap) [NSThread sleepForTimeInterval:1 / hz];
    }
    FXFrameGenStatus status = fx_framegen_status(layer);
    fprintf(stderr, "fast game: %.1f fps, state %ld, taken %u of %u\n", status.fps, (long)status.state, taken, i - first);
    if (cap) {
        assert(status.state == FXFrameGenStateOn && taken == i - first);
        assert(status.fps > cap * 0.95 && status.fps < cap * 1.03);
    } else assert(status.state == FXFrameGenStateTooFast && taken == 0);
    [window orderOut:nil];
}

// Early frames now and then must not restart the interpolation.
static void testUnevenGame(void) {
    NSWindow *window;
    CAMetalLayer *layer = testLayer(&window, MTLPixelFormatBGRA8Unorm);
    id<MTLCommandQueue> queue = [layer.device newCommandQueue];
    double interval = 2.2 / window.screen.maximumFramesPerSecond;
    for (unsigned i = 0; i < 120; ++i) {
        BOOL taken = gameFrame(layer, queue, i);
        if (i > 10) assert(taken);
        [NSThread sleepForTimeInterval:i % 12 < 3 ? interval * 0.3 : interval];
    }
    [window orderOut:nil];
}

// What the generator puts on the screen, seen from its own queue right after it commits a present.
static void (^onPresent)(id<MTLTexture> image, BOOL generated, id<MTLCommandQueue> queue);
static void (*presentFrame)(id, SEL, id<MTLTexture>, CAMetalLayer *, double, BOOL, unsigned, id);
static void observedPresent(id self, SEL cmd, id<MTLTexture> image, CAMetalLayer *layer, double time, BOOL generated,
                            unsigned ticket, id presented) {
    presentFrame(self, cmd, image, layer, time, generated, ticket, presented);
    if (onPresent) onPresent(image, generated, object_getIvar(self, class_getInstanceVariable([self class], "queue")));
}
static void observePresents(void) {
    if (presentFrame) return;
    Method method = class_getInstanceMethod(NSClassFromString(@"FXFrameGenerator"),
        NSSelectorFromString(@"present:layer:time:generated:revision:presented:"));
    assert(method);
    presentFrame = (void *)method_setImplementation(method, (IMP)observedPresent);
}

// Command buffers of about so many ms of GPU time, mostly pixels: a game that keeps the GPU busy.
static id<MTLCommandBuffer> (^busyWork(id<MTLCommandQueue> queue, double wanted))(void) {
    id<MTLDevice> device = queue.device;
    id<MTLLibrary> library = [device newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal;"
        "vertex float4 corner(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }"
        "fragment float4 burn(float4 p [[position]], constant uint &n [[buffer(0)]])"
        "{ float x = p.x + p.y; for (uint k = 0; k < n; ++k) x = sin(x) + 1; return x; }" options:nil error:nil];
    MTLRenderPipelineDescriptor *desc = [MTLRenderPipelineDescriptor new];
    desc.vertexFunction = [library newFunctionWithName:@"corner"];
    desc.fragmentFunction = [library newFunctionWithName:@"burn"];
    desc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    id<MTLRenderPipelineState> burn = [device newRenderPipelineStateWithDescriptor:desc error:nil];
    MTLTextureDescriptor *target = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
        width:1920 height:1080 mipmapped:NO];
    target.usage = MTLTextureUsageRenderTarget;
    target.storageMode = MTLStorageModePrivate;
    id<MTLTexture> picture = [device newTextureWithDescriptor:target];
    __block uint32_t loops = 40;
    enum { PASSES = 6 };
    id<MTLCommandBuffer> (^work)(void) = ^{
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        for (int i = 0; i < PASSES; ++i) {
            MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
            pass.colorAttachments[0].texture = picture;
            pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
            pass.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:pass];
            [enc setRenderPipelineState:burn];
            [enc setFragmentBytes:&loops length:4 atIndex:0];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
        }
        return cb;
    };
    for (int i = 0; i < 6; ++i) {
        id<MTLCommandBuffer> cb = work();
        [cb commit];
        [cb waitUntilCompleted];
        double ms = (cb.GPUEndTime - cb.GPUStartTime) * 1000;
        loops = (uint32_t)fmin(fmax(loops * wanted / fmax(ms, 0.1), 10), 1e6);
    }
    return work;
}

// Two frames ahead at most: the generator may not cost the game its frame rate.
static double busyRate(BOOL generate) {
    NSWindow *window;
    CAMetalLayer *layer = testLayer(&window, MTLPixelFormatBGRA8Unorm);
    if (!generate) fx_framegen_configure(layer, nil, 0);
    id<MTLCommandQueue> queue = [layer.device newCommandQueue];
    id<MTLCommandBuffer> (^work)(void) = busyWork(queue, 18);
    dispatch_semaphore_t ahead = dispatch_semaphore_create(2);
    unsigned frames = 0;
    double from = 0;
    for (double start = CACurrentMediaTime(); CACurrentMediaTime() < start + 3;) {
        if (!from && CACurrentMediaTime() > start + 1) { from = CACurrentMediaTime(); frames = 0; }
        dispatch_semaphore_wait(ahead, DISPATCH_TIME_FOREVER);
        id<MTLCommandBuffer> cb = work();
        [cb addCompletedHandler:^(id<MTLCommandBuffer> done) { dispatch_semaphore_signal(ahead); }];
        [cb commit];
        gameFrame(layer, queue, frames++);
    }
    double rate = frames / (CACurrentMediaTime() - from);
    if (generate) assert(fx_framegen_status(layer).state == FXFrameGenStateOn);
    [window orderOut:nil];
    return rate;
}

// A DXMT game that could draw 90 fps (Boltgun): it takes its drawable early and keeps it until the GPU has drawn the
// frame, up to three frames ahead. Held to 60, the screen must still get 120. With vsync the worker spaces the frames
// itself: after a hitch it must catch up, not stay a frame behind for good.
static void testLoadedGame(double vsync) {
    NSWindow *window;
    CAMetalLayer *layer = testLayer(&window, MTLPixelFormatRGB10A2Unorm);
    double cap = fx_framegen_cap(window.screen.maximumFramesPerSecond);
    if (!cap) return;
    observePresents();
    static atomic_uint made, real;
    onPresent = ^(id<MTLTexture> image, BOOL generated, id<MTLCommandQueue> its) { atomic_fetch_add(generated ? &made : &real, 1); };
    id<MTLCommandQueue> queue = [layer.device newCommandQueue];
    id<MTLCommandBuffer> (^work)(void) = busyWork(queue, 11);
    dispatch_semaphore_t ahead = dispatch_semaphore_create(3);
    BOOL counted = NO;
    unsigned n = 0;
    for (double start = CACurrentMediaTime(), now; (now = CACurrentMediaTime()) < start + 5;) @autoreleasepool {
        if (!counted && now > start + 1) { counted = YES; atomic_store(&made, 0); atomic_store(&real, 0); }
        dispatch_semaphore_wait(ahead, DISPATCH_TIME_FOREVER);
        id<FXFramePresenting> generator = fx_framegen_for_layer(layer);
        [generator waitForSlot];
        id<CAMetalDrawable> drawable = [generator nextFrame:layer] ?: [layer nextDrawable];
        assert(drawable);
        id<MTLCommandBuffer> cb = work();
        if (vsync && n % 60 == 59) for (int i = 0; i < 2; ++i) [work() commit]; // too short to fill the queue
        [Scene.shared draw:sceneFrame(n++, 12) into:drawable.texture buffer:cb];
        if (![generator submitDrawable:drawable buffer:cb duration:vsync bypass:NO]) [cb presentDrawable:drawable];
        [cb addCompletedHandler:^(id<MTLCommandBuffer> done) { dispatch_semaphore_signal(ahead); }];
        [cb commit];
        [[NSRunLoop currentRunLoop] runUntilDate:NSDate.date];
    }
    onPresent = nil;
    double shown = fx_framegen_status(layer).shown; // what the system says it put on the screen
    double reals = atomic_load(&real) / 4.0, generated = atomic_load(&made) / 4.0;
    fprintf(stderr, "loaded game%s: %.0f real and %.0f generated frames a second, %.0f on the screen\n",
        vsync ? " with vsync and hitches" : "", reals, generated, shown);
    if (window.occlusionState & NSWindowOcclusionStateVisible) assert(shown > cap * 1.5);
    assert(reals > cap * 0.75 && generated > cap * 0.75);
    [window orderOut:nil];
}

// Generation turned off, or the picture resized, while the game draws into a frame of the generator's: that frame still
// reaches the screen or is dropped, and the next one is a drawable again.
static void testStandIn(void) {
    NSWindow *window;
    CAMetalLayer *layer = testLayer(&window, MTLPixelFormatBGRA8Unorm);
    id<MTLCommandQueue> queue = [layer.device newCommandQueue];
    assert(![fx_framegen_for_layer(layer) nextFrame:layer]); // nothing taken yet
    for (int change = 0; change < 3; ++change) {
        for (unsigned i = 0; i < 20; ++i) gameFrame(layer, queue, i);
        id<CAMetalDrawable> frame = [fx_framegen_for_layer(layer) nextFrame:layer];
        assert(frame && ![frame isKindOfClass:NSClassFromString(@"CAMetalDrawable")] && frame.texture.width == layer.drawableSize.width);
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        [Scene.shared draw:sceneFrame(20, 12) into:frame.texture buffer:cb];
        if (change == 0) fx_framegen_configure(layer, nil, 0);
        if (change == 1) layer.drawableSize = CGSizeMake(800, 450);
        assert([fx_framegen_for_drawable(frame) submitDrawable:frame buffer:cb duration:0 bypass:change == 2]);
        [cb commit];
        [cb waitUntilCompleted];
        assert(cb.status == MTLCommandBufferStatusCompleted);
        if (change != 1) assert(![fx_framegen_for_layer(layer) nextFrame:layer]);
        if (change == 0) fx_framegen_configure(layer, window, 42);
    }
    [window orderOut:nil];
}

static void testBusyGame(void) {
    double alone = busyRate(NO), generating = busyRate(YES);
    fprintf(stderr, "busy game: %.1f fps alone, %.1f generating\n", alone, generating);
    assert(generating > alone * 0.85);
}

// The same game drawn by gamescope (CS2 on Vulkan): its frames arrive finished and the launcher copies them, waiting
// and trying again as Renderer does. With the rate measured on the frames taken, a third of them never came out.
static void testBusyScanout(void) {
    NSWindow *window;
    CAMetalLayer *layer = testLayer(&window, MTLPixelFormatBGRA8Unorm);
    // The launcher's own layer, synced until it gets a generator.
    fx_framegen_configure(layer, nil, 0);
    layer.displaySyncEnabled = YES;
    layer.maximumDrawableCount = 3;
    fx_framegen_configure(layer, window, 42);
    assert(!layer.displaySyncEnabled);
    id<MTLCommandQueue> game = [layer.device newCommandQueue], launcher = [layer.device newCommandQueue];
    id<MTLCommandBuffer> (^work)(void) = busyWork(game, 18);
    __block atomic_uint flushed = 0;
    __block atomic_bool stop = false;
    atomic_uint *flushes = &flushed;
    atomic_bool *ended = &stop;
    dispatch_semaphore_t ahead = dispatch_semaphore_create(2), done = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        while (!atomic_load(ended)) @autoreleasepool {
            dispatch_semaphore_wait(ahead, DISPATCH_TIME_FOREVER);
            id<MTLCommandBuffer> cb = work();
            [cb addCompletedHandler:^(id<MTLCommandBuffer> finished) {
                atomic_fetch_add(flushes, 1);
                dispatch_semaphore_signal(ahead);
            }];
            [cb commit];
        }
        id<MTLCommandBuffer> last = [game commandBuffer];
        [last commit];
        [last waitUntilCompleted];
        dispatch_semaphore_signal(done);
    });
    unsigned seen = 0, arrived = 0, taken = 0;
    BOOL pending = NO;
    __block double latency = 0;
    __block unsigned shown = 0;
    double arrivedAt = 0;
    double start = CACurrentMediaTime(), retry = 0, now;
    while ((now = CACurrentMediaTime()) < start + 4) @autoreleasepool {
        BOOL counted = now > start + 1;
        unsigned flushes = atomic_load(&flushed);
        if (flushes != seen) {
            seen = flushes;
            pending = YES;
            arrivedAt = now;
            fx_framegen_scanout_arrived(layer);
            arrived += counted;
        }
        if (pending && now >= retry) {
            double delay = fx_framegen_scanout_delay(layer);
            if (delay > 0) retry = now + delay;
            else {
                id<MTLCommandBuffer> cb = [launcher commandBuffer];
                FXFrameGenResult result = fx_framegen_scanout(layer, cb, 0.0162, ^(id<MTLTexture> target) {
                    [Scene.shared draw:sceneFrame(seen, 12) into:target buffer:cb];
                }, ^(double at) {
                    if (at == 0) return; // dropped
                    dispatch_async(dispatch_get_main_queue(), ^{ latency += at - arrivedAt; ++shown; });
                });
                if (result == FXFrameGenResultBusy) retry = now + 0.004;
                else {
                    assert(result == FXFrameGenResultTaken);
                    [cb commit];
                    pending = NO;
                    taken += counted;
                }
            }
        }
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.0005]];
    }
    atomic_store(&stop, true);
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    fprintf(stderr, "busy scanout: %u of %u frames shown in 3 s, %.0f ms after they arrived\n", taken, arrived,
        1000 * latency / MAX(shown, 1));
    assert(taken > arrived * 0.85);
    fx_framegen_configure(layer, nil, 0);
    assert(layer.displaySyncEnabled && layer.maximumDrawableCount == 3);
    [window orderOut:nil];
}

static void testRefusedFormat(void) {
    NSWindow *window;
    CAMetalLayer *layer = testLayer(&window, MTLPixelFormatBGRA8Unorm_sRGB);
    id<MTLCommandQueue> queue = [layer.device newCommandQueue];
    for (unsigned i = 0; i < 10; ++i) assert(!gameFrame(layer, queue, i));
    assert(fx_framegen_status(layer).state == FXFrameGenStateFormat);
    [window orderOut:nil];
}

enum { SCENE_W = 1280, SCENE_H = 720, AROUND_HUD = REGIONS, AROUND_OBJECTS, AREAS };
typedef struct { uint8_t c[3]; } Pixel;

// 8-bit picture of any of the formats. Linear float is gamma-encoded and clipped at SDR white; HDR10 keeps its signal.
static Pixel *decode(const void *bytes, MTLPixelFormat format, unsigned count) {
    Pixel *out = malloc(count * sizeof(Pixel));
    for (unsigned i = 0; i < count; ++i) {
        if (format == MTLPixelFormatBGRA8Unorm) {
            const uint8_t *p = (const uint8_t *)bytes + i * 4;
            out[i] = (Pixel){{ p[2], p[1], p[0] }};
        } else if (format == MTLPixelFormatRGB10A2Unorm) {
            uint32_t v = ((const uint32_t *)bytes)[i];
            out[i] = (Pixel){{ (v & 1023) >> 2, (v >> 10 & 1023) >> 2, (v >> 20 & 1023) >> 2 }};
        } else {
            const __fp16 *p = (const __fp16 *)bytes + i * 4;
            for (int k = 0; k < 3; ++k) out[i].c[k] = (uint8_t)lrintf(255 * powf(fminf(fmaxf(p[k], 0), 1), 1 / 2.2f));
        }
    }
    return out;
}

static void savePNG(NSString *path, const Pixel *pixels, unsigned width, unsigned height) {
    uint8_t *planes[1] = { (uint8_t *)pixels };
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:planes pixelsWide:width pixelsHigh:height
        bitsPerSample:8 samplesPerPixel:3 hasAlpha:NO isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace
        bytesPerRow:width * 3 bitsPerPixel:24];
    assert([[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:path atomically:YES]);
}

static Pixel *renderScene(id<MTLCommandQueue> queue, SceneFrame frame, MTLPixelFormat format) {
    @autoreleasepool {
        MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
            width:SCENE_W height:SCENE_H mipmapped:NO];
        desc.usage = MTLTextureUsageRenderTarget;
        desc.storageMode = MTLStorageModeShared;
        id<MTLTexture> target = [queue.device newTextureWithDescriptor:desc];
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        [Scene.shared draw:frame into:target buffer:cb];
        [cb commit];
        [cb waitUntilCompleted];
        unsigned bytes = format == MTLPixelFormatRGBA16Float ? 8 : 4;
        NSMutableData *data = [NSMutableData dataWithLength:SCENE_W * SCENE_H * bytes];
        [target getBytes:data.mutableBytes bytesPerRow:SCENE_W * bytes fromRegion:MTLRegionMake2D(0, 0, SCENE_W, SCENE_H) mipmapLevel:0];
        return decode(data.bytes, format, SCENE_W * SCENE_H);
    }
}

// Background pixels near a region: where an interpolator smears what it cannot tell apart.
static void markAround(uint8_t *areas, uint8_t region, uint8_t mark, int reach) {
    uint8_t *near = calloc(SCENE_W * SCENE_H, 1);
    for (int y = 0; y < SCENE_H; ++y)
        for (int x = 0; x < SCENE_W; ++x)
            if (areas[y * SCENE_W + x] == region)
                for (int dx = -reach; dx <= reach; ++dx)
                    if (x + dx >= 0 && x + dx < SCENE_W) near[y * SCENE_W + x + dx] = 1;
    for (int y = 0; y < SCENE_H; ++y)
        for (int x = 0; x < SCENE_W; ++x)
            for (int dy = -reach; areas[y * SCENE_W + x] == REGION_BACKGROUND && dy <= reach; ++dy)
                if (y + dy >= 0 && y + dy < SCENE_H && near[(y + dy) * SCENE_W + x]) areas[y * SCENE_W + x] = mark;
    free(near);
}

static int difference(Pixel a, Pixel b) {
    int worst = 0;
    for (int k = 0; k < 3; ++k) worst = MAX(worst, abs(a.c[k] - b.c[k]));
    return worst;
}

// Details at 3x: a row for each place, columns previous, generated, true middle, next.
static void saveSheet(NSString *path, Pixel *const pictures[4]) {
    enum { W = 150, H = 90, SCALE = 3, PLACES = 7, GAP = 6 };
    static const int places[PLACES][2] = { {24, 24}, {SCENE_W - 159, 24}, {SCENE_W / 2 - W / 2, SCENE_H / 2 - H / 2},
        {SCENE_W / 2 - W / 2, SCENE_H / 2 - H / 2 + 70}, {20, SCENE_H - 100}, {SCENE_W - W - 10, SCENE_H - H - 4}, {232, 171} };
    unsigned width = 4 * (W * SCALE + GAP), height = PLACES * (H * SCALE + GAP);
    Pixel *sheet = calloc(width * height, sizeof(Pixel));
    for (int p = 0; p < PLACES; ++p)
        for (int c = 0; c < 4; ++c)
            for (int y = 0; y < H * SCALE; ++y)
                for (int x = 0; x < W * SCALE; ++x)
                    sheet[(p * (H * SCALE + GAP) + y) * width + c * (W * SCALE + GAP) + x] =
                        pictures[c][(places[p][1] + y / SCALE) * SCENE_W + places[p][0] + x / SCALE];
    savePNG(path, sheet, width, height);
    free(sheet);
}

// Runs the scene through the generator, holds each generated frame against the true one and, given a directory, saves the
// pictures.
static void testArtifacts(NSString *directory, const char *kind, int pan) {
    MTLPixelFormat format = !strcmp(kind, "float") ? MTLPixelFormatRGBA16Float :
        !strcmp(kind, "bgra8") ? MTLPixelFormatBGRA8Unorm : MTLPixelFormatRGB10A2Unorm;
    uint32_t encoding = !strcmp(kind, "float") ? 1 : !strcmp(kind, "pq") ? 2 : 0;
    unsigned bytes = format == MTLPixelFormatRGBA16Float ? 8 : 4;
    if (directory) [NSFileManager.defaultManager createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:nil];
    observePresents();
    NSWindow *window;
    CAMetalLayer *layer = sizedLayer(&window, format, CGSizeMake(SCENE_W, SCENE_H));
    window.title = [NSString stringWithFormat:@"Frame generation: artifacts, pan %d", pan];
    if (encoding) {
        CGColorSpaceRef space = CGColorSpaceCreateWithName(encoding == 1 ? kCGColorSpaceExtendedLinearSRGB : kCGColorSpaceITUR_2100_PQ);
        layer.colorspace = space;
        layer.wantsExtendedDynamicRangeContent = YES;
        CGColorSpaceRelease(space);
    }
    id<MTLDevice> device = layer.device;
    id<MTLCommandQueue> queue = [device newCommandQueue];
    NSMutableArray<id<MTLBuffer>> *images = [NSMutableArray new]; // on the generator's worker until it is idle
    NSMutableArray<NSNumber *> *generatedFlags = [NSMutableArray new];
    __block id<MTLCommandBuffer> last;
    __block unsigned seen = 0;
    onPresent = ^(id<MTLTexture> image, BOOL generated, id<MTLCommandQueue> its) {
        if (++seen < 32 || images.count >= 40) return;
        // A real frame only says which one it is: the code in its corner.
        MTLSize size = generated ? MTLSizeMake(SCENE_W, SCENE_H, 1) : MTLSizeMake(CODE_CELL * CODE_BITS, 1, 1);
        id<MTLBuffer> copy = [device newBufferWithLength:size.width * size.height * bytes options:MTLResourceStorageModeShared];
        id<MTLCommandBuffer> cb = [its commandBuffer];
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        [blit copyFromTexture:image sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, generated ? 0 : SCENE_H - 2, 0)
            sourceSize:size toBuffer:copy destinationOffset:0 destinationBytesPerRow:size.width * bytes
            destinationBytesPerImage:size.width * size.height * bytes];
        [blit endEncoding];
        [cb commit];
        last = cb;
        [images addObject:copy];
        [generatedFlags addObject:@(generated)];
    };
    enum { FIRST = 62, COUNT = 44 }; // the ball and the crate meet at 86
    for (unsigned n = FIRST; n < FIRST + COUNT; ++n) {
        SceneFrame frame = sceneFrame(n, pan);
        frame.encoding = encoding;
        assert(submitScene(layer, queue, frame));
        [NSThread sleepForTimeInterval:0.01];
    }
    [NSThread sleepForTimeInterval:0.4];
    onPresent = nil;
    [last waitUntilCompleted];

    double error[AREAS] = {0}, repeated[AREAS] = {0}, bad[AREAS] = {0}, pixels[AREAS] = {0};
    unsigned compared = 0;
    int before = -1;
    for (NSUInteger i = 0; i + 1 < images.count; ++i) {
        int (^code)(NSUInteger) = ^(NSUInteger at) {
            Pixel *cells = decode(images[at].contents, format, CODE_CELL * CODE_BITS);
            int value = 0;
            for (int b = 0; b < CODE_BITS; ++b) value |= (cells[b * CODE_CELL + 1].c[1] > 80) << b;
            free(cells);
            return value;
        };
        if (!generatedFlags[i].boolValue) { before = code(i); continue; }
        if (before < 0 || generatedFlags[i + 1].boolValue) continue;
        int after = code(i + 1);
        assert(after == before + 1); // the generated frame lies between its two neighbours
        SceneFrame frames[3] = { sceneFrame(before, pan), sceneFrame(before + 0.5, pan), sceneFrame(after, pan) };
        for (int k = 0; k < 3; ++k) frames[k].encoding = encoding;
        Pixel *previous = renderScene(queue, frames[0], format), *truth = renderScene(queue, frames[1], format);
        Pixel *next = renderScene(queue, frames[2], format), *made = decode(images[i].contents, format, SCENE_W * SCENE_H);
        frames[1].mask = 1;
        Pixel *mask = renderScene(queue, frames[1], MTLPixelFormatBGRA8Unorm);
        uint8_t *areas = malloc(SCENE_W * SCENE_H);
        for (unsigned p = 0; p < SCENE_W * SCENE_H; ++p) areas[p] = mask[p].c[0];
        markAround(areas, REGION_HUD, AROUND_HUD, 6);
        markAround(areas, REGION_OBJECTS, AROUND_OBJECTS, 16);
        Pixel *map = calloc(SCENE_W * SCENE_H, sizeof(Pixel));
        for (unsigned p = 0; p < SCENE_W * SCENE_H; ++p) {
            // The counters and the code change between the neighbours; either value is right.
            int d = difference(made[p], truth[p]);
            if (areas[p] == REGION_HUD) d = MIN(d, difference(made[p], next[p]));
            error[areas[p]] += d;
            repeated[areas[p]] += difference(previous[p], truth[p]);
            bad[areas[p]] += d > 40;
            ++pixels[areas[p]];
            uint8_t shade = MIN(255, d * 3);
            map[p] = (Pixel){{ shade, shade, shade }};
        }
        if (directory && before == 85) {
            NSString *stem = [directory stringByAppendingPathComponent:[NSString stringWithFormat:@"%s-pan%02d-%03d", kind, pan, before]];
            Pixel *all[4] = { previous, made, truth, next };
            NSArray *names = @[@"1-previous", @"2-generated", @"3-true", @"4-next"];
            for (int k = 0; k < 4; ++k)
                savePNG([NSString stringWithFormat:@"%@-%@.png", stem, names[k]], all[k], SCENE_W, SCENE_H);
            savePNG([stem stringByAppendingString:@"-5-error.png"], map, SCENE_W, SCENE_H);
            saveSheet([stem stringByAppendingString:@"-details.png"], all);
        }
        ++compared;
        free(previous); free(truth); free(next); free(made); free(mask); free(areas); free(map);
    }
    [window orderOut:nil];
    assert(compared > 8);
    static const char *names[AREAS] = { "background", "thin lines", "objects", "HUD", "around HUD", "around objects" };
    printf("%s, pan %d px a frame, %u generated frames (error against the true frame, of 255)\n", kind, pan, compared);
    for (int a = 0; a < AREAS; ++a)
        printf("  %-15s generated %5.1f  previous frame repeated %5.1f  wrong pixels %4.1f%%\n", names[a],
            error[a] / pixels[a], repeated[a] / pixels[a], 100 * bad[a] / pixels[a]);
    fflush(stdout);
    // Thin lines and uncovered background do break, the interpolator has no depth or motion to go by. At a moderate
    // speed the picture as a whole must follow the camera and the HUD must stay in place.
    if (pan <= 12) {
        assert(error[REGION_BACKGROUND] < repeated[REGION_BACKGROUND] * 0.5);
        assert(error[REGION_OBJECTS] < repeated[REGION_OBJECTS] * 0.7);
        assert(bad[REGION_HUD] < pixels[REGION_HUD] * 0.01);
    }
}

// The scene in a window. Space: generation on or off; arrows: camera speed; 3 and 6: game at 30 or 60 fps; q: quit.
static void watch(void) {
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    observePresents();
    NSWindow *window;
    CAMetalLayer *layer = sizedLayer(&window, MTLPixelFormatBGRA8Unorm, CGSizeMake(SCENE_W, SCENE_H));
    [window center];
    [NSApp finishLaunching];
    [NSApp activate];
    id<MTLCommandQueue> queue = [layer.device newCommandQueue];
    static atomic_uint shown;
    onPresent = ^(id<MTLTexture> image, BOOL generated, id<MTLCommandQueue> its) { atomic_fetch_add(&shown, 1); };
    BOOL generate = YES, quit = NO;
    int pan = 12, fps = 60;
    unsigned frames = 0;
    double due = CACurrentMediaTime(), camera = 0, shownSince = due;
    for (double started = due; !quit;) {
        @autoreleasepool {
            for (NSEvent *event; (event = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:nil inMode:NSDefaultRunLoopMode dequeue:YES]);) {
                if (event.type != NSEventTypeKeyDown) { [NSApp sendEvent:event]; continue; }
                switch (event.keyCode) { // the same keys in every layout
                case kVK_Space:
                    generate = !generate;
                    fx_framegen_configure(layer, generate ? window : nil, generate ? 42 : 0);
                    break;
                case kVK_LeftArrow: case kVK_DownArrow: pan = MAX(0, pan - 4); break;
                case kVK_RightArrow: case kVK_UpArrow: pan = MIN(80, pan + 4); break;
                case kVK_ANSI_3: fps = 30; break;
                case kVK_ANSI_6: fps = 60; break;
                case kVK_ANSI_Q: case kVK_Escape: quit = YES; break;
                }
            }
            if (!window.visible) quit = YES;
            double now = CACurrentMediaTime();
            if (due > now) [NSThread sleepForTimeInterval:due - now];
            due = fmax(due + 1.0 / fps, now);
            SceneFrame frame = sceneFrame((due - started) * 60, 0);
            camera += pan * 60.0 / fps;
            frame.camera = fmod(camera, 1e6);
            if (!submitScene(layer, queue, frame)) atomic_fetch_add(&shown, 1);
            ++frames;
            if (now - shownSince >= 1) {
                window.title = [NSString stringWithFormat:@"Generation %@ - game %.0f fps, shown %.0f fps, pan %d  [space, arrows, 3/6, q]",
                    generate ? @"ON" : @"OFF", frames / (now - shownSince), atomic_exchange(&shown, 0) / (now - shownSince), pan];
                frames = 0;
                shownSince = now;
            }
        }
    }
    onPresent = nil;
    [window orderOut:nil];
}

static void testWindow(BOOL scanout, MTLPixelFormat format, CFStringRef hdr) {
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
    if (hdr) {
        CGColorSpaceRef space = CGColorSpaceCreateWithName(hdr);
        layer.colorspace = space;
        CGColorSpaceRelease(space);
    }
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
            layer.wantsExtendedDynamicRangeContent = hdr && i >= 70; // a game turning HDR on
            if (i == 110) fx_framegen_configure(layer, nil, 0);
            if (i == 115) fx_framegen_configure(layer, window, 43);
            id<MTLCommandBuffer> cb = [gameQueue commandBuffer];
            void (^draw)(id<MTLTexture>) = ^(id<MTLTexture> target) {
                SceneFrame frame = sceneFrame(i, 12);
                frame.encoding = !hdr ? 0 : format == MTLPixelFormatRGBA16Float ? 1 : i >= 70 ? 2 : 0;
                [Scene.shared draw:frame into:target buffer:cb];
            };
            BOOL taken;
            if (scanout) fx_framegen_scanout_arrived(layer);
            id<CAMetalDrawable> drawable = nil;
            if (scanout) {
                if (i == 95) fx_framegen_invalidate(layer); // plain window redraw
                taken = i != 95 && FXFrameGenResultTaken == fx_framegen_scanout(layer, cb, 0, draw, ^(double at) {
                    dispatch_async(dispatch_get_main_queue(), ^{ ++completed; });
                });
            } else {
                drawable = [layer nextDrawable];
                assert(drawable);
                draw(drawable.texture);
                taken = [fx_framegen_for_layer(layer) submitDrawable:drawable buffer:cb duration:0 bypass:i == 95];
            }
            if (i == 45 || i == 95 || (i >= 110 && i < 115))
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
    if (scanout) assert(completed > 0 && completed <= 138); // all but the refused ones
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
        if (argc < 2) return 0;
        NSString *mode = @(argv[1]);
        if (![@[@"window", @"scanout", @"loaded", @"artifacts", @"watch"] containsObject:mode]) return 0;
        if (@available(macOS 26, *)) {
            id<MTLDevice> device = MTLCreateSystemDefaultDevice();
            if (![MTLFXFrameInterpolatorDescriptor supportsDevice:device]) return 77;
            if ([mode isEqual:@"loaded"]) { testLoadedGame(1 / 59.94); return 0; }
            if ([mode isEqual:@"watch"]) { watch(); return 0; }
            if ([mode isEqual:@"artifacts"]) {
                if (argc < 3) { fprintf(stderr, "usage: artifacts DIR [bgra8|rgb10|pq|float]\n"); return 2; }
                [NSApplication sharedApplication];
                [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
                for (NSNumber *pan in @[@4, @12, @24, @60]) testArtifacts(@(argv[2]), argc > 3 ? argv[3] : "bgra8", pan.intValue);
                return 0;
            }
            setenv("WMTR_PRESENT_TRACE", "1", 1);
            testWindow(!strcmp(argv[1], "scanout"), MTLPixelFormatBGRA8Unorm, NULL);
            if (!strcmp(argv[1], "scanout")) { testBusyScanout(); return 0; }
            // Unreal Engine's D3D11 swap chain (Boltgun): it was refused, and nothing said so
            testWindow(NO, MTLPixelFormatRGB10A2Unorm, NULL);
            testWindow(NO, MTLPixelFormatRGB10A2Unorm, kCGColorSpaceITUR_2100_PQ);
            testWindow(NO, MTLPixelFormatRGBA16Float, kCGColorSpaceExtendedLinearSRGB);
            testArtifacts(nil, "bgra8", 12);
            testArtifacts(nil, "pq", 12);
            testFastGame();
            testUnevenGame();
            testBusyGame();
            testLoadedGame(0);
            testLoadedGame(1 / 59.94);
            testStandIn();
            testRefusedFormat();
            return 0;
        }
        return 77;
    }
}
