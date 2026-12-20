# Game Porting Toolkit in Proton

Select **Game Porting Toolkit (GPTK)** in the Windows game's Steam compatibility settings.
The DLL that the game loads selects the path. A game can use more than one API in the same process.

| Windows API | Inside the guest | On the Mac |
| --- | --- | --- |
| D3D11 or D3D12 | Neptune | D3DMetal → Metal |
| Vulkan | Dozen → D3D12 → Neptune | D3DMetal → Metal |
| D3D9 or supported D3D10 | DXVK → Vulkan → Dozen → D3D12 → Neptune | D3DMetal → Metal |

Each CPU architecture has one Neptune client, `steamac-gptk.dll`. The Windows loader resolves the
exports of `dxgi.dll`, `d3d11.dll` and `d3d12.dll` to that client. Direct D3D11/12 calls skip Vulkan.
DXVK's D3D10 frontend imports private copies of DXVK's DXGI and D3D11 so it can use
`D3D11CoreCreateDevice` without redirecting a game's own D3D11 calls.

Proton normally uses DXVK for D3D9. This tool supplies a patched DXVK 1.10.3 in the same
slot. It uses one viewport and 24-bit vertex indices so it can run on Dozen. There is only
one D3D9-to-Vulkan translation. Dozen then turns those Vulkan calls into D3D12 for Neptune.
Games that only load `d3d9.dll` pay no Vulkan initialization cost through that DLL.
DXVK loads Vulkan on its first Vulkan call. The Windows Vulkan loader creates a DXGI factory
for registry checks only when a driver needs adapter verification. This avoids starting a
Neptune worker just to discover Dozen.

Compatibility depends on the features Dozen exposes. The D3D10 path targets feature level 10.0
with a single viewport, 24-bit vertex indices and no stream output. Games requiring higher limits,
dual-source blending, unsupported Vulkan features or their own graphics DLLs may fail.
Use stock Proton for those games. SteamOS and native Linux applications keep their usual driver.

## Build on macOS

Start with [the build prerequisites](../../../manual/building.md), current guest artifacts under `work/out`, Rosetta, a local D3DMetal framework from Apple's Game Porting Toolkit and a SteamOS disk with Proton 11.0 (ARM64) installed.

- The build prepares the pinned cross toolchains. To use your own, set `LLVM_MINGW` and `STEAMAC_AARCH64_SYSROOT`.
- Install CMake and glslangValidator. From Microsoft's DirectX Shader Compiler distribution,
  set `DXIL_DLL` to `bin/x64/dxil.dll` and `DXIL_X86` to `bin/x86/dxil.dll`. Use absolute paths.

```sh
./build.sh host
./build.sh d3dmetal
```

With both DXIL paths set, the second command builds both Windows architectures and the ARM64 helper into `work/out/gptk`.
Without them, it builds the standard D3D11/12 payload. The packaged guest always uses the standard payload.
To rebuild only the extended guest tool, run `guest/neptune/build.sh --gptk`.
Keep this payload local. The build applies the Neptune and Dozen patches to the same
[Mesa revision](../source.env) and builds the D3D9 and D3D10 frontends from DXVK 1.10.3.

## Test and launch

Shut down any VM using the disk first. Substitute your own paths.

```sh
export D3DMETAL_FRAMEWORK_PATH="/path/to/D3DMetal.framework"
DISK="/path/to/steamos.img"
python3 scripts/test/neptune-proton.py
GPTK_TEST=1 sh scripts/test/run-d3dmetal-vm.sh "$DISK" work/out
sh scripts/test/run-d3dmetal-vm.sh "$DISK" work/out
```

The first boot runs headless without the Steam client, uses a temporary prefix and shuts down.
The runner returns a nonzero status on failure. A successful run logs `GPTK probe status 0`
in `share/guest.log`.
Both 32-bit and 64-bit probes check Vulkan readback, D3D9 rendering (120 presents)
and direct D3D11 without Vulkan. The Vulkan test verifies a fill across two 4 MiB upload chunks and
a partial tail. D3D11 copies between two staging buffers that each exceed the 16 MiB map pool.
The 64-bit probes also check D3D10 readback, the D3D10.1 entry point at feature level 10.0
and direct D3D12 without Vulkan.
The D3D12 probe serializes root signatures concurrently and checks that each of four workers
gets the right reply for its texture width. The [graphics regressions](../../../tests/README.md)
cover scaled vertex fetches and Neptune display buffer exports. Check the runner’s exit status
because the host checks the kernel log after the guest exits.

The second boot registers the tool in Steam. To also run the direct D3D12 probe at boot,
compile `scripts/test/neptune-d3d12.c` as described in its header and pass the executable
as the third argument. The runner passes `--unified` when using the extended payload to
check the shared client and D3D9 loading. With the standard payload it runs the probe
without arguments; the direct D3D12 checks still run.

## Existing games

The previous direct D3DMetal selection keeps its Steam ID. If you selected the former Dozen tool,
choose **Game Porting Toolkit (GPTK)** once. Both the packaged D3D11/12 tool and the extended
local tool look for `-steamac-d3dmetal` first, then `-steamac-dozen`, then `-steamac-dozen32`.
They create `-steamac-d3dmetal` only if none exist. They never merge saves.
Back up local saves before switching. Stock Proton and the installed game files stay untouched.
If GPTK is disabled or staging fails, a saved GPTK selection starts stock Proton with the
original prefix.

For a visual regression check, watch the other runner turn her head on the Mirror's Edge training rooftop. Her eyes, teeth and hair should move with her head. Buffer readback and successful presents alone cannot check the pose.

In DOOM Eternal, check the logo, text and character in the 3D menu for repeating 8×4 pixel blocks.
The intro can look normal even when compute writes to the swapchain are broken.
