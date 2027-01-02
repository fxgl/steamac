<p align="center"><img src="docs/media/icon.png" width="96" height="96" alt=""></p>

<h1 align="center">FX Steam Launcher</h1>

<p align="center">
Официальный ARM64 SteamOS от Valve — сборка для Steam Frame — в лёгкой ВМ на Apple Silicon.<br>
Windows-игры с ускорением графики, любой геймпад, родной звук.
</p>

<p align="center">
<a href="https://github.com/fxgl/steamac/releases/latest"><b>Скачать</b></a> ·
<a href="https://fxgl.github.io/steamac/">Сайт</a> ·
<a href="https://fxgl.github.io/steamac/games.html">Статистика игр</a> ·
<a href="manual/ru/README.md">Руководство</a>
</p>

<p align="center"><a href="README.md">English</a> · <b>Русский</b> · <a href="README.zh.md">简体中文</a> · <a href="README.ja.md">日本語</a></p>

![Игровой интерфейс Steam в FX Steam Launcher](docs/media/shot-library.jpg)

FX Steam Launcher — приложение для macOS: оно скачивает подписанный образ SteamOS от Valve и запускает его
без изменений в виртуальной машине на Hypervisor.framework. GPU Mac доходит до SteamOS через Vulkan
поверх Metal. Steam, Proton и FEX работают внутри SteamOS так же, как на железе Valve; лаунчер даёт ВМ,
окно, контроллеры, звук и собственные обновления.

## Требования

- Mac на Apple silicon с macOS 15 или новее. Драйверу Vulkan KosmicKrisp нужна macOS 26.
- Около 27 ГБ свободного места на время создания диска; лаунчер проверяет место заранее. Диск
  разреженный и растёт по мере установки игр.
- Аккаунт Steam.

## Установка

