<p align="center"><img src="docs/media/icon.png" width="96" height="96" alt=""></p>

<h1 align="center">FX Steam Launcher</h1>

<p align="center">
Valve 官方 ARM64 SteamOS（Steam Frame 构建）在 Apple Silicon 轻量虚拟机中运行。<br>
Windows 游戏 GPU 加速、任意手柄、原生声音。
</p>

<p align="center">
<a href="https://github.com/fxgl/steamac/releases/latest"><b>下载</b></a> ·
<a href="https://fxgl.github.io/steamac/">网站</a> ·
<a href="https://fxgl.github.io/steamac/games.html">游戏统计</a> ·
<a href="manual/zh/README.md">手册</a>
</p>

<p align="center"><a href="README.md">English</a> · <a href="README.ru.md">Русский</a> · <b>简体中文</b> · <a href="README.ja.md">日本語</a></p>

![在 FX Steam Launcher 中运行的 Steam 大屏幕界面](docs/media/shot-library.jpg)

FX Steam Launcher 是一款 macOS 应用：它下载 Valve 签名的 SteamOS 映像，在 Hypervisor.framework 上的
虚拟机中原样运行。Mac 的 GPU 通过基于 Metal 的 Vulkan 提供给 SteamOS。Steam、Proton 与 FEX 在 SteamOS
内的运行方式与在 Valve 硬件上相同；启动器负责虚拟机、窗口、控制器、声音以及自身的更新。

## 系统要求

- 搭载 Apple 芯片、macOS 15 或更高版本的 Mac。KosmicKrisp Vulkan 驱动需要 macOS 26。
- 创建磁盘期间约需 27 GB 空闲空间；启动器会事先检查。磁盘为稀疏文件，随安装游戏增长。
- 一个 Steam 账户。

## 安装

