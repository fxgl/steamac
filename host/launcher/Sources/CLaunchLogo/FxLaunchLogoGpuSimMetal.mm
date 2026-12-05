// Source: dnl-client/DnL/Assets/GamesShared/LaunchLogo/Plugins/iOS/FxLaunchLogoGpuSimMetal.mm @ d67dbcc60e
// Клеточные поля анимации логотипа на видеокарте iOS. Описание — FxLaunchLogoGpuSimMetal.h.
//
// Формулы — те же, что у ядра на CPU (FxLaunchLogoSim.cpp: WaveRow, SparkStepOnce, BuildFrame) и у GLES-версии
// Android (Native~/Android/FxLaunchLogoGpuSimGl.cpp); постоянные приходят из FxLogoSimGpuConstants и вставляются
// в текст шейдера. Правка формулы делается во всех трёх местах. Клетка (x, y) — тексель (x, y), строка 0 — верх
// экрана; соседи за краем сетки равны самой клетке (условие Неймана). Поля — пары текстур, которые меняются ролями
// после прохода: ядро читает соседей прошлого состояния, пока другие нити пишут новое.
#import "FxLaunchLogoGpuSimMetal.h"

#include <math.h>
#include <stdio.h>

#include <algorithm>
#include <string>

namespace
{
constexpr int MaxBlastsPerPass = 8;
constexpr int Group = 16;
// Буфер замера: энергия клеток (float), затем пулы (float4). Смещение float4-массива в буфере
// Metal должно быть кратно 16 (валидация Metal падала на 294980 при нечётном числе клеток).
size_t PooledOffset(int nx, int ny)
{
    return ((size_t)nx * ny * sizeof(float) + 15) & ~(size_t)15;
}

const char* const KernelSource = R"METAL(

struct Blast { float x; float y; float amplitude; };
struct Deposit { float x; float y; float trail; float exposure; };

inline int2 Clamp(int2 c, int2 grid) { return clamp(c, int2(0), grid - 1); }
inline float4 At(texture2d<float, access::read> t, int2 c, int2 grid) { return t.read(uint2(Clamp(c, grid))); }
inline bool Inside(int2 c, int2 grid) { return c.x >= 0 && c.y >= 0 && c.x < grid.x && c.y < grid.y; }
inline float C2(float letter) { return letter > 0.5 ? C2Letter : C2Air; }
inline float NextWave(texture2d<float, access::read> wave, int2 c, int2 grid, float damp, float c2)
{
    float2 w = At(wave, c, grid).xy;
    float l = At(wave, c + int2(-1, 0), grid).x + At(wave, c + int2(1, 0), grid).x
            + At(wave, c + int2(0, -1), grid).x + At(wave, c + int2(0, 1), grid).x - 4.0 * w.x;
    return (2.0 * w.x - w.y + c2 * l) * damp;
}

kernel void Wave(texture2d<float, access::read> wave [[texture(0)]],
                 texture2d<float, access::read> statics [[texture(1)]],
                 texture2d<float, access::write> outWave [[texture(2)]],
                 constant int2& grid [[buffer(0)]],
                 constant float& damp [[buffer(1)]],
                 uint2 gid [[thread_position_in_grid]])
{
    int2 c = int2(gid);
    if (!Inside(c, grid)) return;
    float u = wave.read(gid).x;
    outWave.write(float4(NextWave(wave, c, grid, damp, C2(statics.read(gid).x)), u, 0.0, 0.0), gid);
}

// Шаг волны с наблюдением (WaveRow<true, …> ядра).
kernel void Observe(texture2d<float, access::read> wave [[texture(0)]],
                    texture2d<float, access::read> statics [[texture(1)]],
                    texture2d<float, access::read> obs [[texture(2)]],
                    texture2d<float, access::write> outWave [[texture(3)]],
                    texture2d<float, access::write> outObs [[texture(4)]],
                    constant int2& grid [[buffer(0)]],
                    constant float& damp [[buffer(1)]],
                    constant float& invA [[buffer(2)]],
                    uint2 gid [[thread_position_in_grid]])
{
    int2 c = int2(gid);
    if (!Inside(c, grid)) return;
    float2 s = statics.read(gid).xy;
    float c2 = C2(s.x);
    float u = wave.read(gid).x;
    float next = NextWave(wave, c, grid, damp, c2);
    outWave.write(float4(next, u, 0.0, 0.0), gid);

    float4 o = obs.read(gid);
    float vel = next - u;
    float e = sqrt(next * next + vel * vel / c2);
    float env = max(min(e * invA, 1.5), o.x * EnvelopeHold);
    float sgn = o.y * SignMemory + SignGain * (float(next > 0.0) - float(next < 0.0));
    float ex = o.z + env * (s.x > 0.5 ? WaveExposure : 0.0);
    float halo = max(o.w, min(env, 1.0) * s.y);
    outObs.write(float4(env, sgn, ex, halo), gid);
}

// Гауссовы импульсы подрывов в квадрате ±BlastRadius клеток (Blast ядра), в оба слоя поля.
kernel void BlastWave(texture2d<float, access::read> wave [[texture(0)]],
                      texture2d<float, access::write> outWave [[texture(1)]],
                      constant int2& grid [[buffer(0)]],
                      constant int& blastCount [[buffer(1)]],
                      constant Blast* blasts [[buffer(2)]],
                      uint2 gid [[thread_position_in_grid]])
{
    int2 c = int2(gid);
    if (!Inside(c, grid)) return;
    float2 w = wave.read(gid).xy;
    float add = 0.0;
    for (int i = 0; i < blastCount; i++)
    {
        float2 d = float2(c) - float2(blasts[i].x, blasts[i].y);
        if (abs(d.x) <= BlastRadius && abs(d.y) <= BlastRadius)
            add += exp(-dot(d, d) / (2.0 * BlastSigma * BlastSigma)) * blasts[i].amplitude;
    }
    outWave.write(float4(w + add, 0.0, 0.0), gid);
}

kernel void ClearDeposit(texture2d<float, access::write> deposit [[texture(0)]],
                         constant int2& grid [[buffer(0)]],
                         uint2 gid [[thread_position_in_grid]])
{
    if (!Inside(int2(gid), grid)) return;
    deposit.write(float4(0.0), gid);
}

// Проходы искр шага: клетки в шаге не повторяются, поэтому нити пишут без гонок.
kernel void ScatterDeposit(texture2d<float, access::write> deposit [[texture(0)]],
                           device const Deposit* deposits [[buffer(0)]],
                           constant int& count [[buffer(1)]],
                           uint id [[thread_position_in_grid]])
{
    if ((int)id >= count) return;
    Deposit d = deposits[id];
    deposit.write(float4(d.trail, d.exposure, 0.0, 0.0), uint2(uint(d.x), uint(d.y)));
}

// Шаг искр (хвост SparkStepOnce ядра): проходы искр, дорастание букв от проявленных соседей, ореол, угасание следа.
inline bool GrownAfterDeposit(texture2d<float, access::read> obs, texture2d<float, access::read> deposit, int2 n, int2 grid)
{
    return Inside(n, grid) && obs.read(uint2(n)).z + deposit.read(uint2(n)).y >= 1.0;
}

kernel void Spark(texture2d<float, access::read> obs [[texture(0)]],
                  texture2d<float, access::read> trail [[texture(1)]],
                  texture2d<float, access::read> deposit [[texture(2)]],
                  texture2d<float, access::read> statics [[texture(3)]],
                  texture2d<float, access::write> outObs [[texture(4)]],
                  texture2d<float, access::write> outTrail [[texture(5)]],
                  constant int2& grid [[buffer(0)]],
                  constant float& crystallize [[buffer(1)]],
                  constant float& trailDecay [[buffer(2)]],
                  uint2 gid [[thread_position_in_grid]])
{
    int2 c = int2(gid);
    if (!Inside(c, grid)) return;
    float4 o = obs.read(gid);
    float2 dep = deposit.read(gid).xy;
    float2 s = statics.read(gid).xy;
    float tr = max(trail.read(gid).x, dep.x);
    float ex = o.z + dep.y;
    if (crystallize > 0.0 && s.x > 0.5
        && (GrownAfterDeposit(obs, deposit, c + int2(-1, 0), grid) || GrownAfterDeposit(obs, deposit, c + int2(1, 0), grid)
            || GrownAfterDeposit(obs, deposit, c + int2(0, -1), grid) || GrownAfterDeposit(obs, deposit, c + int2(0, 1), grid)))
        ex += crystallize;
    float halo = max(o.w, min(tr, 1.0) * s.y);
    outObs.write(float4(o.x, o.y, ex, halo), gid);
    outTrail.write(float4(tr * trailDecay, 0.0, 0.0, 0.0), gid);
}

struct FrameParams { float fade; float merge; float displayDecay; float crystallize; };

inline bool Grown(texture2d<float, access::read> obs, int2 n, int2 grid)
{
    return Inside(n, grid) && obs.read(uint2(n)).z >= 1.0;
}

inline float GasLevel(float env)
{
    float g = clamp((env - GasThreshold) / GasRange, 0.0, GasMax);
    float k = floor(g * ((GasGammaSteps - 1.0) / GasMax));
    return pow(GasMax * k / (GasGammaSteps - 1.0), GasGamma);
}

// Сборка кадра (BuildFrame ядра) в текстуры композита; флаг буквы: 0 — не проявлена, 2 — проявилась в этом кадре
// (его считает замер), 1 — проявилась раньше.
kernel void Frame(texture2d<float, access::read> obs [[texture(0)]],
                  texture2d<float, access::read> trail [[texture(1)]],
                  texture2d<float, access::read> disp [[texture(2)]],
                  texture2d<float, access::read> statics [[texture(3)]],
                  texture2d<float, access::write> outA [[texture(4)]],
                  texture2d<float, access::write> outB [[texture(5)]],
                  texture2d<float, access::write> outObs [[texture(6)]],
                  texture2d<float, access::write> outDisp [[texture(7)]],
                  constant int2& grid [[buffer(0)]],
                  constant FrameParams& p [[buffer(1)]],
                  uint2 gid [[thread_position_in_grid]])
{
    int2 c = int2(gid);
    if (!Inside(c, grid)) return;
    float4 o = obs.read(gid);
    float2 s = statics.read(gid).xy;
    float2 d = disp.read(gid).xy;
    float ex = o.z;
    if (p.crystallize > 0.0 && s.x > 0.5
        && (Grown(obs, c + int2(-1, 0), grid) || Grown(obs, c + int2(1, 0), grid)
            || Grown(obs, c + int2(0, -1), grid) || Grown(obs, c + int2(0, 1), grid)))
        ex += p.crystallize;
    outObs.write(float4(o.x, o.y, ex, o.w), gid);
    if (s.x > 0.5)
    {
        float e1 = clamp(ex, 0.0, 1.0);
        float level = e1 * e1 * (3.0 - 2.0 * e1) * LetterMaxBrightness * (1.0 - p.merge);
        outA.write(float4(0.0), gid);
        outB.write(float4(level, level * LetterBloom, 0.0, 0.0) / ValueScale, gid);
        float flag = d.y;
        if (ex >= 1.0 && flag < 0.5)
            flag = 2.0;
        else if (flag > 1.5)
            flag = 1.0;
        outDisp.write(float4(d.x, flag, 0.0, 0.0), gid);
        return;
    }
    float display = max(GasLevel(o.x) * p.fade, d.x * p.displayDecay);
    float spark = clamp(trail.read(gid).x, 0.0, SparkMaxBrightness) * p.fade;
    outA.write(float4(display, clamp(0.5 + 1.5 * o.y, 0.0, 1.0), o.w, spark) / ValueScale, gid);
    outB.write(float4(0.0, max(display - 0.5, 0.0) + spark * 0.5, display * GasCloud, 0.0) / ValueScale, gid);
    outDisp.write(float4(display, 0.0, 0.0, 0.0), gid);
}

// Замер: энергия волны каждой клетки (для опорной амплитуды — та же гистограмма, что у ядра) и по квадратам
// Pool×Pool — впервые проявившиеся буквы, сумма их x/nx и сумма газа вне букв.
kernel void Measure(texture2d<float, access::read> wave [[texture(0)]],
                    texture2d<float, access::read> disp [[texture(1)]],
                    texture2d<float, access::read> statics [[texture(2)]],
                    device float* energy [[buffer(0)]],
                    device float4* pooled [[buffer(1)]],
                    constant int2& grid [[buffer(2)]],
                    constant int2& poolSize [[buffer(3)]],
                    uint2 gid [[thread_position_in_grid]])
{
    int2 p = int2(gid);
    if (p.x >= poolSize.x || p.y >= poolSize.y) return;
    float lit = 0.0, litX = 0.0, gas = 0.0;
    for (int dy = 0; dy < Pool; dy++)
    {
        for (int dx = 0; dx < Pool; dx++)
        {
            int2 c = p * Pool + int2(dx, dy);
            if (!Inside(c, grid))
                continue;
            float letter = statics.read(uint2(c)).x;
            float2 w = wave.read(uint2(c)).xy;
            float vel = w.x - w.y;
            energy[c.y * grid.x + c.x] = sqrt(w.x * w.x + vel * vel / C2(letter));
            float2 d = disp.read(uint2(c)).xy;
            if (letter > 0.5)
            {
                if (d.y > 1.5)
                {
                    lit += 1.0;
                    litX += float(c.x) / float(grid.x);
                }
            }
            else
                gas += d.x;
        }
    }
    pooled[p.y * poolSize.x + p.x] = float4(lit, litX, gas, 0.0);
}
)METAL";

