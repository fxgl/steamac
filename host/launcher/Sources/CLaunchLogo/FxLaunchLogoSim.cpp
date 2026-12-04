// Source: dnl-client/DnL/Assets/GamesShared/LaunchLogo/Plugins/iOS/FxLaunchLogoSim.cpp @ d67dbcc60e
// Ядро симуляции анимации логотипа. Описание алгоритма — FxLaunchLogoSim.h.
//
// Приёмы ради стоимости на телефоне (кадр на A12 укладывается в доли миллисекунды одного ядра):
//   * опорная амплитуда волны (99,5-й перцентиль энергии) считается гистограммой раз в 4 шага волны,
//     а не сортировкой на каждом шаге: она и так меняется медленно (вверх сразу, вниз на 0,4% за шаг);
//   * шаг волны пишет новое поле на место прошлого и одновременно обновляет огибающую, экспозицию и ореол —
//     один проход по памяти вместо пяти;
//   * свечение размывает GPU мип-уровнями текстуры сетки (FxLaunchLogo.mm), ядро его не считает.
#include "FxLaunchLogoSim.h"
#include "FxLaunchLogoRandom.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

#include <algorithm>
#include <vector>

extern "C" const double FxLogoSimDuration = 2.85;

namespace
{
// Тайминг анимации, секунды от старта.
constexpr double BlastTime = 0.30;            // подрыв
constexpr double SplitEndTime = 1.0;          // после этого искры не делятся, их хвосты длиннее
constexpr double CrystallizeTime = 1.65;      // пиксели букв дорастают от проявленных соседей
constexpr double GasFadeStart = 1.3;          // газ плавно стихает
constexpr double GasFadeEnd = 2.5;
constexpr double WaveDampStart = 1.1;         // затухание волны нарастает плавно
constexpr double WaveDampEnd = 2.3;
constexpr double MergeStart = 2.15;           // пиксели букв начинают сливаться в цельный логотип
constexpr double MergeEnd = 2.8;              // и сливаются полностью

// Волна: частота шага задаёт скорость фронта (c·шаг/клетка ≤ 1/√2 по условию устойчивости).
constexpr double WaveStep = 1.0 / 400.0;
constexpr float WaveC2Air = 0.36f;            // (c·dt/dx)² вне букв
constexpr float WaveC2Letter = 0.14f;         // в буквах волна медленнее
constexpr float BlastAmplitude = 6.0f;
constexpr float BlastSigma = 1.4f;
constexpr float WaveBaseDamp = 0.0005f;
constexpr float WaveLateDamp = 0.012f;
constexpr float EnvelopeHold = 0.985f;        // удержание пика огибающей за шаг волны (~0,17 с)
constexpr float SignMemory = 0.97f;           // память знака фронта: сжатие тёплое, разрежение холодное
constexpr float SignGain = 0.03f;             // вклад знака поля за шаг волны
constexpr int AmplitudeEveryNthStep = 4;      // опорная амплитуда меряется гистограммой раз в 4 шага
// Наблюдение поля (огибающая, знак, экспозиция, ореол) — раз в 2 шага волны: оно в несколько раз дороже самого
// шага (десять массивов против трёх), а меняется медленно. Постоянные за шаг пересчитаны на шаг наблюдения, так
// что затухание и накопление идут с прежней скоростью. Слабому телефону (X527) это вдвое снижает цену волны.
constexpr int ObserveEveryNthStep = 2;
constexpr float ObservedEnvelopeHold = EnvelopeHold * EnvelopeHold;
constexpr float ObservedSignMemory = SignMemory * SignMemory;
constexpr float ObservedSignGain = SignGain * (1 + SignMemory);
constexpr float ObservedExposureSteps = ObserveEveryNthStep;
static_assert(AmplitudeEveryNthStep % ObserveEveryNthStep == 0, "amplitude is measured on observed steps");
constexpr float AmplitudeDecayPerMeasure = 0.996f * 0.996f * 0.996f * 0.996f; // и опускается на 0,4% за шаг
constexpr float WaveExposure = 0.0035f;       // экспозиция пикселя буквы за шаг волны

// Искры: шаг 60 Гц, за шаг до трёх клеток.
constexpr double SparkStep = 1.0 / 60.0;
constexpr int SparkCount = 96;

// Неповторимость запуска: главный подрыв смещается, его искры летят неравномерно по направлениям, а вслед за ним
// в случайных точках вдоль надписи рвутся несколько вторичных — у каждого запуска свой рисунок старта.
constexpr float MainJitterX = 14.0f;          // смещение главного подрыва, клетки
constexpr float MainJitterY = 2.0f;
constexpr float DirectionWeightMin = 0.3f;    // разброс плотности искр по 8 направлениям
constexpr float DirectionWeightMax = 1.7f;
constexpr int SecondaryMin = 2;               // вторичных подрывов
constexpr int SecondaryMax = 4;
constexpr double SecondaryDelayMin = 0.08;    // после главного, с
constexpr double SecondaryDelayMax = 0.45;
constexpr float SecondarySpreadX = 45.0f;     // вдоль надписи от главного, клетки
constexpr float SecondarySpreadY = 5.0f;
constexpr float SecondaryAmplitudeMin = 1.5f;
constexpr float SecondaryAmplitudeMax = 3.5f;
constexpr float SparksPerAmplitude = SparkCount / BlastAmplitude;

// Стили движения искр (FxLogoSparkStyle).
constexpr float Pi = 3.14159265f;
constexpr float QuarterPi = Pi / 4;
constexpr float LatticeTurnChance = 0.05f;   // 90°: шанс свернуть под прямым углом за шаг
constexpr float SmoothTurnMemory = 0.85f;    // плавный: угловая скорость затухает и блуждает
constexpr float SmoothTurnNoise = 0.05f;     // рад за шаг
constexpr float RaggedTurnNoise = 0.55f;     // рваный: угол дёргается каждый шаг, рад
constexpr float LetterBounceNoise = 0.5f;    // разброс отскока от буквы в непрерывных стилях, рад
constexpr float SmoothSplitMin = 0.35f;      // половина угла бифуркации, рад
constexpr float SmoothSplitMax = 0.8f;
constexpr float RaggedSplitMin = 0.5f;
constexpr float RaggedSplitMax = 1.2f;
// Gravity style (FX Steam Launcher): speed in cells per spark step (60 Hz), pull towards the bottom.
constexpr float GravityPerStep = 0.045f;
constexpr float GravityMaxSpeed = 4.0f;
constexpr float GravityBounce = 0.55f;      // speed kept after hitting the floor or a letter
constexpr int SparkCap = 2500;

// Характер запуска: плотность искр, частота бифуркаций, резкость поворотов и дробление на субчастицы
// выбираются заново на каждый запуск поверх стиля.
constexpr float DensityMin = 0.6f;            // множитель числа искр подрыва
constexpr float DensityMax = 1.6f;
constexpr float SplitChanceMin = 0.03f;       // шанс бифуркации за шаг
constexpr float SplitChanceMax = 0.10f;
constexpr float TurnScaleMin = 0.5f;          // множитель резкости поворотов
constexpr float TurnScaleMax = 1.8f;
constexpr float ShatterLaunchChance = 0.6f;   // доля запусков, где искры дробятся на субчастицы
constexpr float ShatterChanceMin = 0.008f;    // шанс дробления за шаг
constexpr float ShatterChanceMax = 0.025f;
constexpr float ShatterMinEnergy = 0.5f;
constexpr int ShatterPiecesMin = 3;
constexpr int ShatterPiecesMax = 6;
constexpr float ShatterEnergy = 0.55f;        // доля энергии каждой субчастицы
constexpr float ShatterFanMin = 0.4f;         // половина веера субчастиц, рад
constexpr float ShatterFanMax = 1.2f;
constexpr float SparkSplitMinEnergy = 0.3f;
constexpr float SparkSplitEnergy = 0.85f;
constexpr float SparkLetterReflect = 0.3f;
constexpr float SparkExposure = 0.08f;
constexpr float SparkEnergyDecay = 0.986f;
constexpr float SparkMinEnergy = 0.10f;
constexpr float TrailDecayEarly = 0.84f;
constexpr float TrailDecayLate = 0.92f;
constexpr float CrystallizePerStep = 0.25f;
constexpr float CrystallizePerSecond = 3.6f;

// Отображение газа.
constexpr float GasThreshold = 0.12f;
constexpr float GasRange = 0.7f;
constexpr float GasMax = 1.3f;
constexpr float GasGamma = 1.3f;
constexpr float DisplayDecayPer30HzFrame = 0.80f; // инерция угасания точки: 0,8 за кадр 30 Гц
constexpr float DisplayDecayFrameRate = 30.0f;
constexpr int GasGammaSteps = 256;
constexpr float LetterMaxBrightness = 0.95f;
constexpr float SparkMaxBrightness = 1.2f;
constexpr float LetterMaskThreshold = 0.4f * 255.0f;
constexpr float HaloLevel = 0.62f;
constexpr float LetterBloom = 0.3f;
constexpr float GasCloud = 0.5f;                  // мягкое облако вокруг газа, канал B.b

// Вспышка подрыва: нарастает за 80 мс до подрыва, гаснет экспоненциально.
constexpr double FlashRise = 0.08;
constexpr double FlashDecay = 0.10;

const int8_t DirX[8] = { 1, 1, 0, -1, -1, -1, 0, 1 };
const int8_t DirY[8] = { 0, 1, 1, 1, 0, -1, -1, -1 };

float Smooth(double a, double b, double t)
{
    double u = (t - a) / (b - a);
    u = u < 0 ? 0 : (u > 1 ? 1 : u);
    return (float)(u * u * (3 - 2 * u));
}

float Clamp(float v, float lo, float hi) { return v < lo ? lo : (v > hi ? hi : v); }

} // namespace

