// A procedural game picture for the frame generation test: a camera pan over a detailed street, objects that cross and
// hide each other, thin lines, and a fixed HUD on top. Being a function of time it also gives the true frame between
// two others, to hold a generated one against.
#import <AppKit/AppKit.h>
#import <Metal/Metal.h>

typedef struct {
    float size[2];
    float camera;     // pixels
    float seconds;    // of the objects
    float health;
    uint32_t ammo;
    uint32_t code;    // frame number, drawn as 16 cells in the lower left corner
    uint32_t mask;    // draw the region of each pixel instead
    uint32_t encoding; // 0 SDR, 1 linear scRGB, 2 HDR10
} SceneFrame;
enum { REGION_BACKGROUND, REGION_LINES, REGION_OBJECTS, REGION_HUD, REGIONS };
enum { CODE_CELL = 4, CODE_BITS = 16 };

static NSString *const sceneSource = @R"MSL(
#include <metal_stdlib>
using namespace metal;
struct Frame { packed_float2 size; float camera, seconds, health; uint ammo, code, mask, encoding; };
struct Hit { float3 color; float light; uint region; };
vertex float4 cover(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }

static float hash(float2 p) { p = fract(p * float2(0.1031, 0.1137)); p += dot(p, p.yx + 33.33); return fract((p.x + p.y) * p.x); }
static bool line(float d, float width) { return abs(d) < width * 0.5; }

static Hit world(float2 p, constant Frame &f, texture2d<float> sign) {
    float2 size = f.size;
    Hit h = { mix(float3(0.16, 0.20, 0.34), float3(0.72, 0.52, 0.42), p.y / (size.y * 0.6)), 0, 0 };
    // Skyline with lit windows: a repeating pattern, at 0.4 of the camera's speed.
    float2 far = float2(p.x + f.camera * 0.4, p.y);
    float house = floor(far.x / 96), top = size.y * (0.14 + 0.26 * hash(float2(house, 7)));
    if (p.y > top) {
        h.color = float3(0.10, 0.11, 0.16) + 0.05 * hash(float2(house, 3));
        float2 cell = float2(fmod(far.x, 96) / 12, (p.y - top) / 15), in = fract(cell);
        if (in.x > 0.3 && in.x < 0.8 && in.y > 0.3 && in.y < 0.75 && hash(floor(cell) + house * 17) > 0.55) {
            h.color = float3(1.0, 0.85, 0.5); h.light = 1;
        }
    }
    // Brick wall with a sign: fine texture at the camera's speed.
    float2 near = float2(p.x + f.camera, p.y);
    float wall = size.y * 0.56;
    if (p.y > wall) {
        float row = floor((p.y - wall) / 18);
        float2 brick = float2(near.x / 44 + 0.5 * fmod(row, 2), (p.y - wall) / 18), in = fract(brick);
        h.color = float3(0.46, 0.22, 0.16) * (0.7 + 0.6 * hash(floor(brick))) * (0.85 + 0.3 * hash(floor(near / 3)));
        if (in.x < 0.05 || in.y < 0.11) h.color = float3(0.62, 0.60, 0.56);
        h.light = 0; h.region = 0;
        float2 at = float2(fmod(near.x, 620) - 120, p.y - wall - 30);
        if (all(at >= 0) && at.x < sign.get_width() && at.y < sign.get_height()) h.color = sign.read(uint2(at)).rgb;
    }
    // Two wires and a wire fence, a pixel and a half wide.
    float wire = size.y * 0.30 + 14 * sin(near.x / 130);
    bool fence = p.y > size.y * 0.46 && p.y < size.y * 0.66 &&
        (line(fmod(near.x + p.y, 26) - 13, 1.6) || line(fmod(near.x - p.y + 4096, 26) - 13, 1.6));
    if (line(p.y - wire, 1.5) || line(p.y - wire - 22, 1.5) || fence) h = { float3(0.86, 0.88, 0.9) * (fence ? 0.8 : 0.2), 0, 1 };
    // A wheel of thin spokes, turning.
    float2 hub = p - size * float2(0.24, 0.30);
    float r = length(hub), turn = atan2(hub.y, hub.x) + f.seconds * 4;
    if (r < 62 && (r > 57 || abs(sin(turn * 4)) * r < 2.2)) h = { float3(0.95, 0.75, 0.15), 0, 1 };
    // A striped ball and a crate cross in the middle: the crate is in front.
    float swing = sin(f.seconds * 2.2) * size.x * 0.28;
    float2 ball = p - float2(size.x * 0.5 + swing, size.y * 0.47);
    if (length(ball) < size.y * 0.085)
        h = { fmod(ball.x + ball.y + 400, 16) < 8 ? float3(0.15, 0.75, 0.35) : float3(0.9, 0.95, 0.9), 0, 2 };
    float2 crate = p - float2(size.x * 0.5 - swing, size.y * 0.50);
    if (all(abs(crate) < size.y * 0.075)) {
        bool edge = any(abs(crate) > size.y * 0.075 - 4) || line(crate.x - crate.y, 5);
        h = { edge ? float3(0.25, 0.14, 0.05) : float3(0.78, 0.55, 0.28), 0, 2 };
    }
    // Lamp posts close to the camera, faster than everything they pass.
    float post = fmod(p.x + f.camera * 1.6, 760) - 380;
    if (abs(post) < 15) h = { float3(0.10, 0.12, 0.13) + 0.25 * saturate(1 - abs(post + 6) / 5), 0, 2 };
    return h;
}