/// Постоянная float для MSL.
std::string FloatConstant(const char* name, float value)
{
    char number[64];
    snprintf(number, sizeof(number), "%.9g", value);
    std::string literal = number;
    if (literal.find_first_of(".e") == std::string::npos)
        literal += ".0";
    return std::string("constant float ") + name + " = " + literal + ";\n";
}

/// Постоянные ядра для текста шейдера.
std::string Prelude()
{
    const FxLogoGpuConstants k = FxLogoSimGpuConstants();
    return FloatConstant("C2Air", k.c2Air) + FloatConstant("C2Letter", k.c2Letter)
        + FloatConstant("BlastSigma", k.blastSigma) + FloatConstant("BlastRadius", ceilf(k.blastSigma * 6))
        + FloatConstant("EnvelopeHold", k.envelopeHold) + FloatConstant("SignMemory", k.signMemory)
        + FloatConstant("SignGain", k.signGain) + FloatConstant("WaveExposure", k.waveExposure)
        + FloatConstant("LetterMaxBrightness", k.letterMaxBrightness) + FloatConstant("LetterBloom", k.letterBloom)
        + FloatConstant("SparkMaxBrightness", k.sparkMaxBrightness) + FloatConstant("GasThreshold", k.gasThreshold)
        + FloatConstant("GasRange", k.gasRange) + FloatConstant("GasMax", k.gasMax) + FloatConstant("GasGamma", k.gasGamma)
        + FloatConstant("GasGammaSteps", k.gasGammaSteps) + FloatConstant("GasCloud", k.gasCloud)
        + FloatConstant("ValueScale", k.valueScale) + "constant int Pool = " + std::to_string(FxLogoGpuPool) + ";\n";
}