using FxLaunchLogo::Random;

struct FxLogoSim
{
    int nx = 0, ny = 0, n = 0;
    /// Подрыв: импульс давления волны и сноп искр в одной клетке в момент time.
    struct Detonation
    {
        double time;
        int x, y;
        float amplitude;
        float directionWeight[8];
        bool waveDone;
        bool sparksDone;
    };
    std::vector<Detonation> detonations; // первый — главный
    Random random{ 0 };

    std::vector<uint8_t> letter;    // 1 — пиксель буквы
    std::vector<float> haloKeep;    // уровень ореола, который точка может запомнить
    std::vector<float> c2, invC2;
    std::vector<float> exposureWeight; // экспозиция за шаг волны: WaveExposure у букв, 0 вне их

    // Волна.
    std::vector<float> u, up, energy;
    std::vector<float> envelope, sign;
    double waveTime = 0;
    int waveStepIndex = 0;
    float amplitude = -1; // < 0 — ещё не измерена
    bool blasted = false; // главный подрыв уже был

    // Искры, SoA.
    FxLogoSparkStyle style = FxLogoSparkLattice45;
    // Характер запуска (RollCharacter).
    float density = 1;        // множитель числа искр подрыва
    float splitChance = 0;    // шанс бифуркации за шаг
    float turnScale = 1;      // множитель резкости поворотов
    float shatterChance = 0;  // шанс дробления на субчастицы за шаг; 0 — в этом запуске не дробятся
    std::vector<float> px, py;        // клетки; у искр на сетке — целые
    std::vector<float> ang, omega;    // направление и угловая скорость непрерывных стилей, рад
    std::vector<uint8_t> dir, speed;
    std::vector<float> spark;
    double sparkTime = 0;
    bool sparksBorn = false; // искры главного подрыва уже выпущены
    std::vector<float> trail;

    // Буквы и ореол.
    std::vector<float> exposure, halo;
    std::vector<uint8_t> grown;

