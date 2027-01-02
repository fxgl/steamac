# Cross-component regression tests

When a change brings back a bug we've fixed, a regression test should catch it
before players do. Reduce the failure to a small check that exercises the same
parts of SteamAC without requiring anyone to install the game or replay the scene.
Run the same check after a refactor, a bug fix or a dependency update such as a
new Mesa version.

## Proposed test layout

Only `graphics/dozen/` and `graphics/neptune/` have cases so far. An asterisk
marks a proposed area. Create a directory when you have its first test.

```text
tests/
├── README.md                         How to run and contribute tests
├── graphics/                         Rendering across the guest and host
│   ├── dozen/                        Vulkan inputs translated to D3D12
│   │   ├── scaled_vertex_fetch.cpp   Vertex formats, index bindings and pixel checks
│   │   ├── scaled_vertex_fetch.vert  Index lookup and signed or unsigned conversion
│   │   └── scaled_vertex_fetch.frag  Write the interpolated colour to the target
│   ├── neptune/                      Direct3D requests and resources crossing the VM
│   │   ├── bgra_present.cpp          D3D12 back buffers, presentation and resize
│   │   ├── shared_bgra.cpp           Native D3D11/12 texture and fence exchange
│   │   └── display_buffer_export.sh  Window creation and failed CPU mappings
│   ├── dxvk/                       * Direct3D 9–11 calls translated to Vulkan
│   ├── vkd3d-proton/               * Direct3D 12 calls translated to Vulkan
│   ├── venus/                      * Vulkan commands, shared memory and fences
│   ├── kosmickrisp/                * Guest Vulkan draws through KosmicKrisp
│   ├── moltenvk/                   * Guest Vulkan draws through MoltenVK
│   ├── d3dmetal/                   * Direct3D rendering through Apple's toolkit
│   ├── dxmt/                       * DXMT rendering through the WMTR transport
│   ├── shader-cache/               * Cache reuse and invalidation across launches
│   └── presentation/               * Guest frames, resizing and host display
├── proton/                         * Tool selection, DLL loading and prefix isolation
├── steam/                          * Library discovery and game launch across sessions
├── vm/                             * Launcher and SteamOS interaction
│   ├── boot/                       * Provisioning, boot progress and guest readiness
│   ├── lifecycle/                  * Suspend, resume, shutdown and restart
│   └── storage/                    * Disk resizing and persistence across boots
├── input/                          * Keyboard, pointer and controller events in the guest
├── audio/                          * Guest playback and host audio output
└── streaming/                      * Remote sessions, frame delivery and remote input
```

Choose the directory by what the assertion checks. A draw can pass through Dozen,
Neptune and D3DMetal. If the test checks how a vertex format is converted, it goes
in `dozen/`. If it checks how a display buffer crosses the VM, it goes in
`neptune/`. Tag the game that exposed the problem so the same case can cover
other games.

## When to use an existing suite