1. Скачайте DMG со страницы [Releases](https://github.com/fxgl/steamac/releases/latest), откройте и
   перетащите FX Steam Launcher в «Программы». Приложение подписано и нотаризовано Apple.
2. Запустите и выберите **Установить SteamOS**: помощник настройки спросит, где хранить диск и какой
   клиент Steam использовать (ветка SteamOS и размер раздела под игры — в разделе «Дополнительно»),
   затем примите лицензию SteamOS и Соглашение подписчика Steam от Valve. Лаунчер скачает подписанный
   образ Valve (~4,5 ГБ), проверит его и запишет диск.
3. Войдите в Steam и ставьте игры — Proton 11 (ARM64) и FEX Steam поставит сам.

Обновления ставятся прямо из приложения (**Проверить обновления…** в меню приложения).

## Что работает

- **DirectX 9/10/11** через DXVK, **DirectX 12** через vkd3d-proton, OpenGL через zink.
- **x86-64 игры для Windows и Linux** через Proton 11 для ARM64 и FEX, с аппаратным TSO Apple.
- **Контроллеры**: Xbox, DualSense (в том числе проброс с тачпадом, гироскопом и адаптивными курками),
  DualShock 4, MFi и Steam Controller, с вибрацией. Захват мыши для обзора.
- **Звук** через CoreAudio, до 12 каналов (5.1, 7.1, 7.1.4), и микрофон.
- **Приостановка** в памяти, **режим рабочего стола**, общие **буфер обмена** и **папка**, стриминг в
  **Moonlight** и **Steam Remote Play** в локальной сети.
- Два драйвера Vulkan: **KosmicKrisp** (Metal 4, macOS 26+, там по умолчанию) и **MoltenVK** (Metal 3).
- **DXMT** (Direct3D 11 напрямую в Metal, экспериментально): по умолчанию выключен; после
  **Настройки → 3D → DXMT → Разрешить DXMT** его можно выбрать в профиле игры.
- [Генерация кадров MetalFX](manual/ru/settings.md#metalfx) работает со всеми четырьмя движками на совместимых Mac с macOS 26 и новее. Её можно включить для всех игр или отдельно для каждой.
- [GPTK (D3D11/12)](manual/ru/settings.md#gptk) по умолчанию выключен. В **Настройки → 3D → GPTK → Разрешить GPTK**
  укажите свою копию `D3DMetal.framework` от Apple. Для нужной игры выберите **GPTK** в **Настройки → Игры**.

Какие игры идут и как, по данным игроков: [статистика игр](https://fxgl.github.io/steamac/games.html).

## Ограничения

- Игры на DirectX 12, которым нужна shader model выше 6.0 (например, игры на Unreal Engine 5), не запускаются на M1
  и с MoltenVK. На M2 и новее некоторые могут запуститься ([Совместимость](manual/ru/settings.md#совместимость)).
- Античиты, блокирующие виртуальные машины, не пропустят.
- Новый эффект один раз подтормаживает, пока Metal его компилирует (~50–100 мс); дальше он в кеше.
  Если в разделе **Настройки → Шейдеры** появилась ошибка очистки, шейдеры из кеша могут по-прежнему использоваться.

Подробнее — в разделе [Статус и ограничения](manual/ru/status.md).

## Проблемы и вопросы

- **В лаунчере**: **Справка → Сообщить о проблеме…** отправляет логи лаунчера и SteamOS (личные данные
  вычищены) прямо разработчикам и показывает ID отчёта. Что входит в отчёт —
  [Сообщить о проблеме](manual/ru/report-a-problem.md).
- **На GitHub**: [создайте issue](https://github.com/fxgl/steamac/issues/new/choose) (ошибка,
  совместимость игры или предложение) и укажите ID отчёта, если отправляли его.
- **Как игра идёт на вашем Mac**: включите статистику игр в **Настройки → Игры** и оцените игру.
  Если сервис отклонил отзыв оценки, нажмите там же **Повторить изменение оценки**. Прежняя оценка может остаться опубликованной.

## Как это устроено

```
game (DX9/10/11) ─ DXVK (Proton 11, x86 via FEX) ─ Vulkan
   └─ guest Mesa Venus ─ virtio-gpu (blob, 16K alignment)
        └─ libkrun ─ virglrenderer (Venus) ─ MoltenVK | KosmicKrisp ─ Metal
```

libkrun загружает подписанный образ SteamOS от Valve на Hypervisor.framework, без QEMU. Корневая файловая
система SteamOS не изменяется, поэтому официальные A/B-обновления работают как на Steam Deck. Все
компоненты и наборы патчей — в разделе [Как это устроено](manual/ru/architecture.md).

## Сборка из исходников

```sh
git clone https://github.com/fxgl/steamac
cd steamac
./build.sh    # MoltenVK, KosmicKrisp, virglrenderer, libkrun, лаунчер, ядро гостя, Mesa, диск
./run.sh      # SteamOS в окне
```

Нужны Xcode 26+, Homebrew, rustup и OrbStack (или Docker с arm64 и привилегированными контейнерами).
Полное руководство — [Сборка из исходников](manual/ru/building.md). Как пересобрать отдельные части и
запустить тесты — в [CONTRIBUTING.md](CONTRIBUTING.md#build-and-run) (на английском).

## Руководство

| Раздел | Что внутри |
|---|---|
| [Работа с лаунчером](manual/ru/using.md) | Приложение, удаление, языки, клиент Steam, вход |
| [Настройки](manual/ru/settings.md) | Все вкладки окна настроек и профили для игр |
| [Контроллеры](manual/ru/controllers.md) | Геймпады, проброс DualSense, Steam Controller, мышь и клавиатура |
| [Драйверы Vulkan](manual/ru/vulkan-drivers.md) | Возможности MoltenVK и KosmicKrisp, переключение драйверов и параметры запуска DOOM Eternal |
| [Стриминг и Remote Play](manual/ru/streaming.md) | Локальная сеть, Steam Remote Play и Moonlight |
| [Приостановка и сон](manual/ru/suspend-and-sleep.md) | Приостановка SteamOS в памяти и собственный сон SteamOS |
| [Режим рабочего стола](manual/ru/desktop-mode.md) | Рабочий стол Plasma внутри ВМ |
| [Буфер обмена и общая папка](manual/ru/clipboard-and-shared-folder.md) | Общие текст, картинки и папка Mac с SteamOS |
| [Отчёты о сбоях, обновления и статистика игр](manual/ru/privacy-and-updates.md) | Что отправляется, когда и как это выключить |
| [Сообщить о проблеме](manual/ru/report-a-problem.md) | Что входит в отчёт о проблеме и как его отправить |

## Участие

Отчёты об ошибках и играх, переводы и патчи приветствуются. [CONTRIBUTING.md](CONTRIBUTING.md)
(на английском) описывает, как все работают над проектом: отчёты, переводы, сборка, тесты, pull
request'ы и сообщения коммитов.

## Лицензия (License)

Код проекта — Apache License 2.0 (`LICENSE`), © 2026 FX GAMES FZ LLC. Исключения перечислены в
`NOTICE`: патчи и конфигурация ядра Linux — GPL-2.0-only; патчи для virglrenderer и Mesa — MIT
(как у этих проектов); пять файлов сессии gamescope, производные от пакета Valve
`deckard-steamvr-session`, — MIT © Valve Corporation; патчи DXMT — LGPL-2.1-or-later; слой удалённого
вызова DXMT `wmtr/` — BSD-3-Clause; шрифты и встроенный скрипт сайта — под своими лицензиями.
Сертификат CA Valve и скриншоты в `docs/media` лицензией проекта не покрываются. Тексты лицензий — в
`LICENSES/`.

SteamOS в проект не входит и с ним не распространяется: приложение скачивает подписанный образ
с серверов Valve после того, как пользователь принял лицензию Valve (см.
[Создание диска SteamOS без Docker](manual/ru/building.md#создание-диска-steamos-без-docker-creating-the-steamos-disk-without-docker)).

Steam, логотип Steam, SteamOS, Steam Deck и Steam Frame — товарные знаки и/или зарегистрированные
товарные знаки Valve Corporation в США и/или других странах. Проект не связан с Valve Corporation и
не одобрен ею.
