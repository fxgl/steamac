// Launcher-specific adaptation of dnl-client/DnL/Assets/GamesShared/LaunchLogo/Plugins/iOS/
// FxLaunchLogoLayout.cpp @ d67dbcc60e. Grid coordinates start at the top left.
#pragma once

#include <CoreGraphics/CoreGraphics.h>

#include <vector>

#include "FxLaunchLogoSim.h"

struct FxLauncherLogoLayout
{
    float pitch;
    std::vector<uint8_t> alpha;
    FxLogoSimDesc desc;

    FxLauncherLogoLayout(CGSize size, CGRect wordmark, const uint8_t* bitmap, size_t width, size_t height,
                         uint64_t seed, FxLogoSparkStyle style);
};