| What the check needs | Where it goes |
| --- | --- |
| The Mac app without a VM | [Launcher self-tests](../CONTRIBUTING.md#test) |
| One patch series | Beside it, e.g. [libkrun](../host/libkrun/test/), [KosmicKrisp](../host/kosmickrisp/test/), [MoltenVK](../host/moltenvk/repro/) or [virglrenderer](../host/virglrenderer/test/) |
| One library or service | Its own suite, e.g. [shader store](../host/shader-store/tests/) or [game statistics API](../services/game-stats/test/) |
| One guest script and local fixtures | [scripts/test/](../scripts/test/) |
| Several components working together | The tree above. Keep build and VM commands in [scripts/test/](../scripts/test/). |

## Run the Dozen and Neptune checks

Start with the [Dozen prerequisites](../guest/neptune/dozen/README.md#build-on-macos),
a built host, current guest artifacts and a SteamOS disk with Proton 11.0 (ARM64).
Shut down any VM using that disk. The runner boots it **writable**, uses a temporary
Proton prefix, keeps Steam stopped and powers off after the checks.

From the repository root on an Apple silicon Mac, substitute your local paths.

```sh
export DXIL_DLL="/path/to/x64/dxil.dll"
export DXIL_X86="/path/to/x86/dxil.dll"
export D3DMETAL_FRAMEWORK_PATH="/path/to/D3DMetal.framework"
./build.sh d3dmetal
GPTK_TEST=1 sh scripts/test/run-d3dmetal-vm.sh "/path/to/steamos.img" work/out
```

The optional build fetches Catch2 and compiles GLSL into SPIR-V headers under
`work/`. The VM runs the Dozen cases as both 32-bit and 64-bit Windows programs.
Check the runner's **exit status**. The host checks the console after the guest
exits. In the printed run directory, read `share/guest.log` for the failing
architecture, test and assertion, `console.log` for kernel errors and `launcher.log`
for host failures.

### Experimental BGRA sharing (#199, #200)

With the local framework path set as above, run the two-process Mac checks
after `host/virglrenderer/build-neptune-d3dmetal.sh`. They use Rosetta, not a VM.
The producer reuses a fence for six alternating clears per surface. The peer
checks the exported bytes at each fence value and watches the imported texture
retire. D3D11 checks legacy and linear exports plus private controls; D3D12
checks BGRA8 and BGRA8 sRGB at two sizes.

```sh
DMN_TEST_NPT_POOL=1 scripts/test/shared-bgra.sh 12
DMN_TEST_B4_LEGACY_BGRA=1 scripts/test/shared-bgra.sh 11
GPTK_TEST=1 GPTK_BGRA=both DMN_TEST_NPT_POOL=1 DMN_TEST_B4_LEGACY_BGRA=1 \
    sh scripts/test/run-d3dmetal-vm.sh "/path/to/steamos.img" work/out
```

Both adapter changes are off by default. To compare with the original allocator,
repeat with the `DMN_TEST_*` variables unset. Use `GPTK_BGRA=11` or `12` to
isolate a guest check. The D3D11 guest checks producer descriptors and pixels,
verifies that Neptune refuses to export native handles to Windows, then presents
six frames through the virtio display pool. Its local descriptor cache can retain
the linear marker; the Mac test checks that the adapter hides it from both peers.
The D3D12 guest reads a back-buffer pixel before each
Present and waits for the queue after it, including after ResizeBuffers.
This does not measure when a frame appeared on the Mac display. The runner
also fails on host fence timeouts or forced Neptune worker termination,
even when the guest reports success.

## Contribute a regression

1. **Trace the symptom.** Record the API, driver, architecture, fix or issue and
   the game if applicable. Identify the operation that failed. If it only fails
   during play, document the manual check until you can isolate it.
2. **Reduce the input.** Keep the smallest draw, command sequence or buffer layout
   that still fails. Write synthetic data and shaders from scratch. Keep game assets,
   captures, caches and generated binaries out of Git.
3. **Reuse the setup.** Both [vertex cases](graphics/dozen/scaled_vertex_fetch.cpp)
   call `checkFetch`. To check another format with the same expected colour, add a
   row with the format, shader and input bytes. The helper handles device setup,
   drawing and readback. If another file needs the same setup, move the shared
   part beside the tests and keep the expected result with each case.
4. **Name the behaviour.** Group related cases in a file such as `scaled_vertex_fetch.cpp`.
   Start another file when the operation or setup changes. Give each case a unique name
   that says what the driver must do and which input distinguishes it. For example,
   `Dozen preserves R8G8B8A8_USCALED bone indices in a vertex shader lookup`
   identifies a single operation even in a long test report.
5. **Register it.** The Dozen build picks up `tests/graphics/dozen/*.cpp` automatically. Add a
   Catch2 `TEST_CASE` with `[graphics][dozen]` and a feature tag such as `[vertex-fetch]`.
   For a failure traced to a game, add `[games]` and its slug, e.g. `[mirrors-edge]`.
   Omit both tags for generic checks. Add a second game tag if it hits the same bug.
   Keep GLSL beside the test and add new shader variants to [the build](../guest/neptune/dozen/build.sh).
   For a check that needs VM logs, call it from [the runner](../scripts/test/run-d3dmetal-vm.sh)
   and print its name and tags. Find examples with `git grep -F '[games]' -- tests/graphics`.
6. **Explain the result.** Derive the expected value from the inputs, justify any
   tolerance and verify the intended driver or operation actually ran. Report the
   observed value on failure.
7. **Show it fails and passes.** Use a separate build of the broken revision or
   reverse only the relevant patch in a scratch build. Run the same fixture on
   both builds. Include the failing assertion, passing result, pins, machine and
   driver in the PR. Report manual game checks separately.

## How the first fixtures were derived

### [Scaled vertex fetch](graphics/dozen/scaled_vertex_fetch.cpp) · Mirror's Edge · [#176](https://github.com/fxgl/steamac/pull/176)

On the training rooftop, parts of a face moved independently of the head. The 32-bit
D3D9 path used scaled bytes for bone indices. Dozen fetched integers but described
the DXIL inputs as floats. The [vertex shader](graphics/dozen/scaled_vertex_fetch.vert) uses indices
1 through 4 for four table lookups. A second case checks signed and unsigned 8-bit
and 16-bit conversions directly. Both produce `(1, 2, 3, 4) / 4` across a 64×64
target. RGBA8 therefore reads `(64, 128, 191, 255)`, allowing one step per channel
for rounding. Without [Dozen patch 0007](https://github.com/fxgl/steamac/commit/a47f0d3a75ef862827a6fc4245df78b498a496e7),
all five scaled draws returned zero for the first channel. The UINT and UNORM
controls passed. [Checking the pose](../guest/neptune/dozen/README.md#test-and-launch)
still requires the game.

### [Index buffer binding](graphics/dozen/scaled_vertex_fetch.cpp) · `[index-buffer]`

The UINT shader repeats the same full-screen triangle every four vertex IDs.
Index buffer A selects red vertices 0–2 and B selects green vertices 4–6.
The test draws A, binds B, draws blue vertices 8–10 without indices, then
draws indexed again. All 4,096 pixels must be opaque green. It tests direct
and indirect forms of both the blue and final draws. Controls stop at blue,
keep A bound for red, or draw B immediately for green.

Without [Dozen patch 0012](../guest/neptune/dozen/patches/0012-preserve-pending-index-buffer.patch),
the blue draw cleared the pending bind and all four sequences finished red
on both Windows architectures. To reproduce the failure, omit only 0012
in a scratch build and run the same graphics tests against both ICDs.

### [Display buffer export](graphics/neptune/display_buffer_export.sh) · Tekken 8 · [#167](https://github.com/fxgl/steamac/pull/167)

Tekken's 64-bit D3D12 path exposed a CPU mapping request for display images that
only needed to be shared. The existing [D3D9 probe](../scripts/test/neptune-d3d9.c)
reaches the same Neptune swapchain through DXVK and Dozen. Without
[Neptune patch 0006](https://github.com/fxgl/steamac/commit/cd2e26a37d454c51835598dc8c5b6a852b033bfa)
it still presented 120 frames, but the guest kernel reported three failed
`RESOURCE_MAP_BLOB` commands. The check requires an initialized Neptune window
and zero such errors during the probes. It does not cover Tekken's other crashes.
