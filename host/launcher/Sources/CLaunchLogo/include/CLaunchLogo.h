#pragma once

#import <CoreGraphics/CoreGraphics.h>
#import <Metal/Metal.h>
#include <stdbool.h>
#include <stdint.h>

NS_ASSUME_NONNULL_BEGIN

#ifdef __cplusplus
extern "C" {
#endif

typedef struct FxLauncherLogoResources FxLauncherLogoResources;
typedef struct FxLauncherLogo FxLauncherLogo;

// The single raster shared by the simulation's letter mask and the overlay's wordmark layer.
CGImageRef FxLauncherLogoWordmark(void) CF_RETURNS_NOT_RETAINED;

// Compile the shaders off the main thread. The resources are immutable after creation.
FxLauncherLogoResources * _Nullable FxLauncherLogoPrepare(id<MTLDevice> device);
void FxLauncherLogoReleaseResources(FxLauncherLogoResources *resources);

extern const double FxLogoSimDuration;

// Layout is in view points with a top-left origin. style is an FxLogoSparkStyle (0 lattice 45°,
// 1 lattice 90°, 2 smooth, 3 ragged, 4 gravity).
FxLauncherLogo * _Nullable FxLauncherLogoCreate(FxLauncherLogoResources *resources, CGSize size,
                                               CGRect wordmark, uint64_t seed, int32_t style);
void FxLauncherLogoDestroy(FxLauncherLogo *logo);

// Do not queue more frames than the simulation's shared GPU feedback buffers can hold.
bool FxLauncherLogoReady(FxLauncherLogo *logo);

// Advance and composite the effect. When opacity < 1, the target already contains the backdrop.
// Return the opacity for the separate, unchanging wordmark layer.
float FxLauncherLogoEncode(FxLauncherLogo *logo, id<MTLCommandBuffer> commands,
                           id<MTLTexture> target, CGSize size, CGRect wordmark,
                           double elapsed, float opacity);

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END
