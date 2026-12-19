# Windows Vulkan and D3D9 through Dozen

Select **SteamMac D3DMetal (Dozen)** in a Windows game's Steam compatibility settings. The game chooses the API by loading its usual DLLs. Both 32-bit and 64-bit processes use the same ARM64 Wine helper.

| Game API | Inside Proton | On the Mac |
| --- | --- | --- |
| D3D11 or D3D12 | Neptune forwards the Direct3D calls | D3DMetal → Metal |
| Vulkan | Dozen → D3D12 → Neptune | D3DMetal → Metal |
| D3D9 | DXVK → Vulkan → Dozen → D3D12 → Neptune | D3DMetal → Metal |

The original **SteamMac D3DMetal** tool remains available. It leaves Vulkan on Venus. The Dozen option applies to the selected game's Windows processes. Native Linux apps and SteamOS keep the usual Vulkan driver. A title that needs unsupported Vulkan features or supplies its own DLLs may behave differently.

## Build on macOS

Start with [the build prerequisites](../../../manual/building.md), current guest artifacts under `work/out`, Rosetta, a local D3DMetal framework from Apple's Game Porting Toolkit and a SteamOS disk with Proton 11.0 (ARM64) installed.

- Set `LLVM_MINGW` to the LLVM-MinGW directory with both i686 and x86_64 compilers.
- Set `STEAMAC_AARCH64_SYSROOT` to the ARM64 Linux sysroot with glibc, libdrm, XCB, DRI3 and Present headers and libraries.
- Install CMake and glslangValidator. Set `DXIL_DLL` and `DXIL_X86` to the x64 and x86 copies of `dxil.dll` from Microsoft's DirectX Shader Compiler distribution.

```sh
./build.sh host
./build.sh d3dmetal
bash scripts/test/build-neptune-dozen.sh
```

The last line gives the payload directory. Set `DOZEN_DIR` to that path. Each build has a separate `work/dozen.*` directory. Keep the payload local. The build uses the Mesa revision from [source.env](../source.env) with the normal Neptune patches first, then the Dozen patches. It builds only DXVK's D3D9 frontend.

## Test and launch

Shut down any VM using the disk first. Substitute your own paths.

```sh
export D3DMETAL_FRAMEWORK_PATH="/path/to/D3DMetal.framework"
export DOZEN_DIR="/path/printed/by/the/build"
DISK="/path/to/steamos.img"
python3 scripts/test/neptune-proton.py
DOZEN_TEST=1 sh scripts/test/run-d3dmetal-vm.sh "$DISK" work/out
sh scripts/test/run-d3dmetal-vm.sh "$DISK" work/out
```

The first boot runs headless with a disposable prefix and Steam stopped. It checks 32-bit and 64-bit Vulkan, D3D9 rendering and direct D3D11/12, then shuts down. The D3D9 probe switches from a triangle strip to a triangle list, changes the blend factor and checks both pixel colours before presenting 120 frames. The [graphics regressions](../../../tests/README.md) also check scaled vertex fetches and Neptune display buffer exports. Check the runner's exit status because the host checks the kernel log after the guest exits.

The second boot registers the compatibility tools for Steam. Omitting `DOZEN_DIR` on subsequent boots disables Dozen. A saved Dozen selection then falls back to stock Proton.

Dozen uses a separate prefix ending in `-steamac-dozen`. Switching tools may change which local saves and settings the game sees. The tool registers Dozen in both Windows registry views inside that prefix and leaves the installed game and stock Proton files alone.

Each tool is enabled only if it was staged successfully on the current boot. If the selected tool failed to stage, it runs stock Proton with the original prefix, even if the other tool is available. Use stock Proton for D3D10 games: the experimental tools disable DXVK's `d3d10core` because Neptune lacks its required D3D11 entry point.

For a visual regression check, watch the other runner turn her head on the Mirror's Edge training rooftop. Her eyes, teeth and hair should move with her head. Buffer readback and successful presents alone cannot check the pose.

In DOOM Eternal, check the logo, text and character in the 3D menu for repeating 8×4 pixel blocks.
The intro can look normal even when compute writes to the swapchain are broken.