/// Текстура поля float в общей с CPU памяти: начальное состояние пишется сразу, без копий на видеокарте
/// (на сетке в десятки тысяч клеток выигрыш закрытой памяти не заметен).
id<MTLTexture> FieldTexture(id<MTLDevice> device, MTLPixelFormat format, int width, int height, const void* pixels, size_t bytesPerPixel)
{
    MTLTextureDescriptor* desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:width height:height mipmapped:NO];
    desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    desc.storageMode = MTLStorageModeShared;
    id<MTLTexture> texture = [device newTextureWithDescriptor:desc];
    if (pixels != nullptr)
        [texture replaceRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0 withBytes:pixels bytesPerRow:width * bytesPerPixel];
    return texture;
}
} // namespace

bool FxLogoGpuSimMetal::Pipelines::Compile(id<MTLDevice> device)
{
    device_ = device;
    NSError* error = nil;
    // Заголовок и постоянные — перед ядрами: ядра ссылаются на постоянные по имени.
    const std::string source = "#include <metal_stdlib>\nusing namespace metal;\n" + Prelude() + KernelSource;
    id<MTLLibrary> library = [device newLibraryWithSource:[NSString stringWithUTF8String:source.c_str()] options:nil error:&error];
    if (library == nil)
    {
        NSLog(@"FxLaunchLogo: field kernels failed: %@", error);
        return false;
    }
    auto make = [&](NSString* name) -> id<MTLComputePipelineState> {
        NSError* pipelineError = nil;
        id<MTLComputePipelineState> state = [device newComputePipelineStateWithFunction:[library newFunctionWithName:name] error:&pipelineError];
        if (state == nil)
            NSLog(@"FxLaunchLogo: field kernel %@ failed: %@", name, pipelineError);
        return state;
    };
    wave_ = make(@"Wave");
    observe_ = make(@"Observe");
    blast_ = make(@"BlastWave");
    clear_ = make(@"ClearDeposit");
    deposit_ = make(@"ScatterDeposit");
    spark_ = make(@"Spark");
    frame_ = make(@"Frame");
    pool_ = make(@"Measure");
    return wave_ && observe_ && blast_ && clear_ && deposit_ && spark_ && frame_ && pool_;
}

