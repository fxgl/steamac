// Source: dnl-client/DnL/Assets/GamesShared/LaunchLogo/Plugins/iOS/FxLaunchLogoSim.cpp @ d67dbcc60e
// Ядро симуляции анимации логотипа. Описание алгоритма — FxLaunchLogoSim.h.
#include "FxLaunchLogoSim.h"
#include "FxLaunchLogoRandom.h"

#include <math.h>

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
// Константы наблюдения учитывают пропущенные шаги, чтобы сохранить скорость затухания и накопления.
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

    // Волна.
    double waveTime = 0;
    int waveStepIndex = 0;
    float amplitude = -1; // < 0 — ещё не измерена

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

    // Отображение.
    double frameTime = -1;
    FxLogoSimFrame frame{};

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

    void Init(const FxLogoSimDesc& d)
    {
        nx = d.nx;
        ny = d.ny;
        n = nx * ny;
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
            }
        }
        depositStamp.assign(n, 0);
        depositIndex.assign(n, 0);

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
        auto make = [&](double time, float x, float y, float strength) {
            Detonation det{};
            det.time = time;
            det.x = std::min(std::max((int)lroundf(x), 0), nx - 1);
            det.y = std::min(std::max((int)lroundf(y), 0), ny - 1);
            det.amplitude = strength;
            for (float& w : det.directionWeight)
                w = random.Range(DirectionWeightMin, DirectionWeightMax);
            detonations.push_back(det);
        };

        make(BlastTime, centerX + random.Range(-MainJitterX, MainJitterX), centerY + random.Range(-MainJitterY, MainJitterY), BlastAmplitude);
        const int secondary = SecondaryMin + (int)(random.Uniform() * (SecondaryMax - SecondaryMin + 1));
        for (int k = 0; k < secondary; k++)
        {
            make(BlastTime + random.Range((float)SecondaryDelayMin, (float)SecondaryDelayMax),
                 detonations[0].x + random.Range(-SecondarySpreadX, SecondarySpreadX),
                 detonations[0].y + random.Range(-SecondarySpreadY, SecondarySpreadY),
                 random.Range(SecondaryAmplitudeMin, SecondaryAmplitudeMax));
        }
    }

    /// 99,5-й перцентиль энергии волны по гистограмме за O(n) без сортировки.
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

    void WaveStepOnce(double t)
    {
        const size_t blastFirst = gpuBlasts.size();
        for (Detonation& det : detonations)
        {
            if (!det.waveDone && t >= det.time - WaveStep * 0.5)
            {
                gpuBlasts.push_back({ (float)det.x, (float)det.y, det.amplitude });
                det.waveDone = true;
            }
        }
        // До главного подрыва поле нулевое: считать нечего.
        if (!detonations[0].waveDone)
            return;

        const bool active = t > BlastTime;
        FxLogoGpuWaveStep step{};
        step.damp = 1.0f - (WaveBaseDamp + WaveLateDamp * Smooth(WaveDampStart, WaveDampEnd, t));
        step.invA = active && amplitude > 0 ? 1.0f / amplitude : 0.0f;
        step.observe = active && waveStepIndex % ObserveEveryNthStep == 0;
        step.blastFirst = (int32_t)blastFirst;
        step.blastCount = (int32_t)(gpuBlasts.size() - blastFirst);
        gpuWaveSteps.push_back(step);
        if (active && waveStepIndex % AmplitudeEveryNthStep == 0)
            measuresSinceFeedback++;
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
        density = random.Range(DensityMin, DensityMax);
        splitChance = random.Range(SplitChanceMin, SplitChanceMax);
        turnScale = random.Range(TurnScaleMin, TurnScaleMax);
        shatterChance = random.Uniform() < ShatterLaunchChance ? random.Range(ShatterChanceMin, ShatterChanceMax) : 0.0f;
    }

    /// Дробление: искра k рвётся на несколько субчастиц веером, каждая слабее и гаснет раньше.
    void Shatter(size_t k)
    {
        const int pieces = ShatterPiecesMin + (int)(random.Uniform() * (ShatterPiecesMax - ShatterPiecesMin + 1));
        const float fan = ShatterFanMin + (ShatterFanMax - ShatterFanMin) * random.Uniform();
        const bool orthogonal = style == FxLogoSparkLattice90;
        spark[k] *= ShatterEnergy;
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
        FxLogoGpuDeposit& d = Deposit(i);
        d.trail = std::max(d.trail, value);
    }

    /// Отмечает проход искры k через клетку (x, y): след, экспозиция буквы; true — буква отразила искру.
    bool TouchCell(size_t k, int x, int y)
    {
        const int i = y * nx + x;
        if (!letter[i])
            return false;
        // Пиксель буквы проявляется проходом искры, иногда отражает её назад.
        Deposit(i).exposure += spark[k] * SparkExposure;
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
            }
        }
        if (!detonations[0].sparksDone)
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
        gpuSparkSteps.push_back({ (int32_t)depositFirst, (int32_t)(gpuDeposits.size() - depositFirst),
                                  t > CrystallizeTime ? CrystallizePerStep : 0.0f, trailDecay });
    }

    void BuildFrame(double t, float dt)
    {
        const float fade = 1.0f - Smooth(GasFadeStart, GasFadeEnd, t);
        const float merge = Smooth(MergeStart, MergeEnd, t);
        const float displayDecay = powf(DisplayDecayPer30HzFrame, dt * DisplayDecayFrameRate);
        const float crystallize = t > CrystallizeTime ? CrystallizePerSecond * dt : 0.0f;

        gpuWork.buildFrame = 1;
        gpuWork.fade = fade;
        gpuWork.merge = merge;
        gpuWork.displayDecay = displayDecay;
        gpuWork.crystallize = crystallize;

        frame.merge = merge;
        frame.flash = t < BlastTime - FlashRise ? 0.0f : (float)exp(-std::max(t - BlastTime, 0.0) / FlashDecay) * Smooth(BlastTime - FlashRise, BlastTime, t);
        frame.flashX = (float)detonations[0].x;
        frame.flashY = (float)detonations[0].y;
        frame.finished = t >= FxLogoSimDuration;
    }

    FxLogoSimFrame Advance(double t)
    {
        gpuWaveSteps.clear();
        gpuBlasts.clear();
        gpuSparkSteps.clear();
        gpuDeposits.clear();
        gpuWork.buildFrame = 0;
        if (frame.finished)
        {
            PublishGpuWork();
            return frame;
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
        PublishGpuWork();
        return frame;
    }

    /// Указатели работы видеокарты на массивы этого кадра.
    void PublishGpuWork()
    {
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

    /// Учитываем затухание за все шаги с прошлого замера видеокарты.
    void GpuFeedback(const FxLogoGpuFeedback& f)
    {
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
