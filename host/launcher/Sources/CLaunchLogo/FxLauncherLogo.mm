// Composite adapted from dnl-client/DnL/Assets/GamesShared/LaunchLogo/Plugins/iOS/FxLaunchLogo.mm
// @ d67dbcc60e. AppKit composites the merged bitmap above this dot-grid pass, so the
// exact same layer stays visible when the grid crossfades to the ambient backdrop.
#import "CLaunchLogo.h"

#include <simd/simd.h>

#include "FxLauncherLogoLayout.h"
#include "FxLaunchLogoGpuSimMetal.h"
#include "WordmarkImage.h"

namespace
{
struct Uniforms
{
    simd_float2 grid;
    simd_float2 cellsPerPixel;
    simd_float2 cellOffset;
    simd_float2 blastCell;
    float flash;
    float opacity;
};

NSString* const ShaderSource = @R"METAL(
#include <metal_stdlib>
using namespace metal;

struct Uniforms {
    float2 grid;
    float2 cellsPerPixel;
    float2 cellOffset;
    float2 blastCell;
    float flash;
    float opacity;
};

vertex float4 logoVertex(uint id [[vertex_id]]) {
    float2 p = float2((id << 1) & 2, id & 2);
    return float4(p * 2.0 - 1.0, 0.0, 1.0);
}

// Blue, like the ribbon backdrop the intro fades into: gas from ribbon cyan (cold) to ribbon violet
// (warm), letter dots and sparks near ice white so they read over the gas, a blue glow and flash.
constant float3 Cool = float3(0.30, 0.62, 1.00);
constant float3 Warm = float3(0.48, 0.46, 1.00);
constant float3 Spark = float3(0.72, 0.88, 1.00);
constant float3 LetterDot = float3(0.82, 0.91, 1.00);
constant float3 Glow = float3(0.16, 0.40, 1.00);
constant float3 FlashTint = float3(0.62, 0.80, 1.00);
constant float MeanDot = 0.0938;
constant float NearLod = 2.85;
constant float FarLod = 4.5;
constant float FlashCore = 30.0 / 8.5;
constant float FlashHalo = 250.0 / 8.5;
constant float FlashBloom = 50.0 / 8.5;

// Smooth out the mip footprint with five samples, once per cell rather than per output pixel.
float4 blurAt(texture2d<float> t, sampler s, float2 uv, float lod, float2 texel) {
    float2 o = texel * exp2(lod - 1.0) * 0.5;
    float l = lod - 1.0;
    return (t.sample(s, uv, level(l)) * 2.0
        + t.sample(s, uv + float2(o.x, o.y), level(l))
        + t.sample(s, uv + float2(-o.x, o.y), level(l))
        + t.sample(s, uv + float2(o.x, -o.y), level(l))
        + t.sample(s, uv + float2(-o.x, -o.y), level(l))) / 6.0;
}

kernel void logoGlow(texture2d<float> cellsB [[texture(0)]],
                     texture2d<float, access::write> glow [[texture(1)]],
                     sampler s [[sampler(0)]], constant float& valueScale [[buffer(0)]],
                     uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= glow.get_width() || gid.y >= glow.get_height()) return;
    float2 grid = float2(glow.get_width(), glow.get_height());
    float2 uv = (float2(gid) + 0.5) / grid;
    float4 nearB = blurAt(cellsB, s, uv, NearLod, 1.0 / grid) * valueScale;
    float4 farB = blurAt(cellsB, s, uv, FarLod, 1.0 / grid) * valueScale;
    float value = (nearB.g * 1.3 + farB.g * 0.8) * MeanDot + nearB.b * 0.3;
    glow.write(float4(sqrt(saturate(value))), gid);
}