void FxLogoGpuSimMetal::Attach(int nx, int ny, const uint8_t* letter, const float* haloKeep, id<MTLTexture> cellsA, id<MTLTexture> cellsB)
{
    nx_ = nx;
    ny_ = ny;
    poolX_ = (nx + FxLogoGpuPool - 1) / FxLogoGpuPool;
    poolY_ = (ny + FxLogoGpuPool - 1) / FxLogoGpuPool;
    cellsA_ = cellsA;
    cellsB_ = cellsB;
    id<MTLDevice> device = pipelines_.device_;

    std::vector<float> statics((size_t)nx * ny * 2);
    for (size_t i = 0; i < (size_t)nx * ny; i++)
    {
        statics[i * 2] = letter[i] ? 1.0f : 0.0f;
        statics[i * 2 + 1] = haloKeep[i];
    }
    static_ = FieldTexture(device, MTLPixelFormatRG32Float, nx, ny, statics.data(), 8);
    // Поля стартуют с нуля, как массивы ядра.
    const std::vector<float> zeros((size_t)nx * ny * 4, 0.0f);
    for (int k = 0; k < 2; k++)
    {
        waveTex_[k] = FieldTexture(device, MTLPixelFormatRG32Float, nx, ny, zeros.data(), 8);
        obsTex_[k] = FieldTexture(device, MTLPixelFormatRGBA32Float, nx, ny, zeros.data(), 16);
        trailTex_[k] = FieldTexture(device, MTLPixelFormatR32Float, nx, ny, zeros.data(), 4);
        dispTex_[k] = FieldTexture(device, MTLPixelFormatRG32Float, nx, ny, zeros.data(), 8);
    }
    depositTex_ = FieldTexture(device, MTLPixelFormatRG32Float, nx, ny, nullptr, 8);
    for (int s = 0; s < Slots; s++)
    {
        pooled_[s] = [device newBufferWithLength:(NSUInteger)(PooledOffset(nx, ny) + (size_t)poolX_ * poolY_ * 4 * sizeof(float))
                                          options:MTLResourceStorageModeShared];
        (*ready_)[s] = false;
    }
}

