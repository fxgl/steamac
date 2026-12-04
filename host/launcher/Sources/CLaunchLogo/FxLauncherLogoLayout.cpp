// Launcher-specific adaptation of dnl-client/DnL/Assets/GamesShared/LaunchLogo/Plugins/iOS/
// FxLaunchLogoLayout.cpp @ d67dbcc60e.
#include "FxLauncherLogoLayout.h"

#include <cmath>

namespace
{
// Give the longer Steam wordmark enough cells to distinguish thin strokes before the merge.
constexpr float TextWidthCells = 156;
constexpr float ReferencePitch = 8.5f;
constexpr float DotCenter = 0.45f;
}

FxLauncherLogoLayout::FxLauncherLogoLayout(CGSize size, CGRect wordmark, const uint8_t* bitmap,
                                           size_t width, size_t height, uint64_t seed, FxLogoSparkStyle style)
    : pitch((float)wordmark.size.width / TextWidthCells),
      desc{}
{
    desc.nx = (int)ceilf((float)size.width / pitch);
    desc.ny = (int)ceilf((float)size.height / pitch);
    alpha.resize((size_t)desc.nx * desc.ny);
    for (int y = 0; y < desc.ny; y++)
    {
        const CGFloat v = ((y + DotCenter) * pitch - wordmark.origin.y) / wordmark.size.height;
        if (v < 0 || v >= 1)
            continue;
        for (int x = 0; x < desc.nx; x++)
        {
            const CGFloat u = ((x + DotCenter) * pitch - wordmark.origin.x) / wordmark.size.width;
            if (u >= 0 && u < 1)
                alpha[(size_t)y * desc.nx + x] = bitmap[(size_t)(v * height) * width + (size_t)(u * width)];
        }
    }

    const float x = (float)CGRectGetMidX(wordmark) / pitch;
    const float y = (float)CGRectGetMidY(wordmark) / pitch;
    desc.letterAlpha = alpha.data();
    desc.blastX = (int)x;
    desc.blastY = (int)y;
    desc.haloX = x + 45 / ReferencePitch;
    desc.haloY = y;
    desc.haloRx = 430 / ReferencePitch;
    desc.haloRy = 230 / ReferencePitch;
    desc.seed = seed;
    desc.style = style;
    desc.gpuFields = 1;
}