fragment float4 logoFragment(float4 pos [[position]], constant Uniforms& u [[buffer(0)]],
                             constant float& valueScale [[buffer(1)]],
                             texture2d<float> cellsA [[texture(0)]], texture2d<float> cellsB [[texture(1)]],
                             texture2d<float> glowCells [[texture(2)]], sampler s [[sampler(0)]]) {
    float2 g = pos.xy * u.cellsPerPixel + u.cellOffset;
    float2 c = floor(g);
    float3 col = 0;
    if (all(c >= 0.0) && all(c < u.grid)) {
        float4 a = cellsA.read(uint2(c)) * valueScale;
        float letter = cellsB.read(uint2(c)).r * valueScale;
        if (a.r > 0.0 || a.b > 0.0 || a.a > 0.0 || letter > 0.0) {
            float2 f = abs(fract(g) - 0.45);
            float m = max(f.x, f.y);
            float dotBase = saturate(1.0 - m / 0.32);
            float dotShape = dotBase * sqrt(dotBase);
            float fatShape = pow(saturate(1.0 - m / 0.46), 0.6);
            col = dotShape * (a.r * mix(Cool, Warm, a.g) + a.b * Cool) + fatShape * a.a * Spark;
            col = max(col, fatShape * letter * LetterDot);
        }
        float glow = glowCells.sample(s, g / u.grid, level(0)).r;
        col += glow * glow * Glow;
    }
    if (u.flash > 0.0) {
        float2 dc = g - u.blastCell;
        float r2 = dot(dc, dc);
        col += u.flash * (exp(-r2 / (2.0 * FlashCore * FlashCore)) * 1.6 + 0.2 * exp(-sqrt(r2) / FlashHalo)
                        + exp(-r2 / (2.0 * FlashBloom * FlashBloom))) * FlashTint;
    }
    return float4(saturate(col) * u.opacity, u.opacity);
}
)METAL";

id<MTLTexture> FieldTexture(id<MTLDevice> device, MTLPixelFormat format, const FxLogoSimDesc& desc, bool mipmapped)
{
    MTLTextureDescriptor* texture = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
        width:desc.nx height:desc.ny mipmapped:mipmapped];
    texture.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    texture.storageMode = MTLStorageModePrivate;
    return [device newTextureWithDescriptor:texture];
}
} // namespace

struct FxLauncherLogoResources
{
    FxLogoGpuSimMetal::Pipelines fields;
    id<MTLRenderPipelineState> composite = nil;
    id<MTLComputePipelineState> glow = nil;
    id<MTLSamplerState> sampler = nil;
    std::vector<uint8_t> alpha;
    size_t width = 0;
    size_t height = 0;
};

struct FxLauncherLogo
{
    explicit FxLauncherLogo(const FxLauncherLogoResources& resources, const FxLauncherLogoLayout& layout, CGRect wordmark)
        : composite(resources.composite), glow(resources.glow), sampler(resources.sampler), fields(resources.fields),
          sim(FxLogoSimCreate(&layout.desc), FxLogoSimDestroy), grid(simd_make_float2(layout.desc.nx, layout.desc.ny)),
          pitch(layout.pitch), originalWordmark(wordmark) {}

    id<MTLRenderPipelineState> composite;
    id<MTLComputePipelineState> glow;
    id<MTLSamplerState> sampler;
    FxLogoGpuSimMetal fields;
    std::unique_ptr<FxLogoSim, decltype(&FxLogoSimDestroy)> sim;
    id<MTLTexture> cellsA = nil;
    id<MTLTexture> cellsB = nil;
    id<MTLTexture> glowCells = nil;
    const simd_float2 grid;
    const float pitch;
    const CGRect originalWordmark;
    FxLogoSimFrame frame{};
    const std::shared_ptr<std::atomic<int>> inFlight = std::make_shared<std::atomic<int>>(0);
};

CGImageRef FxLauncherLogoWordmark(void)
{
    static CGImageRef image = [] {
        CGDataProviderRef data = CGDataProviderCreateWithData(nullptr, FxWordmarkPng, sizeof(FxWordmarkPng), nullptr);
        CGImageRef cg = CGImageCreateWithPNGDataProvider(data, nullptr, false, kCGRenderingIntentDefault);
        CGDataProviderRelease(data);
        return cg;
    }();
    return image;
}