    // События для звука за текущий кадр: подрывы — по одному, бифуркации, дробления и проявления — суммой
    // с суммой позиций (в кадре их десятки, звуку хватает числа и средней точки).
    std::vector<FxLogoSimEvent> events;
    struct Tally
    {
        float count = 0;
        float xSum = 0;
        void Add(float amount, float x) { count += amount; xSum += amount * x; }
    };
    Tally splits, shatters, lettersLit;
    std::vector<uint8_t> letterReported; // пиксель буквы уже попал в событие проявления
    bool chargeSent = false;
    bool mergeSent = false;
    // Средняя яркость газа по экрану мала (большая часть точек тёмная): множитель приводит её к 0..1 для гула.
    static constexpr float GasSoundGain = 6.0f;

    // Отображение.
    std::vector<float> display;
    float gasGamma[GasGammaSteps];
    std::vector<uint8_t> cellsA, cellsB;
    double frameTime = -1;
    bool finishedFrameBuilt = false;
    FxLogoSimFrame frame{};

    // Клеточные поля на видеокарте (FxLogoSimDesc.gpuFields): ядро копит работу кадра, видеокарта её считает.
    bool gpu = false;
    std::vector<FxLogoGpuWaveStep> gpuWaveSteps;
    std::vector<FxLogoGpuBlast> gpuBlasts;
    std::vector<FxLogoGpuSparkStep> gpuSparkSteps;
    std::vector<FxLogoGpuDeposit> gpuDeposits;
    // Клетка уже получила проход искр на шаге sparkStepNumber: тогда depositIndex — её запись в gpuDeposits.
    std::vector<uint32_t> depositStamp;
    std::vector<int32_t> depositIndex;
    uint32_t sparkStepNumber = 0;
    FxLogoGpuWork gpuWork{};
    // Шаги замера амплитуды с прошлого замера видеокарты: затухание амплитуды за них.
    int measuresSinceFeedback = 0;
    int gasCells = 0;
    float feedbackGas = 0;

    void Init(const FxLogoSimDesc& d)
    {
        nx = d.nx;
        ny = d.ny;
        n = nx * ny;
        gpu = d.gpuFields != 0;
        random = Random(d.seed);
        style = d.style;
        RollCharacter();
        PlanDetonations(d.blastX, d.blastY);

        letter.resize(n);
        haloKeep.resize(n);
        for (int y = 0; y < ny; y++)
        {
            for (int x = 0; x < nx; x++)
            {
                const int i = y * nx + x;
                letter[i] = d.letterAlpha[i] > LetterMaskThreshold ? 1 : 0;
                const float dx = ((float)x + 0.45f - d.haloX) / d.haloRx;
                const float dy = ((float)y + 0.45f - d.haloY) / d.haloRy;
                haloKeep[i] = letter[i] ? 0.0f : expf(-(dx * dx + dy * dy)) * HaloLevel;
                gasCells += letter[i] ? 0 : 1;
            }
        }
        events.reserve(64);

        if (gpu)
        {
            // Поля живут на видеокарте; ядру нужны только проходы искр по клеткам.
            depositStamp.assign(n, 0);
            depositIndex.assign(n, 0);
        }
        else
        {
            c2.resize(n);
            invC2.resize(n);
            exposureWeight.resize(n);
            for (int i = 0; i < n; i++)
            {
                c2[i] = letter[i] ? WaveC2Letter : WaveC2Air;
                invC2[i] = 1.0f / c2[i];
                exposureWeight[i] = letter[i] ? WaveExposure : 0.0f;
            }
            u.assign(n, 0);
            up.assign(n, 0);
            energy.assign(n, 0);
            envelope.assign(n, 0);
            sign.assign(n, 0);
            trail.assign(n, 0);
            exposure.assign(n, 0);
            halo.assign(n, 0);
            grown.assign(n, 0);
            letterReported.assign(n, 0);
            display.assign(n, 0);
            cellsA.assign(n * 4, 0);
            cellsB.assign(n * 4, 0);
            for (int k = 0; k < GasGammaSteps; k++)
                gasGamma[k] = powf(GasMax * (float)k / (GasGammaSteps - 1), GasGamma);
        }

        px.reserve(SparkCap);
        py.reserve(SparkCap);
        dir.reserve(SparkCap);
        speed.reserve(SparkCap);
        spark.reserve(SparkCap);
        ang.reserve(SparkCap);
        omega.reserve(SparkCap);
    }

    /// Цепочка подрывов этого запуска: главный в центре надписи со смещением и вторичные вдоль неё.
    void PlanDetonations(int centerX, int centerY)
    {
        auto range = [this](float lo, float hi) { return lo + (hi - lo) * random.Uniform(); };
        auto make = [&](double time, float x, float y, float strength) {
            Detonation det{};
            det.time = time;
            det.x = std::min(std::max((int)lroundf(x), 0), nx - 1);
            det.y = std::min(std::max((int)lroundf(y), 0), ny - 1);
            det.amplitude = strength;
            for (float& w : det.directionWeight)
                w = range(DirectionWeightMin, DirectionWeightMax);
            detonations.push_back(det);
        };

        make(BlastTime, centerX + range(-MainJitterX, MainJitterX), centerY + range(-MainJitterY, MainJitterY), BlastAmplitude);
        const int secondary = SecondaryMin + (int)(random.Uniform() * (SecondaryMax - SecondaryMin + 1));
        for (int k = 0; k < secondary; k++)
        {
            make(BlastTime + range((float)SecondaryDelayMin, (float)SecondaryDelayMax),
                 detonations[0].x + range(-SecondarySpreadX, SecondarySpreadX),
                 detonations[0].y + range(-SecondarySpreadY, SecondarySpreadY),
                 range(SecondaryAmplitudeMin, SecondaryAmplitudeMax));
        }
    }

    /// Гауссов импульс давления в клетке подрыва.
    void Blast(const Detonation& det)
    {
        const int r = (int)ceilf(BlastSigma * 6);
        for (int y = std::max(det.y - r, 0); y <= std::min(det.y + r, ny - 1); y++)
        {
            for (int x = std::max(det.x - r, 0); x <= std::min(det.x + r, nx - 1); x++)
            {
                const float dx = (float)(x - det.x), dy = (float)(y - det.y);
                const float b = expf(-(dx * dx + dy * dy) / (2 * BlastSigma * BlastSigma)) * det.amplitude;
                u[y * nx + x] += b;
                up[y * nx + x] += b;
            }
        }
    }

