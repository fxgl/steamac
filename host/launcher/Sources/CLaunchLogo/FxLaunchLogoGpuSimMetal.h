// Source: dnl-client/DnL/Assets/GamesShared/LaunchLogo/Plugins/iOS/FxLaunchLogoGpuSimMetal.h @ d67dbcc60e
// Клеточные поля анимации логотипа на видеокарте iOS (Metal, вычислительные ядра): то же, что ядро FxLaunchLogoSim
// считает на CPU, — волна, наблюдение, след искр, отображение. Ядро ведёт расписание, подрывы и искры и отдаёт работу
// кадра (FxLogoGpuWork); здесь она кодируется в буфер команд кадра перед композитом, а замер для опорной амплитуды
// и звука читается после исполнения буфера. Пара для Android — Native~/Android/FxLaunchLogoGpuSimGl.cpp.
#pragma once

#import <Metal/Metal.h>

#include <stdint.h>

#include <array>
#include <atomic>
#include <memory>
#include <vector>

#include "FxLaunchLogoSim.h"

class FxLogoGpuSimMetal
{
public:
    // Pipelines can be compiled once, then reused for every boot and offline capture.
    struct Pipelines
    {
        bool Compile(id<MTLDevice> device);
        id<MTLDevice> device_ = nil;
        id<MTLComputePipelineState> wave_ = nil;
        id<MTLComputePipelineState> observe_ = nil;
        id<MTLComputePipelineState> blast_ = nil;
        id<MTLComputePipelineState> clear_ = nil;
        id<MTLComputePipelineState> deposit_ = nil;
        id<MTLComputePipelineState> spark_ = nil;
        id<MTLComputePipelineState> frame_ = nil;
        id<MTLComputePipelineState> pool_ = nil;
    };

    static constexpr int Slots = 3;
    explicit FxLogoGpuSimMetal(const Pipelines& pipelines) : pipelines_(pipelines) {}
    FxLogoGpuSimMetal(const FxLogoGpuSimMetal&) = delete;
    FxLogoGpuSimMetal& operator=(const FxLogoGpuSimMetal&) = delete;

    /// Текстуры полей под сетку nx×ny. cellsA и cellsB — текстуры композита RGBA8, в них пишет сборка кадра.
    void Attach(int nx, int ny, const uint8_t* letter, const float* haloKeep, id<MTLTexture> cellsA, id<MTLTexture> cellsB);
    /// Кодирует работу кадра в буфер команд; замер кадра читается, когда буфер исполнится.
    void Encode(id<MTLCommandBuffer> commands, const FxLogoGpuWork& work);
    /// Готовый замер прошлых кадров; false — ещё нет. Данные живут до следующего вызова.
    bool PollFeedback(FxLogoGpuFeedback& feedback);

private:
    void Dispatch(id<MTLComputeCommandEncoder> encoder, id<MTLComputePipelineState> pipeline, int width, int height);

    const Pipelines pipelines_;

    int nx_ = 0;
    int ny_ = 0;
    int poolX_ = 0;
    int poolY_ = 0;
    id<MTLTexture> static_ = nil;
    // Пары полей: текущая половина — [index], следующая пишется в [1 - index].
    id<MTLTexture> waveTex_[2] = { nil, nil };
    id<MTLTexture> obsTex_[2] = { nil, nil };
    id<MTLTexture> trailTex_[2] = { nil, nil };
    id<MTLTexture> dispTex_[2] = { nil, nil };
    int waveIndex_ = 0;
    int obsIndex_ = 0;
    int trailIndex_ = 0;
    int dispIndex_ = 0;
    id<MTLTexture> depositTex_ = nil;
    id<MTLTexture> cellsA_ = nil;
    id<MTLTexture> cellsB_ = nil;

    // Проходы искр кадра: кольцо буферов по числу кадров в полёте, растёт при нехватке.
    id<MTLBuffer> deposits_[Slots] = { nil, nil, nil };
    int depositSlot_ = 0;

    // Замеры: кольцо общих с CPU буферов; ready_ ставит обработчик исполнения буфера команд.
    id<MTLBuffer> pooled_[Slots] = { nil, nil, nil };
    // A submitted command buffer may complete after the overlay drops the simulation.
    using ReadyFlags = std::array<std::atomic<bool>, Slots>;
    const std::shared_ptr<ReadyFlags> ready_ = std::make_shared<ReadyFlags>();
    uint32_t requested_ = 0;
    uint32_t consumed_ = 0;
};