FxLauncherLogoResources* FxLauncherLogoPrepare(id<MTLDevice> device)
{
    auto resources = std::make_unique<FxLauncherLogoResources>();
    NSError* error = nil;
    id<MTLLibrary> library = [device newLibraryWithSource:ShaderSource options:nil error:&error];
    if (library == nil)
    {
        NSLog(@"overlay: launch logo shader failed: %@", error);
        return nullptr;
    }
    MTLRenderPipelineDescriptor* desc = [MTLRenderPipelineDescriptor new];
    desc.vertexFunction = [library newFunctionWithName:@"logoVertex"];
    desc.fragmentFunction = [library newFunctionWithName:@"logoFragment"];
    MTLRenderPipelineColorAttachmentDescriptor* output = desc.colorAttachments[0];
    output.pixelFormat = MTLPixelFormatBGRA8Unorm;
    output.blendingEnabled = YES;
    output.sourceRGBBlendFactor = output.sourceAlphaBlendFactor = MTLBlendFactorOne;
    output.destinationRGBBlendFactor = output.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    resources->composite = [device newRenderPipelineStateWithDescriptor:desc error:&error];
    if (resources->composite == nil)
    {
        NSLog(@"overlay: launch logo pipeline failed: %@", error);
        return nullptr;
    }
    resources->glow = [device newComputePipelineStateWithFunction:[library newFunctionWithName:@"logoGlow"] error:&error];
    if (resources->glow == nil)
    {
        NSLog(@"overlay: launch logo glow failed: %@", error);
        return nullptr;
    }
    if (!resources->fields.Compile(device))
        return nullptr;

    MTLSamplerDescriptor* sampler = [MTLSamplerDescriptor new];
    sampler.minFilter = sampler.magFilter = MTLSamplerMinMagFilterLinear;
    sampler.mipFilter = MTLSamplerMipFilterLinear;
    resources->sampler = [device newSamplerStateWithDescriptor:sampler];

    CGImageRef image = FxLauncherLogoWordmark();
    resources->width = CGImageGetWidth(image);
    resources->height = CGImageGetHeight(image);
    resources->alpha.resize(resources->width * resources->height);
    CGContextRef ctx = CGBitmapContextCreate(resources->alpha.data(), resources->width, resources->height, 8,
        resources->width, nullptr, kCGImageAlphaOnly);
    if (ctx == nullptr)
        return nullptr;
    CGContextDrawImage(ctx, CGRectMake(0, 0, resources->width, resources->height), image);
    CGContextRelease(ctx);
    return resources.release();
}

void FxLauncherLogoReleaseResources(FxLauncherLogoResources* resources)
{
    delete resources;
}

FxLauncherLogo* FxLauncherLogoCreate(FxLauncherLogoResources* resources, CGSize size, CGRect wordmark, uint64_t seed,
                                     int32_t style)
{
    const FxLogoSparkStyle sparks = style >= 0 && style < FxLogoSparkStyleCount ? (FxLogoSparkStyle)style : FxLogoSparkLattice45;
    FxLauncherLogoLayout layout(size, wordmark, resources->alpha.data(), resources->width, resources->height, seed, sparks);
    auto logo = std::make_unique<FxLauncherLogo>(*resources, layout, wordmark);
    id<MTLDevice> device = resources->fields.device_;
    logo->cellsA = FieldTexture(device, MTLPixelFormatRGBA8Unorm, layout.desc, false);
    logo->cellsB = FieldTexture(device, MTLPixelFormatRGBA8Unorm, layout.desc, true);
    logo->glowCells = FieldTexture(device, MTLPixelFormatR8Unorm, layout.desc, false);
    if (!logo->sim || !logo->cellsA || !logo->cellsB || !logo->glowCells)
        return nullptr;

    const uint8_t* letter = nullptr;
    const float* halo = nullptr;
    FxLogoSimGpuStatic(logo->sim.get(), &letter, &halo);
    logo->fields.Attach(layout.desc.nx, layout.desc.ny, letter, halo, logo->cellsA, logo->cellsB);
    return logo.release();
}

