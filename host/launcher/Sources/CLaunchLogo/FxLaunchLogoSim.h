// Source: dnl-client/DnL/Assets/GamesShared/LaunchLogo/Plugins/iOS/FxLaunchLogoSim.h @ d67dbcc60e
// Симуляция анимации логотипа при запуске: взрыв пиксельного газа на сетке точек логотипа.
// Чистый C/C++ без зависимостей от Apple: собирается и на macOS, чтобы проверять кадры вне устройства.
//
// Алгоритм (концепт согласован 26.11.2026):
//   * волна давления — дискретное волновое уравнение на сетке точек, края экрана отражают
//     (условие Неймана), в пикселях букв волна медленнее (преломление и частичное отражение);
//   * искры — частицы на 8 направлениях сетки: делятся под ±45° (бифуркации), отражаются от краёв
//     и с вероятностью от букв;
//   * точка вне картинки показывает огибающую энергии волны с удержанием пика и гаснет; пиксели букв
//     копят экспозицию и не гаснут, точки ореола запоминают максимум;
//   * к концу газ плавно стихает, недопроявленные пиксели букв дорастают от соседей, затем буквы
//     сливаются в цельный логотип (это делает композит по merge).
#pragma once

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Как движутся искры взрыва.
typedef enum FxLogoSparkStyle
{
    /// По сетке, 8 направлений, бифуркации под ±45°.
    FxLogoSparkLattice45 = 0,
    /// По сетке, 4 направления, бифуркации и повороты под 90° — дорожки платы.
    FxLogoSparkLattice90 = 1,
    /// Непрерывное направление, плавно изгибается.
    FxLogoSparkSmooth = 2,
    /// Непрерывное направление, дёргается каждый шаг — рваные молнии.
    FxLogoSparkRagged = 3,
    /// Continuous direction under gravity: sparks fly out, arc over and fall, bouncing off the floor
    /// (FX Steam Launcher).
    FxLogoSparkGravity = 4,
} FxLogoSparkStyle;

/// Число стилей искр: значения FxLogoSparkStyle идут подряд от 0.
#define FxLogoSparkStyleCount 5

/// Описание сетки и логотипа. Все координаты — в клетках сетки точек.
typedef struct FxLogoSimDesc
{
    int32_t nx;
    int32_t ny;
    /// Альфа букв в центре каждой точки, nx*ny байт, построчно сверху вниз.
    const uint8_t* letterAlpha;
    /// Клетка центра надписи: возле неё рвётся главный подрыв (со случайным смещением).
    int32_t blastX;
    int32_t blastY;
    /// Ореол, который остаётся после анимации: центр и полуоси эллипса.
    float haloX;
    float haloY;
    float haloRx;
    float haloRy;
    /// Зерно случайности: каждый запуск рисует газ по-своему при том же тайминге.
    uint64_t seed;
    /// Как движутся искры.
    FxLogoSparkStyle style;
    /// Не 0 — клеточные поля считает видеокарта (FxLogoGpuWork), ядро ведёт только расписание, подрывы, искры
    /// и события; кадр тогда без cellsA/cellsB.
    int32_t gpuFields;
} FxLogoSimDesc;

/// Значения в байтах кадра: 0..255 соответствует 0..FxLogoSimValueScale.
#define FxLogoSimValueScale 1.5f

/// Что произошло в симуляции между двумя кадрами — для процедурного звука (FxLaunchLogoSound).
typedef enum FxLogoSimEventKind
{
    /// Сейчас рванёт главный подрыв (начало вспышки).
    FxLogoSimEventCharge = 0,
    /// Подрыв; strength — его сила относительно главного (главный — 1).
    FxLogoSimEventBlast = 1,
    /// Бифуркации искр за кадр; strength — сколько их.
    FxLogoSimEventSplit = 2,
    /// Дробления искр на субчастицы за кадр; strength — сколько субчастиц.
    FxLogoSimEventShatter = 3,
    /// Проявившиеся за кадр пиксели букв; strength — сколько их.
    FxLogoSimEventLetter = 4,
    /// Буквы начали сливаться в цельный логотип.
    FxLogoSimEventMerge = 5,
} FxLogoSimEventKind;

typedef struct FxLogoSimEvent
{
    FxLogoSimEventKind kind;
    /// Средняя позиция по горизонтали, 0 — левый край экрана, 1 — правый (стереопанорама).
    float x;
    float strength;
} FxLogoSimEvent;

/// Работа видеокарты за кадр при FxLogoSimDesc.gpuFields. Клеточные поля — те же, что считает ядро на CPU:
/// волна (u, прошлое u), наблюдение (огибающая, знак, экспозиция, ореол), след искр, отображение газа и флаг
/// проявления буквы. Порядок как у ядра: все шаги волны, затем все шаги искр, затем сборка кадра.

/// Шаг волны 400 Гц. observe — шаг наблюдения (огибающая, знак, экспозиция, ореол), остальные — только поле.
typedef struct FxLogoGpuWaveStep
{
    float damp;
    /// 1 / опорная амплитуда; 0 — амплитуда ещё не измерена (огибающая не растёт).
    float invA;
    int32_t observe;
    /// Подрывы на этом шаге: blasts[blastFirst .. blastFirst + blastCount).
    int32_t blastFirst;
    int32_t blastCount;
} FxLogoGpuWaveStep;

/// Гауссов импульс давления подрыва в клетке (x, y).
typedef struct FxLogoGpuBlast
{
    float x;
    float y;
    float amplitude;
} FxLogoGpuBlast;