    /// 99,5-й перцентиль энергии волны по гистограмме: O(n) без сортировки. Общий для поля на CPU и замера видеокарты.
    static float MeasureAmplitude(const float* values, int count)
    {
        float maxE = 0;
        for (int i = 0; i < count; i++)
            maxE = std::max(maxE, values[i]);
        if (maxE <= 0)
            return 1e-6f;

        constexpr int Bins = 1024;
        uint32_t hist[Bins] = {};
        const float scale = (Bins - 1) / maxE;
        for (int i = 0; i < count; i++)
            hist[(int)(values[i] * scale)]++;

        const uint32_t above = (uint32_t)(count * 0.005f);
        uint32_t total = 0;
        for (int b = Bins - 1; b >= 0; b--)
        {
            total += hist[b];
            if (total > above)
                return std::max((float)(b + 1) / scale, 1e-6f);
        }
        return 1e-6f;
    }

    /// Один шаг волны по строке y. Шаблон и отдельный цикл середины строки без ветвлений нужны, чтобы
    /// компилятор векторизовал внутренний цикл (NEON): края строки — отдельно, условие Неймана на них.
    /// Observe — шаг наблюдения поля, Measure — ещё и энергия для опорной амплитуды.
    template <bool Observe, bool Measure>
    void WaveRow(int y, float damp, float invA)
    {
        const int row = y * nx;
        const float* uc = &u[row];
        const float* uN = y > 0 ? uc - nx : uc;
        const float* uS = y < ny - 1 ? uc + nx : uc;
        float* upr = &up[row];
        const float* c2r = &c2[row];
        const float* invC2r = &invC2[row];
        const float* expoW = &exposureWeight[row];
        const float* keep = &haloKeep[row];
        float* envr = &envelope[row];
        float* signr = &sign[row];
        float* expr = &exposure[row];
        float* halor = &halo[row];
        float* energyr = &energy[row];

        auto cell = [&](int x, float left, float right) __attribute__((always_inline))
        {
            const float c = uc[x];
            const float l = left + right + uN[x] + uS[x] - 4 * c;
            const float next = (2 * c - upr[x] + c2r[x] * l) * damp;
            upr[x] = next;
            if (!Observe)
                return;

            // Огибающая энергии: потенциальная + кинетическая, не осциллирует со знаком поля.
            const float vel = next - c;
            const float e = sqrtf(next * next + vel * vel * invC2r[x]);
            if (Measure)
                energyr[x] = e;
            const float env = std::max(std::min(e * invA, 1.5f), envr[x] * ObservedEnvelopeHold);
            envr[x] = env;
            signr[x] = signr[x] * ObservedSignMemory + ObservedSignGain * ((float)(next > 0) - (float)(next < 0));
            expr[x] += env * expoW[x] * ObservedExposureSteps;
            halor[x] = std::max(halor[x], std::min(env, 1.0f) * keep[x]);
        };

        cell(0, uc[0], uc[1]);
        // Итерации независимы: клетка x пишет только свои элементы массивов, а поле u в цикле только читается.
        // Без подсказки clang NDK не векторизует активную ветку (не доказывает независимость десяти массивов),
        // и шаг волны на Android выходил в несколько раз дороже, чем на iOS.
#pragma clang loop vectorize(assume_safety)
        for (int x = 1; x < nx - 1; x++)
            cell(x, uc[x - 1], uc[x + 1]);
        cell(nx - 1, uc[nx - 2], uc[nx - 1]);
    }

    void WaveStepOnce(double t)
    {
        const size_t blastFirst = gpuBlasts.size();
        for (Detonation& det : detonations)
        {
            if (!det.waveDone && t >= det.time - WaveStep * 0.5)
            {
                if (gpu)
                    gpuBlasts.push_back({ (float)det.x, (float)det.y, det.amplitude });
                else
                    Blast(det);
                det.waveDone = true;
            }
        }
        blasted = detonations[0].waveDone;
        // До главного подрыва поле нулевое: считать нечего.
        if (!blasted)
            return;

        if (gpu)
        {
            const bool activeGpu = t > BlastTime;
            FxLogoGpuWaveStep step{};
            step.damp = 1.0f - (WaveBaseDamp + WaveLateDamp * Smooth(WaveDampStart, WaveDampEnd, t));
            step.invA = activeGpu && amplitude > 0 ? 1.0f / amplitude : 0.0f;
            step.observe = activeGpu && waveStepIndex % ObserveEveryNthStep == 0;
            step.blastFirst = (int32_t)blastFirst;
            step.blastCount = (int32_t)(gpuBlasts.size() - blastFirst);
            gpuWaveSteps.push_back(step);
            if (activeGpu && waveStepIndex % AmplitudeEveryNthStep == 0)
                measuresSinceFeedback++;
            if (activeGpu)
                waveStepIndex++;
            return;
        }

        const float damp = 1.0f - (WaveBaseDamp + WaveLateDamp * Smooth(WaveDampStart, WaveDampEnd, t));
        const bool active = t > BlastTime;
        const bool observe = active && waveStepIndex % ObserveEveryNthStep == 0;
        const bool measure = active && waveStepIndex % AmplitudeEveryNthStep == 0;
        const float invA = active && amplitude > 0 ? 1.0f / amplitude : 0.0f;

        // Новое поле пишется на место прошлого (up), затем буферы меняются местами.
        for (int y = 0; y < ny; y++)
        {
            if (measure)
                WaveRow<true, true>(y, damp, invA);
            else if (observe)
                WaveRow<true, false>(y, damp, invA);
            else
                WaveRow<false, false>(y, damp, invA);
        }
        u.swap(up);

        if (measure)
        {
            // Опорная амплитуда: вверх сразу, вниз медленно — экран не «дышит» яркостью.
            const float a = MeasureAmplitude(energy.data(), n);
            if (amplitude < 0 || a > amplitude)
                amplitude = a;
            else
                amplitude = amplitude * AmplitudeDecayPerMeasure + a * (1 - AmplitudeDecayPerMeasure);
        }
        if (active)
            waveStepIndex++;
    }