1. 从 [Releases](https://github.com/fxgl/steamac/releases/latest) 下载 DMG，打开后把 FX Steam Launcher
   拖到“应用程序”。应用经 Apple 签名与公证。
2. 启动并选择 **安装 SteamOS**：设置助理会询问磁盘存放位置和使用哪个 Steam 客户端（SteamOS 分支与游戏分区
   大小在“高级”中），然后接受 Valve 的 SteamOS 许可和 Steam 订户协议。启动器下载 Valve 签名映像（约 4.5 GB），
   校验后写入磁盘。
3. 登录 Steam 并安装游戏——Proton 11（ARM64）与 FEX 由 Steam 自行带来。

更新可在应用内直接安装（应用菜单中的 **检查更新…**）。

## 支持的功能

- **DirectX 9/10/11** 通过 DXVK，**DirectX 12** 通过 vkd3d-proton，OpenGL 通过 zink。
- **x86-64 Windows 与 Linux 游戏**通过 ARM64 版 Proton 11 和 FEX 运行，使用 Apple 硬件 TSO。
- **控制器**：Xbox、DualSense（也可直通，支持触摸板、陀螺仪和自适应扳机）、DualShock 4、MFi 与
  Steam Controller，均支持震动。游戏中可捕获鼠标用于视角控制。
- **声音**通过 CoreAudio，最多 12 声道（5.1、7.1、7.1.4），并支持麦克风。
- 挂起到内存、**桌面模式**、共享**剪贴板**与**文件夹**、**Moonlight** 串流以及局域网内的
  **Steam 远程畅玩**。
- 两个 Vulkan 驱动：**KosmicKrisp**（Metal 4，macOS 26+ 上的默认驱动）和 **MoltenVK**（Metal 3）。
  使用 KosmicKrisp 时，可通过[游戏启动选项](manual/zh/settings.md)将 GPU 类型设为独立显卡。
- **DXMT**（Direct3D 11 直接到 Metal，实验性）：默认关闭；在 **设置 → 3D → DXMT → 允许 DXMT** 之后，
  可在按游戏配置中选择。
- 在运行 macOS 26 或更高版本的兼容 Mac 上，四种引擎均支持 [MetalFX 帧生成](manual/zh/settings.md#metalfx)，可全局设置或为每个游戏单独设置。
- [GPTK (D3D11/12)](manual/zh/settings.md#gptk) 默认关闭。在**设置 → 3D → GPTK → 允许 GPTK** 中选择自己从 Apple 获取的
  `D3DMetal.framework`，再在**设置 → 游戏**中为指定游戏选择 **GPTK**。

哪些游戏能运行、表现如何，见玩家汇报的[游戏统计](https://fxgl.github.io/steamac/games.html)。

## 局限

- 需要 DirectX 12 功能级别 12_1 或高于 6.0 的 shader model 的游戏（例如 Unreal Engine 5 游戏）无法启动。
- 屏蔽虚拟机的反作弊不会放行。
- 新特效在 Metal 编译时会卡顿一次（约 50–100 毫秒），之后走缓存。
  如果**设置 → 着色器**提示清除失败，游戏可能仍在使用缓存的着色器。

详见[状态与限制](manual/zh/status.md)。

## 问题与疑问

- **在启动器中**：**帮助 → 报告问题…** 会把启动器与 SteamOS 日志（已去除个人数据）直接发送给开发者，
  并显示报告 ID。报告内容见[报告问题](manual/zh/report-a-problem.md)。
- **在 GitHub 上**：[提交 issue](https://github.com/fxgl/steamac/issues/new/choose)（错误、游戏兼容性或
  功能建议），如已发送报告，请附上报告 ID。
- **游戏在你的 Mac 上表现如何**：在 **设置 → 游戏** 中开启游戏统计并为游戏评分。
  若服务拒绝撤回评价，原评价可能仍然公开。请在此处点击**重试更改评价**。

## 工作原理

```
game (DX9/10/11) ─ DXVK (Proton 11, x86 via FEX) ─ Vulkan
   └─ guest Mesa Venus ─ virtio-gpu (blob, 16K alignment)
        └─ libkrun ─ virglrenderer (Venus) ─ MoltenVK | KosmicKrisp ─ Metal
```

libkrun 在 Hypervisor.framework 上启动 Valve 签名的 SteamOS 映像，不使用 QEMU。SteamOS 根文件系统从不修改，
因此官方 A/B 更新与 Steam Deck 上一样可用。所有组件与补丁集见[工作原理](manual/zh/architecture.md)。

## 从源码构建

```sh
git clone https://github.com/fxgl/steamac
cd steamac
./build.sh    # MoltenVK、KosmicKrisp、virglrenderer、libkrun、启动器、客户机内核、Mesa、磁盘
./run.sh      # 在窗口中运行 SteamOS
```

需要 Xcode 26+、Homebrew、rustup 与 OrbStack（或支持 arm64 与特权容器的 Docker）。
完整指南见[从源码构建](manual/zh/building.md)。单独重建各部分与运行测试见
[CONTRIBUTING.md](CONTRIBUTING.md#build-and-run)（英文）。

## 手册

| 主题 | 内容 |
|---|---|
| [使用启动器](manual/zh/using.md) | 应用本身、卸载、语言、Steam 客户端、登录 |
| [设置](manual/zh/settings.md) | 设置窗口的每个标签页与按游戏配置 |
| [控制器](manual/zh/controllers.md) | 手柄、DualSense 直通、Steam Controller、鼠标与键盘 |
| [Vulkan 驱动](manual/zh/vulkan-drivers.md) | MoltenVK 与 KosmicKrisp 的功能、切换方法和 DOOM Eternal 启动选项 |
| [串流与远程畅玩](manual/zh/streaming.md) | 局域网、Steam 远程畅玩与 Moonlight |
| [挂起与睡眠](manual/zh/suspend-and-sleep.md) | 把 SteamOS 挂起在内存中，以及 SteamOS 自身的睡眠 |
| [桌面模式](manual/zh/desktop-mode.md) | 虚拟机中的 Plasma 桌面 |
| [剪贴板与共享文件夹](manual/zh/clipboard-and-shared-folder.md) | 与 SteamOS 共享文本、图片和 Mac 文件夹 |
| [崩溃报告、更新与游戏统计](manual/zh/privacy-and-updates.md) | 发送什么、何时发送、如何关闭 |
| [报告问题](manual/zh/report-a-problem.md) | 问题报告包含什么、如何发送 |

## 参与贡献

欢迎提交错误报告、游戏报告、翻译与补丁。[CONTRIBUTING.md](CONTRIBUTING.md)（英文）说明了所有人参与项目的
方式：报告、翻译、构建、测试、pull request 与提交信息。

## 许可证

项目代码采用 Apache License 2.0（`LICENSE`），© 2026 FX GAMES FZ LLC。例外见
`NOTICE`：Linux 内核补丁与配置——仅 GPL-2.0；virglrenderer 与 Mesa
补丁——MIT（如这些项目）；五个源自 Valve
`deckard-steamvr-session` 包的 gamescope 会话文件——MIT © Valve Corporation；DXMT 补丁——
LGPL-2.1-or-later；DXMT 远程调用层 `wmtr/`——BSD-3-Clause；网站的字体与内置脚本沿用各自的许可。
Valve CA 证书与 `docs/media` 截图不在项目许可范围内。许可文本在 `LICENSES/`。

SteamOS 非项目组成部分，也不随项目分发：应用在用户接受 Valve 许可后从 Valve 服务器下载签名映像
（见[无需 Docker 创建 SteamOS 磁盘](manual/zh/building.md#无需-docker-创建-steamos-磁盘)）。

Steam、Steam 标志、SteamOS、Steam Deck 与 Steam Frame 是 Valve Corporation 在美国和/或其他国家的商标和/或注册商标。本项目与 Valve Corporation 无关，也未经其背书。
