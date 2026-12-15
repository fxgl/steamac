# Cross-component regression tests

Use these tests when changing a dependency pin or reworking a patch. A clean build
and 120 successful presents can still hide a kernel error. These checks reproduce
specific game failures with small, original inputs that contributors can run without
installing the games.

## Where a test belongs

| What the check needs | Where it goes |
| --- | --- |
| One component or patch series | Beside that component, e.g. `host/kosmickrisp/test/` |
| One guest script and local fixtures | [scripts/test/](../scripts/test/) |
| A Windows Vulkan draw through Dozen, Neptune and D3DMetal | [graphics/dozen/](graphics/dozen/) |
| Neptune behaviour visible in both the guest and VM console | [graphics/neptune/](graphics/neptune/) |

Group cases by the component they exercise. Keep the build and VM commands in
[scripts/test/](../scripts/test/). A new game can often share an existing test.

## Run the Dozen and Neptune checks

Start with the [Dozen prerequisites](../guest/neptune/dozen/README.md#build-on-macos),
a built host, current guest artifacts and a SteamOS disk with Proton 11.0 (ARM64).
Shut down any VM using that disk. The runner boots it **writable**, uses a temporary
Proton prefix, keeps Steam stopped and powers off after the checks.

From the repository root on an Apple silicon Mac, substitute your local paths.

```sh
eval "$(guest/neptune/build.sh --print-toolchains)"
export DXIL_DLL="/path/to/x64/dxil.dll"
export DXIL_X86="/path/to/x86/dxil.dll"
export D3DMETAL_FRAMEWORK_PATH="/path/to/D3DMetal.framework"
./build.sh d3dmetal
bash scripts/test/build-neptune-dozen.sh

export DOZEN_DIR="/path/printed/on/the/last/line"
DOZEN_TEST=1 sh scripts/test/run-d3dmetal-vm.sh "/path/to/steamos.img" work/out
```

The optional build fetches Catch2 and compiles GLSL into SPIR-V headers under
`work/`. The VM runs the Dozen cases as both 32-bit and 64-bit Windows programs.
Check the runner's **exit status**. The host checks the console after the guest
exits. In the printed run directory, read `share/guest.log` for the failing
architecture, test and assertion, `console.log` for kernel errors and `launcher.log`
for host failures.

## Contribute a regression

1. **Trace the symptom.** Record the API, driver, architecture, fix or issue and
   the game if applicable. Identify the operation that failed. If it only fails
   during play, document the manual check until you can isolate it.
2. **Reduce the input.** Keep the smallest draw, command sequence or buffer layout
   that still fails. Write synthetic data and shaders from scratch. Keep game assets,
   captures, caches and generated binaries out of Git.
3. **Name the behaviour.** Group related cases in a file such as `scaled_vertex_fetch.cpp`.
   Start another file when the operation or setup changes. Give each case a unique name
   that says what the driver must do and which input distinguishes it. For example,
   `Dozen preserves R8G8B8A8_USCALED bone indices in a vertex shader lookup`
   identifies a single operation even in a long test report.
4. **Register it.** The build picks up `graphics/dozen/*.cpp` automatically. Add a
   Catch2 `TEST_CASE` with `[graphics][dozen]` and a feature tag such as `[vertex-fetch]`.
   For a failure traced to a game, add `[games]` and its slug, e.g. `[mirrors-edge]`.
   Omit both tags for generic checks. Add a second game tag if it hits the same bug.
   Keep GLSL beside the test and add new shader variants to [the build](../scripts/test/build-neptune-dozen.sh).
   For a check that needs VM logs, call it from [the runner](../scripts/test/run-d3dmetal-vm.sh)
   and print its name and tags. Find examples with `git grep -F '[games]' -- tests/graphics`.
5. **Explain the result.** Derive the expected value from the inputs, justify any
   tolerance and verify the intended driver or operation actually ran. Report the
   observed value on failure.
6. **Show it fails and passes.** Use a separate build of the broken revision or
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

### [Display buffer export](graphics/neptune/display_buffer_export.sh) · Tekken 8 · [#167](https://github.com/fxgl/steamac/pull/167)

Tekken's 64-bit D3D12 path exposed a CPU mapping request for display images that
only needed to be shared. The existing [D3D9 probe](../scripts/test/neptune-d3d9.c)
reaches the same Neptune swapchain through DXVK and Dozen. Without
[Neptune patch 0006](https://github.com/fxgl/steamac/commit/cd2e26a37d454c51835598dc8c5b6a852b033bfa)
it still presented 120 frames, but the guest kernel reported three failed
`RESOURCE_MAP_BLOB` commands. The check requires an initialized Neptune window
and zero such errors during the probes. It does not cover Tekken's other crashes.