    /// Сноп искр подрыва: число по силе, направления по весам этого подрыва, скорость случайна.
    void BurstSparks(const Detonation& det)
    {
        const bool orthogonal = style == FxLogoSparkLattice90;
        float total = 0;
        for (int q = 0; q < 8; q++)
            total += orthogonal && (q & 1) ? 0.0f : det.directionWeight[q];
        const int count = (int)lroundf(det.amplitude * SparksPerAmplitude * density);
        for (int k = 0; k < count && spark.size() < SparkCap; k++)
        {
            float pick = random.Uniform() * total;
            uint8_t d = 0;
            for (; d < 7; d++)
            {
                const float w = orthogonal && (d & 1) ? 0.0f : det.directionWeight[d];
                if (pick < w)
                    break;
                pick -= w;
            }
            px.push_back((float)det.x);
            py.push_back((float)det.y);
            dir.push_back(d);
            // Непрерывные стили расходятся веером вокруг выбранного направления сетки.
            ang.push_back((float)d * QuarterPi + (random.Uniform() - 0.5f) * QuarterPi);
            omega.push_back(0);
            const float r = random.Uniform();
            speed.push_back(r < 0.3f ? 1 : (r < 0.65f ? 2 : 3));
            spark.push_back(0.85f + 0.15f * random.Uniform());
        }
    }

    /// Нормальное распределение (Бокс — Мюллер), σ = 1.
    float Gaussian()
    {
        const float u1 = std::max(random.Uniform(), 1e-7f);
        return sqrtf(-2.0f * logf(u1)) * cosf(2.0f * Pi * random.Uniform());
    }

    /// Характер этого запуска поверх стиля искр.
    void RollCharacter()
    {
        auto range = [this](float lo, float hi) { return lo + (hi - lo) * random.Uniform(); };
        density = range(DensityMin, DensityMax);
        splitChance = range(SplitChanceMin, SplitChanceMax);
        turnScale = range(TurnScaleMin, TurnScaleMax);
        shatterChance = random.Uniform() < ShatterLaunchChance ? range(ShatterChanceMin, ShatterChanceMax) : 0.0f;
    }

    /// Дробление: искра k рвётся на несколько субчастиц веером, каждая слабее и гаснет раньше.
    void Shatter(size_t k)
    {
        const int pieces = ShatterPiecesMin + (int)(random.Uniform() * (ShatterPiecesMax - ShatterPiecesMin + 1));
        const float fan = ShatterFanMin + (ShatterFanMax - ShatterFanMin) * random.Uniform();
        const bool orthogonal = style == FxLogoSparkLattice90;
        spark[k] *= ShatterEnergy;
        shatters.Add((float)pieces, px[k] / (float)nx);
        const uint8_t baseDir = dir[k];
        const float baseAng = ang[k];
        for (int p = 0; p < pieces && spark.size() < SparkCap; p++)
        {
            size_t piece = k;
            if (p > 0)
            {
                CloneSpark(k);
                piece = spark.size() - 1;
            }
            const float fanPos = (float)p / (float)(pieces - 1) * 2.0f - 1.0f; // −1..1 поперёк веера
            // На сетке — ближайшие соседние направления, в непрерывных стилях — ровный веер.
            const int offset = orthogonal ? 2 * (int)lroundf(fanPos) : (int)lroundf(fanPos * 2.0f);
            dir[piece] = (uint8_t)((baseDir + offset + 8) % 8);
            ang[piece] = baseAng + fanPos * fan;
            speed[piece] = (uint8_t)(1 + (int)(random.Uniform() * 3));
        }
    }

    /// Копия искры k для бифуркации; направления родителя и копии задаёт вызывающий.
    void CloneSpark(size_t k)
    {
        px.push_back(px[k]);
        py.push_back(py[k]);
        dir.push_back(dir[k]);
        ang.push_back(ang[k]);
        omega.push_back(omega[k]);
        speed.push_back(speed[k]);
        spark.push_back(spark[k]);
    }

    /// Запись прохода искр по клетке i на этом шаге искр (поля на видеокарте): одна на клетку за шаг.
    FxLogoGpuDeposit& Deposit(int i)
    {
        if (depositStamp[i] != sparkStepNumber)
        {
            depositStamp[i] = sparkStepNumber;
            depositIndex[i] = (int32_t)gpuDeposits.size();
            gpuDeposits.push_back({ (float)(i % nx), (float)(i / nx), 0.0f, 0.0f });
        }
        return gpuDeposits[depositIndex[i]];
    }

    /// След искры силы value в клетке i.
    void MarkTrail(int i, float value)
    {
        if (gpu)
        {
            FxLogoGpuDeposit& d = Deposit(i);
            d.trail = std::max(d.trail, value);
        }
        else
            trail[i] = std::max(trail[i], value);
    }

    /// Отмечает проход искры k через клетку (x, y): след, экспозиция буквы; true — буква отразила искру.
    bool TouchCell(size_t k, int x, int y)
    {
        const int i = y * nx + x;
        if (!letter[i])
            return false;
        // Пиксель буквы проявляется проходом искры, иногда отражает её назад.
        if (gpu)
            Deposit(i).exposure += spark[k] * SparkExposure;
        else
            exposure[i] += spark[k] * SparkExposure;
        return random.Uniform() < SparkLetterReflect;
    }

