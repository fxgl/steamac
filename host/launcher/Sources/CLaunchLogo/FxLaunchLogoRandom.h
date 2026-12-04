// Source: dnl-client/DnL/Assets/GamesShared/LaunchLogo/Plugins/iOS/FxLaunchLogoRandom.h @ d67dbcc60e
// Генератор случайных чисел анимации логотипа: общий для симуляции и звука (FxLaunchLogoSim, FxLaunchLogoSound).
#pragma once

#include <stdint.h>

namespace FxLaunchLogo
{
/// xoshiro128+: быстрый генератор без аллокаций, зерно — splitmix64.
struct Random
{
    uint32_t s[4];

    explicit Random(uint64_t seed)
    {
        for (int i = 0; i < 4; i += 2)
        {
            seed += 0x9E3779B97F4A7C15ull;
            uint64_t z = seed;
            z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ull;
            z = (z ^ (z >> 27)) * 0x94D049BB133111EBull;
            z ^= z >> 31;
            s[i] = (uint32_t)z;
            s[i + 1] = (uint32_t)(z >> 32);
        }
    }

    uint32_t Next()
    {
        const uint32_t result = s[0] + s[3];
        const uint32_t t = s[1] << 9;
        s[2] ^= s[0];
        s[3] ^= s[1];
        s[1] ^= s[2];
        s[0] ^= s[3];
        s[2] ^= t;
        s[3] = (s[3] << 11) | (s[3] >> 21);
        return result;
    }

    /// Равномерно в [0, 1).
    float Uniform() { return (Next() >> 8) * (1.0f / 16777216.0f); }

    /// Равномерно в [lo, hi).
    float Range(float lo, float hi) { return lo + (hi - lo) * Uniform(); }
};
} // namespace FxLaunchLogo