/// Проход искр через клетку за шаг искр: максимум следа и добавка экспозиции буквы. Клетки шага не повторяются.
typedef struct FxLogoGpuDeposit
{
    float x;
    float y;
    float trail;
    float exposure;
} FxLogoGpuDeposit;

/// Шаг искр 60 Гц: проходы искр deposits[depositFirst .. depositFirst + depositCount), дорастание букв
/// от проявленных соседей на crystallize, ореол по следу и угасание следа в trailDecay раз.
typedef struct FxLogoGpuSparkStep
{
    int32_t depositFirst;
    int32_t depositCount;
    float crystallize;
    float trailDecay;
} FxLogoGpuSparkStep;

typedef struct FxLogoGpuWork
{
    const FxLogoGpuWaveStep* waveSteps;
    int32_t waveStepCount;
    const FxLogoGpuBlast* blasts;
    int32_t blastCount;
    const FxLogoGpuSparkStep* sparkSteps;
    int32_t sparkStepCount;
    const FxLogoGpuDeposit* deposits;
    int32_t depositCount;
    /// 0 — кадр не изменился (анимация в конечном кадре), сборку и замер можно пропустить.
    int32_t buildFrame;
    /// Сборка кадра: угасание газа к концу, доля цельного логотипа, инерция отображения за кадр, дорастание букв.
    float fade;
    float merge;
    float displayDecay;
    float crystallize;
} FxLogoGpuWork;

/// Постоянные клеточных формул: одни и те же для ядра на CPU и шейдеров, чтобы не дублировать их в шейдерах.
typedef struct FxLogoGpuConstants
{
    float c2Air;
    float c2Letter;
    float blastSigma;
    float envelopeHold;     // за шаг наблюдения
    float signMemory;       // за шаг наблюдения
    float signGain;         // за шаг наблюдения
    float waveExposure;     // экспозиция буквы за шаг наблюдения
    float letterMaxBrightness;
    float letterBloom;
    float sparkMaxBrightness;
    float gasThreshold;
    float gasRange;
    float gasMax;
    float gasGamma;
    float gasGammaSteps;
    float gasCloud;
    float valueScale;
} FxLogoGpuConstants;

/// Сторона квадрата клеток, который замер видеокарты сводит в одну сумму букв и газа.
#define FxLogoGpuPool 4

/// Замер кадра видеокарты, прочитанный обратно (с опозданием на кадр-два). energy — энергия волны каждой клетки
/// (energyCount = nx·ny, построчно сверху вниз) для опорной амплитуды; lettersLit и lettersLitX — число впервые
/// проявившихся пикселей букв и сумма их x/nx; displaySum — сумма отображения газа по клеткам вне букв.
typedef struct FxLogoGpuFeedback
{
    const float* energy;
    int32_t energyCount;
    float lettersLit;
    float lettersLitX;
    float displaySum;
} FxLogoGpuFeedback;

/// Состояние кадра для композита. Оба массива — RGBA8 по точкам сетки, построчно сверху вниз,
/// их можно сразу грузить в текстуры nx×ny.
typedef struct FxLogoSimFrame
{
    /// R — яркость газа, G — теплота его цвета (0 — холодный, 1 — тёплый), B — ореол, A — яркость искр.
    /// У пикселей букв все нули.
    const uint8_t* cellsA;
    /// R — яркость пикселя буквы до слияния в цельный логотип, G — источник свечения (bloom),
    /// B — источник мягкого облака вокруг газа. Композит размывает G и B мип-уровнями текстуры.
    /// При FxLogoSimDesc.gpuFields оба массива пустые: кадр собирает видеокарта по gpu.
    const uint8_t* cellsB;
    /// Работа видеокарты за кадр; при счёте на CPU — нет.
    const FxLogoGpuWork* gpu;
    /// 0..1: доля цельного логотипа поверх точек.
    float merge;
    /// Яркость вспышки главного подрыва и её клетка.
    float flash;
    float flashX;
    float flashY;
    /// Не 0, когда анимация пришла в конечный кадр и дальше не меняется.
    int32_t finished;
    /// События с прошлого кадра и средняя яркость газа 0..1 — для звука.
    const FxLogoSimEvent* events;
    int32_t eventCount;
    float gas;
} FxLogoSimFrame;

typedef struct FxLogoSim FxLogoSim;

/// Время (с от старта анимации), после которого кадр больше не меняется.
extern const double FxLogoSimDuration;

FxLogoSim* FxLogoSimCreate(const FxLogoSimDesc* desc);
void FxLogoSimDestroy(FxLogoSim* sim);

/// Доводит симуляцию до момента t (секунды от старта, не убывает) и возвращает кадр.
/// Указатели кадра живут до следующего вызова.
FxLogoSimFrame FxLogoSimAdvance(FxLogoSim* sim, double t);

/// Постоянные клеточных формул для шейдеров.
FxLogoGpuConstants FxLogoSimGpuConstants(void);

/// Неизменные поля клеток для видеокарты: 1 — пиксель буквы (nx*ny байт) и уровень ореола, который точка может
/// запомнить (nx*ny float), построчно сверху вниз. Живут, пока жива симуляция.
void FxLogoSimGpuStatic(const FxLogoSim* sim, const uint8_t** letter, const float** haloKeep);

/// Замер видеокарты: опорная амплитуда волны, проявившиеся буквы и яркость газа для звука.
void FxLogoSimGpuFeedback(FxLogoSim* sim, const FxLogoGpuFeedback* feedback);

#ifdef __cplusplus
}
#endif