    /// Шаг искры по сетке: 8 направлений (45°) или 4 (90°), за подшаг ровно одна клетка.
    void MoveLatticeSpark(size_t k)
    {
        const bool orthogonal = style == FxLogoSparkLattice90;
        // Дорожки платы: искра 90° изредка сворачивает под прямым углом.
        if (orthogonal && random.Uniform() < LatticeTurnChance * turnScale)
            dir[k] = (uint8_t)((dir[k] + (random.Uniform() < 0.5f ? 2 : 6)) % 8);

        for (int sub = 0; sub < 3; sub++)
        {
            const int x = (int)px[k], y = (int)py[k];
            if (speed[k] > sub)
            {
                int dx = DirX[dir[k]], dy = DirY[dir[k]];
                int nxp = x + dx, nyp = y + dy;
                // Отражение от краёв экрана.
                if (nxp < 0 || nxp >= nx || nyp < 0 || nyp >= ny)
                {
                    if (nxp < 0 || nxp >= nx)
                        dx = -dx;
                    if (nyp < 0 || nyp >= ny)
                        dy = -dy;
                    for (uint8_t q = 0; q < 8; q++)
                    {
                        if (DirX[q] == dx && DirY[q] == dy)
                            dir[k] = q;
                    }
                    nxp = std::min(std::max(nxp, 0), nx - 1);
                    nyp = std::min(std::max(nyp, 0), ny - 1);
                }
                if (TouchCell(k, nxp, nyp))
                {
                    const int turn = orthogonal ? 2 * ((int)(random.Uniform() * 3) - 1) : (int)(random.Uniform() * 3) - 1;
                    dir[k] = (uint8_t)((dir[k] + 4 + turn + 8) % 8);
                    nxp = x;
                    nyp = y;
                }
                px[k] = (float)nxp;
                py[k] = (float)nyp;
            }
            const int i = (int)py[k] * nx + (int)px[k];
            MarkTrail(i, spark[k]);
        }
    }

    /// Шаг искры с непрерывным направлением: плавно (угловая скорость блуждает) или рвано (угол дёргается каждый шаг).
    void MoveFreeSpark(size_t k)
    {
        if (style == FxLogoSparkGravity)
        {
            MoveFallingSpark(k);
            return;
        }
        if (style == FxLogoSparkSmooth)
        {
            omega[k] = omega[k] * SmoothTurnMemory + Gaussian() * SmoothTurnNoise * turnScale;
            ang[k] += omega[k];
        }
        else
            ang[k] += Gaussian() * RaggedTurnNoise * turnScale;

        const int steps = speed[k];
        for (int sub = 0; sub < steps; sub++)
        {
            const float x0 = px[k], y0 = py[k];
            float x = x0 + cosf(ang[k]);
            float y = y0 + sinf(ang[k]);
            // Зеркальное отражение от краёв экрана.
            if (x < 0 || x >= nx)
            {
                ang[k] = Pi - ang[k];
                x = std::min(std::max(x, 0.0f), nx - 0.001f);
            }
            if (y < 0 || y >= ny)
            {
                ang[k] = -ang[k];
                y = std::min(std::max(y, 0.0f), ny - 0.001f);
            }
            if (TouchCell(k, (int)x, (int)y))
            {
                ang[k] += Pi + Gaussian() * LetterBounceNoise;
                x = x0;
                y = y0;
            }
            px[k] = x;
            py[k] = y;
            const int i = (int)y * nx + (int)x;
            MarkTrail(i, spark[k]);
        }
    }

    /// Gravity style: the angle and omega (speed, cells per step) make a velocity that gravity bends
    /// down, so sparks arc over and fall; the floor and letters bounce them with some speed lost.
    void MoveFallingSpark(size_t k)
    {
        const float v0 = omega[k] > 0 ? omega[k] : (float)speed[k];
        const float vx = cosf(ang[k]) * v0, vy = sinf(ang[k]) * v0 + GravityPerStep;
        omega[k] = std::min(sqrtf(vx * vx + vy * vy), GravityMaxSpeed);
        ang[k] = atan2f(vy, vx);
        const int steps = std::max(1, (int)lroundf(omega[k]));
        const float stride = omega[k] / (float)steps;
        for (int sub = 0; sub < steps; sub++)
        {
            const float x0 = px[k], y0 = py[k];
            float x = x0 + cosf(ang[k]) * stride;
            float y = y0 + sinf(ang[k]) * stride;
            if (x < 0 || x >= nx)
            {
                ang[k] = Pi - ang[k];
                x = std::min(std::max(x, 0.0f), nx - 0.001f);
            }
            if (y < 0 || y >= ny)
            {
                ang[k] = -ang[k];
                if (y >= ny)
                    omega[k] *= GravityBounce;
                y = std::min(std::max(y, 0.0f), ny - 0.001f);
            }
            if (TouchCell(k, (int)x, (int)y))
            {
                ang[k] += Pi + Gaussian() * LetterBounceNoise;
                omega[k] *= GravityBounce;
                x = x0;
                y = y0;
            }
            px[k] = x;
            py[k] = y;
            MarkTrail((int)y * nx + (int)x, spark[k]);
        }
    }

    /// Пиксели букв, граничащие с проявленными, получают добавку экспозиции.
    void Crystallize(float amount)
    {
        for (int i = 0; i < n; i++)
            grown[i] = exposure[i] >= 1.0f;
        for (int y = 0; y < ny; y++)
        {
            for (int x = 0; x < nx; x++)
            {
                const int i = y * nx + x;
                if (!letter[i])
                    continue;
                const bool near = (x > 0 && grown[i - 1]) || (x < nx - 1 && grown[i + 1]) || (y > 0 && grown[i - nx]) || (y < ny - 1 && grown[i + nx]);
                if (near)
                    exposure[i] += amount;
            }
        }
    }