void FxLogoGpuSimMetal::Dispatch(id<MTLComputeCommandEncoder> encoder, id<MTLComputePipelineState> pipeline, int width, int height)
{
    [encoder setComputePipelineState:pipeline];
    // Группы по 16×16 с проверкой границ в ядре: dispatchThreads без кратности есть не на всех видеокартах iOS.
    [encoder dispatchThreadgroups:MTLSizeMake((width + Group - 1) / Group, (height + Group - 1) / Group, 1)
            threadsPerThreadgroup:MTLSizeMake(Group, Group, 1)];
}

void FxLogoGpuSimMetal::Encode(id<MTLCommandBuffer> commands, const FxLogoGpuWork& work)
{
    const int grid[2] = { nx_, ny_ };
    id<MTLComputeCommandEncoder> encoder = [commands computeCommandEncoder];
    [encoder setBytes:grid length:sizeof(grid) atIndex:0];

    for (int s = 0; s < work.waveStepCount; s++)
    {
        const FxLogoGpuWaveStep& step = work.waveSteps[s];
        for (int first = 0; first < step.blastCount; first += MaxBlastsPerPass)
        {
            const int count = std::min(MaxBlastsPerPass, step.blastCount - first);
            [encoder setTexture:waveTex_[waveIndex_] atIndex:0];
            [encoder setTexture:waveTex_[1 - waveIndex_] atIndex:1];
            [encoder setBytes:&count length:sizeof(count) atIndex:1];
            [encoder setBytes:&work.blasts[step.blastFirst + first] length:sizeof(FxLogoGpuBlast) * count atIndex:2];
            Dispatch(encoder, pipelines_.blast_, nx_, ny_);
            waveIndex_ = 1 - waveIndex_;
        }
        [encoder setTexture:waveTex_[waveIndex_] atIndex:0];
        [encoder setTexture:static_ atIndex:1];
        [encoder setBytes:&step.damp length:sizeof(float) atIndex:1];
        if (step.observe)
        {
            [encoder setTexture:obsTex_[obsIndex_] atIndex:2];
            [encoder setTexture:waveTex_[1 - waveIndex_] atIndex:3];
            [encoder setTexture:obsTex_[1 - obsIndex_] atIndex:4];
            [encoder setBytes:&step.invA length:sizeof(float) atIndex:2];
            Dispatch(encoder, pipelines_.observe_, nx_, ny_);
            obsIndex_ = 1 - obsIndex_;
        }
        else
        {
            [encoder setTexture:waveTex_[1 - waveIndex_] atIndex:2];
            Dispatch(encoder, pipelines_.wave_, nx_, ny_);
        }
        waveIndex_ = 1 - waveIndex_;
    }

    id<MTLBuffer> deposits = nil;
    if (work.depositCount > 0)
    {
        depositSlot_ = (depositSlot_ + 1) % Slots;
        const NSUInteger bytes = (NSUInteger)work.depositCount * sizeof(FxLogoGpuDeposit);
        if (deposits_[depositSlot_] == nil || deposits_[depositSlot_].length < bytes)
            deposits_[depositSlot_] = [pipelines_.device_ newBufferWithLength:bytes * 2 options:MTLResourceStorageModeShared];
        deposits = deposits_[depositSlot_];
        memcpy(deposits.contents, work.deposits, bytes);
    }
    for (int s = 0; s < work.sparkStepCount; s++)
    {
        const FxLogoGpuSparkStep& step = work.sparkSteps[s];
        [encoder setTexture:depositTex_ atIndex:0];
        [encoder setBytes:grid length:sizeof(grid) atIndex:0];
        Dispatch(encoder, pipelines_.clear_, nx_, ny_);
        if (step.depositCount > 0)
        {
            [encoder setComputePipelineState:pipelines_.deposit_];
            [encoder setTexture:depositTex_ atIndex:0];
            [encoder setBuffer:deposits offset:(NSUInteger)step.depositFirst * sizeof(FxLogoGpuDeposit) atIndex:0];
            [encoder setBytes:&step.depositCount length:sizeof(int32_t) atIndex:1];
            [encoder dispatchThreadgroups:MTLSizeMake((NSUInteger)(step.depositCount + 63) / 64, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
            [encoder setBytes:grid length:sizeof(grid) atIndex:0];
        }
        [encoder setTexture:obsTex_[obsIndex_] atIndex:0];
        [encoder setTexture:trailTex_[trailIndex_] atIndex:1];
        [encoder setTexture:depositTex_ atIndex:2];
        [encoder setTexture:static_ atIndex:3];
        [encoder setTexture:obsTex_[1 - obsIndex_] atIndex:4];
        [encoder setTexture:trailTex_[1 - trailIndex_] atIndex:5];
        [encoder setBytes:&step.crystallize length:sizeof(float) atIndex:1];
        [encoder setBytes:&step.trailDecay length:sizeof(float) atIndex:2];
        Dispatch(encoder, pipelines_.spark_, nx_, ny_);
        obsIndex_ = 1 - obsIndex_;
        trailIndex_ = 1 - trailIndex_;
    }

    if (work.buildFrame)
    {
        const float params[4] = { work.fade, work.merge, work.displayDecay, work.crystallize };
        [encoder setTexture:obsTex_[obsIndex_] atIndex:0];
        [encoder setTexture:trailTex_[trailIndex_] atIndex:1];
        [encoder setTexture:dispTex_[dispIndex_] atIndex:2];
        [encoder setTexture:static_ atIndex:3];
        [encoder setTexture:cellsA_ atIndex:4];
        [encoder setTexture:cellsB_ atIndex:5];
        [encoder setTexture:obsTex_[1 - obsIndex_] atIndex:6];
        [encoder setTexture:dispTex_[1 - dispIndex_] atIndex:7];
        [encoder setBytes:params length:sizeof(params) atIndex:1];
        Dispatch(encoder, pipelines_.frame_, nx_, ny_);
        obsIndex_ = 1 - obsIndex_;
        dispIndex_ = 1 - dispIndex_;

        // Все слоты ждут исполнения — кадр без замера: опорная амплитуда меняется медленно.
        if (requested_ - consumed_ < Slots)
        {
            const int slot = (int)(requested_ % Slots);
            const int poolSize[2] = { poolX_, poolY_ };
            [encoder setTexture:waveTex_[waveIndex_] atIndex:0];
            [encoder setTexture:dispTex_[dispIndex_] atIndex:1];
            [encoder setTexture:static_ atIndex:2];
            [encoder setBuffer:pooled_[slot] offset:0 atIndex:0];
            [encoder setBuffer:pooled_[slot] offset:(NSUInteger)PooledOffset(nx_, ny_) atIndex:1];
            [encoder setBytes:grid length:sizeof(grid) atIndex:2];
            [encoder setBytes:poolSize length:sizeof(poolSize) atIndex:3];
            Dispatch(encoder, pipelines_.pool_, poolX_, poolY_);
            requested_++;
            const auto ready = ready_;
            [commands addCompletedHandler:^(id<MTLCommandBuffer>) {
                (*ready)[slot].store(true, std::memory_order_release);
            }];
        }
    }
    [encoder endEncoding];
}

bool FxLogoGpuSimMetal::PollFeedback(FxLogoGpuFeedback& feedback)
{
    if (consumed_ == requested_)
        return false;
    const int slot = (int)(consumed_ % Slots);
    if (!(*ready_)[slot].load(std::memory_order_acquire))
        return false;
    (*ready_)[slot] = false;
    consumed_++;

    // Слот снова пишется лишь кодированием следующего кадра, после того как ядро забрало замер.
    const float* energy = (const float*)pooled_[slot].contents;
    const size_t cells = (size_t)nx_ * ny_;
    const float* pooled = (const float*)((const char*)pooled_[slot].contents + PooledOffset(nx_, ny_));
    float lit = 0, litX = 0, gas = 0;
    for (size_t i = 0; i < (size_t)poolX_ * poolY_; i++)
    {
        lit += pooled[i * 4];
        litX += pooled[i * 4 + 1];
        gas += pooled[i * 4 + 2];
    }
    feedback.energy = energy;
    feedback.energyCount = (int32_t)cells;
    feedback.lettersLit = lit;
    feedback.lettersLitX = litX;
    feedback.displaySum = gas;
    return true;
}