static float3 pq(float3 nits) {
    float3 y = pow(saturate(nits / 10000), 0.1593017578125);
    return pow((0.8359375 + 18.8515625 * y) / (1 + 18.6875 * y), 78.84375);
}

fragment float4 street(float4 at [[position]], constant Frame &f [[buffer(0)]], texture2d<float> hud [[texture(0)]],
                       texture2d<float> digits [[texture(1)]], texture2d<float> sign [[texture(2)]]) {
    float2 size = f.size, p = at.xy;
    float3 color = 0;
    float light = 0;
    uint region = world(p, f, sign).region;
    for (int i = 0; i < 4; ++i) {
        Hit h = world(p + float2(i & 1 ? 0.25 : -0.25, i & 2 ? 0.25 : -0.25), f, sign);
        color += h.color / 4; light += h.light / 4;
    }
    // The HUD: exact pixels, never moving.
    uint2 px = uint2(p);
    float4 over = hud.read(px);
    float2 bar = p - float2(24, size.y - 40);
    if (all(bar >= 0) && bar.x < 200 && bar.y < 16) {
        bool frame = bar.x < 2 || bar.x >= 198 || bar.y < 2 || bar.y >= 14;
        over = float4(frame ? float3(1) : bar.x < 2 + 196 * f.health ? float3(0.85, 0.12, 0.10) : float3(0.08), 1);
    }
    uint cell = digits.get_width() / 10;
    int2 number = int2(px) - int2(int(size.x) - 24 - 3 * int(cell), int(size.y) - 24 - int(digits.get_height()));
    if (all(number >= 0) && number.x < 3 * int(cell) && number.y < int(digits.get_height())) {
        uint place = number.x / cell, digit = (place == 0 ? f.ammo / 100 : place == 1 ? f.ammo / 10 : f.ammo) % 10;
        float4 d = digits.read(uint2(digit * cell + number.x % cell, number.y));
        over = d + over * (1 - d.a);
    }
    if (over.a > 0) region = 3;
    color = over.rgb + color * (1 - over.a); light *= 1 - over.a;
    if (px.x < 64 && px.y >= uint(size.y) - 4) { color = (f.code >> (px.x / 4)) & 1; region = 3; light = 0; }
    if (f.mask) return float4(region / 255.0, 0, 0, 1);
    if (f.encoding == 1) color = pow(color, 2.2) * (1 + 5 * light);
    if (f.encoding == 2) color = pq(pow(color, 2.2) * 200 * (1 + 4 * light));
    return float4(color, 1);
}
)MSL";

@interface Scene : NSObject {
    id<MTLDevice> device;
    id<MTLLibrary> library;
    NSMutableDictionary<NSNumber *, id<MTLRenderPipelineState>> *pipelines;
    NSMutableDictionary<NSString *, id<MTLTexture>> *huds;
    id<MTLTexture> digits, sign;
}
+ (Scene *)shared;
- (void)draw:(SceneFrame)frame into:(id<MTLTexture>)target buffer:(id<MTLCommandBuffer>)buffer;
@end

@implementation Scene
+ (Scene *)shared {
    static Scene *scene;
    if (!scene) scene = [Scene new];
    return scene;
}

- (id<MTLTexture>)texture:(NSSize)size draw:(void (^)(void))draw {
    size_t width = size.width, height = size.height;
    NSMutableData *pixels = [NSMutableData dataWithLength:width * height * 4];
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef context = CGBitmapContextCreate(pixels.mutableBytes, width, height, 8, width * 4, space,
        (CGBitmapInfo)kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
    CGColorSpaceRelease(space);
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithCGContext:context flipped:NO];
    draw();
    [NSGraphicsContext restoreGraphicsState];
    CGContextRelease(context);
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
        width:width height:height mipmapped:NO];
    id<MTLTexture> texture = [device newTextureWithDescriptor:desc];
    [texture replaceRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0 withBytes:pixels.bytes bytesPerRow:width * 4];
    return texture;
}

static void text(NSString *string, CGFloat x, CGFloat y, CGFloat size, NSColor *color) {
    [string drawAtPoint:NSMakePoint(x, y) withAttributes:@{ NSForegroundColorAttributeName: color,
        NSFontAttributeName: [NSFont monospacedSystemFontOfSize:size weight:NSFontWeightSemibold] }];
}