    void SparkStepOnce(double t)
    {
        // Номер шага для записей проходов искр: клетка в шаге — одна запись.
        sparkStepNumber++;
        const size_t depositFirst = gpuDeposits.size();
        for (Detonation& det : detonations)
        {
            if (!det.sparksDone && t >= det.time)
            {
                BurstSparks(det);
                det.sparksDone = true;
                events.push_back({ FxLogoSimEventBlast, (float)det.x / (float)nx, det.amplitude / BlastAmplitude });
            }
        }
        sparksBorn = detonations[0].sparksDone;
        if (!sparksBorn)
            return;

        // Бифуркация: частица делится на две — под ±45° или ±90° на сетке, веером в непрерывных стилях;
        // в части запусков сильные искры ещё и дробятся на субчастицы.
        if (t <= SplitEndTime)
        {
            const size_t count = spark.size();
            for (size_t k = 0; k < count && spark.size() < SparkCap; k++)
            {
                if (shatterChance > 0 && spark[k] > ShatterMinEnergy && random.Uniform() < shatterChance)
                {
                    Shatter(k);
                    continue;
                }
                if (random.Uniform() >= splitChance || spark[k] <= SparkSplitMinEnergy)
                    continue;
                spark[k] *= SparkSplitEnergy;
                splits.Add(1, px[k] / (float)nx);
                CloneSpark(k);
                const size_t child = spark.size() - 1;
                if (style == FxLogoSparkLattice45 || style == FxLogoSparkLattice90)
                {
                    const int step = style == FxLogoSparkLattice90 ? 2 : 1;
                    dir[k] = (uint8_t)((dir[k] + 8 - step) % 8);
                    dir[child] = (uint8_t)((dir[child] + step) % 8);
                }
                else
                {
                    const float spread = style != FxLogoSparkRagged ? SmoothSplitMin + (SmoothSplitMax - SmoothSplitMin) * random.Uniform()
                                                                     : RaggedSplitMin + (RaggedSplitMax - RaggedSplitMin) * random.Uniform();
                    ang[k] -= spread;
                    ang[child] += spread;
                }
            }
        }

        const size_t count = spark.size();
        const bool lattice = style == FxLogoSparkLattice45 || style == FxLogoSparkLattice90;
        for (size_t k = 0; k < count; k++)
        {
            if (lattice)
                MoveLatticeSpark(k);
            else
                MoveFreeSpark(k);
            spark[k] *= SparkEnergyDecay;
        }

        // Погасшие искры удаляются без сохранения порядка.
        for (size_t k = 0; k < spark.size();)
        {
            if (spark[k] > SparkMinEnergy)
            {
                k++;
                continue;
            }
            const size_t last = spark.size() - 1;
            px[k] = px[last]; py[k] = py[last]; dir[k] = dir[last]; ang[k] = ang[last]; omega[k] = omega[last];
            speed[k] = speed[last]; spark[k] = spark[last];
            px.pop_back(); py.pop_back(); dir.pop_back(); ang.pop_back(); omega.pop_back(); speed.pop_back(); spark.pop_back();
        }

        const float trailDecay = t > SplitEndTime ? TrailDecayLate : TrailDecayEarly;
        if (gpu)
        {
            gpuSparkSteps.push_back({ (int32_t)depositFirst, (int32_t)(gpuDeposits.size() - depositFirst),
                                      t > CrystallizeTime ? CrystallizePerStep : 0.0f, trailDecay });
            return;
        }

        if (t > CrystallizeTime)
            Crystallize(CrystallizePerStep);

        for (int i = 0; i < n; i++)
        {
            halo[i] = std::max(halo[i], std::min(trail[i], 1.0f) * haloKeep[i]);
            trail[i] *= trailDecay;
        }
    }

    /// Значение 0..FxLogoSimValueScale в байт текстуры.
    static uint8_t Pack(float v)
    {
        return (uint8_t)(Clamp(v * (255.0f / FxLogoSimValueScale), 0, 255) + 0.5f);
    }

    /// Гамма яркости газа таблицей: powf на каждую точку каждого кадра заметно дороже всего остального кадра.
    float GasLevel(float envelopeValue) const
    {
        const float g = Clamp((envelopeValue - GasThreshold) / GasRange, 0, GasMax);
        return gasGamma[(int)(g * ((GasGammaSteps - 1) / GasMax))];
    }

    void BuildFrame(double t, float dt)
    {
        const float fade = 1.0f - Smooth(GasFadeStart, GasFadeEnd, t);
        const float merge = Smooth(MergeStart, MergeEnd, t);
        const float displayDecay = powf(DisplayDecayPer30HzFrame, dt * DisplayDecayFrameRate);
        const float crystallize = t > CrystallizeTime ? CrystallizePerSecond * dt : 0.0f;

        if (gpu)
        {
            // Клетки кадра собирает видеокарта; проявившиеся буквы и газ приходят её замером (GpuFeedback).
            gpuWork.buildFrame = 1;
            gpuWork.fade = fade;
            gpuWork.merge = merge;
            gpuWork.displayDecay = displayDecay;
            gpuWork.crystallize = crystallize;
            frame.cellsA = nullptr;
            frame.cellsB = nullptr;
            FinishFrame(t, merge, feedbackGas);
            return;
        }

        if (crystallize > 0)
            Crystallize(crystallize);

        float gasSum = 0;
        for (int i = 0; i < n; i++)
        {
            uint8_t* a = &cellsA[i * 4];
            uint8_t* b = &cellsB[i * 4];
            if (letter[i])
            {
                const float ex = Clamp(exposure[i], 0, 1);
                const float level = ex * ex * (3 - 2 * ex) * LetterMaxBrightness * (1 - merge);
                a[0] = a[1] = a[2] = a[3] = 0;
                b[0] = Pack(level);
                b[1] = Pack(level * LetterBloom);
                b[2] = b[3] = 0;
                if (exposure[i] >= 1.0f && !letterReported[i])
                {
                    letterReported[i] = 1;
                    lettersLit.Add(1, (float)(i % nx) / (float)nx);
                }
                continue;
            }

            // Точка гаснет с инерцией, а не мигает.
            display[i] = std::max(GasLevel(envelope[i]) * fade, display[i] * displayDecay);
            gasSum += display[i];
            const float sparkLevel = Clamp(trail[i], 0, SparkMaxBrightness) * fade;
            a[0] = Pack(display[i]);
            a[1] = Pack(Clamp(0.5f + 1.5f * sign[i], 0, 1));
            a[2] = Pack(halo[i]);
            a[3] = Pack(sparkLevel);
            b[0] = 0;
            b[1] = Pack(std::max(display[i] - 0.5f, 0.0f) + sparkLevel * 0.5f);
            b[2] = Pack(display[i] * GasCloud);
            b[3] = 0;
        }

        frame.cellsA = cellsA.data();
        frame.cellsB = cellsB.data();
        FinishFrame(t, merge, gasCells > 0 ? Clamp(gasSum / (float)gasCells * GasSoundGain, 0, 1) : 0);
    }