void FxLauncherLogoDestroy(FxLauncherLogo* logo)
{
    delete logo;
}

bool FxLauncherLogoReady(FxLauncherLogo* logo)
{
    return logo->inFlight->load(std::memory_order_acquire) < FxLogoGpuSimMetal::Slots;
}

float FxLauncherLogoEncode(FxLauncherLogo* logo, id<MTLCommandBuffer> commands,
                           id<MTLTexture> target, CGSize size, CGRect wordmark,
                           double elapsed, float opacity)
{
    const float valueScale = FxLogoSimValueScale;
    if (!logo->frame.finished)
    {
        FxLogoGpuFeedback feedback{};
        if (logo->fields.PollFeedback(feedback))
            FxLogoSimGpuFeedback(logo->sim.get(), &feedback);
        logo->frame = FxLogoSimAdvance(logo->sim.get(), elapsed);
        logo->fields.Encode(commands, *logo->frame.gpu);

        id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
        [blit generateMipmapsForTexture:logo->cellsB];
        [blit endEncoding];

        id<MTLComputeCommandEncoder> glow = [commands computeCommandEncoder];
        [glow setComputePipelineState:logo->glow];
        [glow setTexture:logo->cellsB atIndex:0];
        [glow setTexture:logo->glowCells atIndex:1];
        [glow setSamplerState:logo->sampler atIndex:0];
        [glow setBytes:&valueScale length:sizeof(valueScale) atIndex:0];
        [glow dispatchThreadgroups:MTLSizeMake((logo->glowCells.width + 15) / 16, (logo->glowCells.height + 15) / 16, 1)
             threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        [glow endEncoding];
    }

    // Keep the cell mask aligned with the bitmap if the user resizes during an intro.
    const float pointToCell = (float)(logo->originalWordmark.size.width / wordmark.size.width) / logo->pitch;
    Uniforms u{};
    u.grid = logo->grid;
    u.cellsPerPixel = simd_make_float2(size.width / target.width, size.height / target.height) * pointToCell;
    u.cellOffset = simd_make_float2(CGRectGetMidX(logo->originalWordmark), CGRectGetMidY(logo->originalWordmark)) / logo->pitch
                 - simd_make_float2(CGRectGetMidX(wordmark), CGRectGetMidY(wordmark)) * pointToCell;
    u.blastCell = simd_make_float2(logo->frame.flashX, logo->frame.flashY);
    u.flash = logo->frame.flash;
    u.opacity = opacity;

    MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = target;
    pass.colorAttachments[0].loadAction = opacity < 1 ? MTLLoadActionLoad : MTLLoadActionDontCare;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> enc = [commands renderCommandEncoderWithDescriptor:pass];
    [enc setRenderPipelineState:logo->composite];
    [enc setFragmentBytes:&u length:sizeof(u) atIndex:0];
    [enc setFragmentBytes:&valueScale length:sizeof(valueScale) atIndex:1];
    [enc setFragmentTexture:logo->cellsA atIndex:0];
    [enc setFragmentTexture:logo->cellsB atIndex:1];
    [enc setFragmentTexture:logo->glowCells atIndex:2];
    [enc setFragmentSamplerState:logo->sampler atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [enc endEncoding];

    const auto inFlight = logo->inFlight;
    inFlight->fetch_add(1, std::memory_order_relaxed);
    [commands addCompletedHandler:^(id<MTLCommandBuffer>) {
        inFlight->fetch_sub(1, std::memory_order_release);
    }];
    return logo->frame.merge;
}