- (instancetype)init {
    self = [super init];
    device = MTLCreateSystemDefaultDevice();
    NSError *error;
    library = [device newLibraryWithSource:sceneSource options:nil error:&error];
    if (!library) { fprintf(stderr, "%s\n", error.localizedDescription.UTF8String); abort(); }
    pipelines = [NSMutableDictionary new];
    huds = [NSMutableDictionary new];
    digits = [self texture:NSMakeSize(260, 40) draw:^{
        for (int i = 0; i < 10; ++i) text(@(i).stringValue, i * 26 + 2, -4, 36, NSColor.whiteColor);
    }];
    sign = [self texture:NSMakeSize(210, 46) draw:^{
        [[NSColor colorWithSRGBRed:0.05 green:0.30 blue:0.18 alpha:1] setFill];
        NSRectFill(NSMakeRect(0, 0, 210, 46));
        text(@"EXIT 24  2 km", 10, 10, 22, NSColor.whiteColor);
    }];
    return self;
}

- (id<MTLTexture>)hud:(NSSize)size {
    NSString *key = NSStringFromSize(size);
    if (huds[key]) return huds[key];
    return huds[key] = [self texture:size draw:^{
        CGFloat w = size.width, h = size.height;
        text(@"OBJECTIVE: reach the evacuation point", 24, h - 40, 15, NSColor.whiteColor);
        text(@"Hold E to open the gate  -  142 m", 24, h - 60, 12, [NSColor colorWithSRGBRed:1 green:0.85 blue:0.3 alpha:1]);
        text(@"HEALTH", 24, 44, 12, NSColor.whiteColor);
        text(@"AMMO", w - 140, 26, 14, NSColor.whiteColor);
        // Minimap: a translucent panel over the moving picture, with thin rings.
        [[NSColor colorWithSRGBRed:0 green:0.1 blue:0.15 alpha:0.5] setFill];
        [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(w - 144, h - 144, 120, 120)] fill];
        [[NSColor colorWithSRGBRed:0.4 green:0.9 blue:1 alpha:1] setStroke];
        for (int r = 20; r <= 60; r += 20)
            [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(w - 84 - r, h - 84 - r, 2 * r, 2 * r)] stroke];
        // Crosshair: one-pixel lines with a gap, and a dot.
        [[NSColor colorWithSRGBRed:0.2 green:1 blue:0.3 alpha:1] setFill];
        CGFloat x = floor(w / 2), y = floor(h / 2);
        for (NSValue *v in @[ @(NSMakeRect(x - 20, y, 14, 1)), @(NSMakeRect(x + 7, y, 14, 1)),
                              @(NSMakeRect(x, y - 20, 1, 14)), @(NSMakeRect(x, y + 7, 1, 14)), @(NSMakeRect(x, y, 1, 1)) ])
            NSRectFill(v.rectValue);
    }];
}

- (void)draw:(SceneFrame)frame into:(id<MTLTexture>)target buffer:(id<MTLCommandBuffer>)buffer {
    id<MTLRenderPipelineState> pipeline = pipelines[@(target.pixelFormat)];
    if (!pipeline) {
        MTLRenderPipelineDescriptor *desc = [MTLRenderPipelineDescriptor new];
        desc.vertexFunction = [library newFunctionWithName:@"cover"];
        desc.fragmentFunction = [library newFunctionWithName:@"street"];
        desc.colorAttachments[0].pixelFormat = target.pixelFormat;
        NSError *error;
        pipeline = pipelines[@(target.pixelFormat)] = [device newRenderPipelineStateWithDescriptor:desc error:&error];
        if (!pipeline) { fprintf(stderr, "%s\n", error.localizedDescription.UTF8String); abort(); }
    }
    frame.size[0] = target.width;
    frame.size[1] = target.height;
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = target;
    pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> enc = [buffer renderCommandEncoderWithDescriptor:pass];
    [enc setRenderPipelineState:pipeline];
    [enc setFragmentBytes:&frame length:sizeof frame atIndex:0];
    [enc setFragmentTexture:[self hud:NSMakeSize(target.width, target.height)] atIndex:0];
    [enc setFragmentTexture:digits atIndex:1];
    [enc setFragmentTexture:sign atIndex:2];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [enc endEncoding];
}
@end

// Frame n of a game at 60 fps whose camera pans by `pan` pixels a frame. A half n is the true picture in between; the
// counters step with whole frames.
static SceneFrame sceneFrame(double n, double pan) {
    unsigned whole = (unsigned)n;
    return (SceneFrame){ .camera = (float)(n * pan), .seconds = (float)(n / 60), .code = whole & 0xffff,
        .health = 0.35f + 0.6f * (float)(100 - whole % 100) / 100, .ammo = 240 - whole / 6 % 200 };
}