    /// Общая часть кадра: вспышка, конец анимации, события звука и яркость газа.
    void FinishFrame(double t, float merge, float gas)
    {
        frame.merge = merge;
        frame.flash = t < BlastTime - FlashRise ? 0.0f : (float)exp(-std::max(t - BlastTime, 0.0) / FlashDecay) * Smooth(BlastTime - FlashRise, BlastTime, t);
        frame.flashX = (float)detonations[0].x;
        frame.flashY = (float)detonations[0].y;
        frame.finished = t >= FxLogoSimDuration;

        if (!mergeSent && t >= MergeStart)
        {
            mergeSent = true;
            events.push_back({ FxLogoSimEventMerge, 0.5f, 1.0f });
        }
        auto flush = [this](FxLogoSimEventKind kind, Tally& tally) {
            if (tally.count > 0)
                events.push_back({ kind, tally.xSum / tally.count, tally.count });
            tally = Tally{};
        };
        flush(FxLogoSimEventSplit, splits);
        flush(FxLogoSimEventShatter, shatters);
        flush(FxLogoSimEventLetter, lettersLit);
        frame.events = events.data();
        frame.eventCount = (int32_t)events.size();
        frame.gas = gas;
    }

    FxLogoSimFrame Advance(double t)
    {
        if (gpu)
        {
            gpuWaveSteps.clear();
            gpuBlasts.clear();
            gpuSparkSteps.clear();
            gpuDeposits.clear();
            gpuWork.buildFrame = 0;
        }
        if (finishedFrameBuilt)
        {
            frame.eventCount = 0;
            PublishGpuWork();
            return frame;
        }

        events.clear();
        if (!chargeSent && t >= BlastTime - FlashRise)
        {
            chargeSent = true;
            events.push_back({ FxLogoSimEventCharge, (float)detonations[0].x / (float)nx, 1.0f });
        }

        while (waveTime <= t)
        {
            WaveStepOnce(waveTime);
            waveTime += WaveStep;
        }
        while (sparkTime <= t)
        {
            SparkStepOnce(sparkTime);
            sparkTime += SparkStep;
        }

        const float dt = frameTime < 0 ? (float)SparkStep : (float)(t - frameTime);
        frameTime = t;
        BuildFrame(t, dt);
        finishedFrameBuilt = frame.finished != 0;
        PublishGpuWork();
        return frame;
    }

    /// Указатели работы видеокарты на массивы этого кадра.
    void PublishGpuWork()
    {
        if (!gpu)
        {
            frame.gpu = nullptr;
            return;
        }
        gpuWork.waveSteps = gpuWaveSteps.data();
        gpuWork.waveStepCount = (int32_t)gpuWaveSteps.size();
        gpuWork.blasts = gpuBlasts.data();
        gpuWork.blastCount = (int32_t)gpuBlasts.size();
        gpuWork.sparkSteps = gpuSparkSteps.data();
        gpuWork.sparkStepCount = (int32_t)gpuSparkSteps.size();
        gpuWork.deposits = gpuDeposits.data();
        gpuWork.depositCount = (int32_t)gpuDeposits.size();
        frame.gpu = &gpuWork;
    }

    /// Замер видеокарты. Опорная амплитуда — тот же 99,5-й перцентиль энергии по клеткам, что у поля на CPU,
    /// а между замерами она затухает за все пропущенные шаги замера разом.
    void GpuFeedback(const FxLogoGpuFeedback& f)
    {
        lettersLit.count += f.lettersLit;
        lettersLit.xSum += f.lettersLitX;
        feedbackGas = gasCells > 0 ? Clamp(f.displaySum / (float)gasCells * GasSoundGain, 0, 1) : 0;

        if (measuresSinceFeedback == 0 || f.energyCount != n)
            return;
        const float a = MeasureAmplitude(f.energy, n);
        // Замер, снятый до подрыва (видеокарта отвечает с опозданием), амплитуду не задаёт.
        if (a <= 1e-6f)
            return;
        if (amplitude < 0 || a > amplitude)
            amplitude = a;
        else
            amplitude = a + (amplitude - a) * powf(AmplitudeDecayPerMeasure, (float)measuresSinceFeedback);
        measuresSinceFeedback = 0;
    }
};

extern "C" FxLogoSim* FxLogoSimCreate(const FxLogoSimDesc* desc)
{
    FxLogoSim* sim = new FxLogoSim();
    sim->Init(*desc);
    return sim;
}

extern "C" void FxLogoSimDestroy(FxLogoSim* sim)
{
    delete sim;
}

extern "C" FxLogoSimFrame FxLogoSimAdvance(FxLogoSim* sim, double t)
{
    return sim->Advance(t);
}

extern "C" FxLogoGpuConstants FxLogoSimGpuConstants(void)
{
    FxLogoGpuConstants c{};
    c.c2Air = WaveC2Air;
    c.c2Letter = WaveC2Letter;
    c.blastSigma = BlastSigma;
    c.envelopeHold = ObservedEnvelopeHold;
    c.signMemory = ObservedSignMemory;
    c.signGain = ObservedSignGain;
    c.waveExposure = WaveExposure * ObservedExposureSteps;
    c.letterMaxBrightness = LetterMaxBrightness;
    c.letterBloom = LetterBloom;
    c.sparkMaxBrightness = SparkMaxBrightness;
    c.gasThreshold = GasThreshold;
    c.gasRange = GasRange;
    c.gasMax = GasMax;
    c.gasGamma = GasGamma;
    c.gasGammaSteps = (float)GasGammaSteps;
    c.gasCloud = GasCloud;
    c.valueScale = FxLogoSimValueScale;
    return c;
}

extern "C" void FxLogoSimGpuStatic(const FxLogoSim* sim, const uint8_t** letter, const float** haloKeep)
{
    *letter = sim->letter.data();
    *haloKeep = sim->haloKeep.data();
}

extern "C" void FxLogoSimGpuFeedback(FxLogoSim* sim, const FxLogoGpuFeedback* feedback)
{
    sim->GpuFeedback(*feedback);
}
