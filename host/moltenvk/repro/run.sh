#!/bin/sh
# Host reproductions of guest workloads on a built host Vulkan driver (no VM needed).
#
#   host/moltenvk/repro/run.sh [libdir]                   MoltenVK: libMoltenVK.dylib in [libdir]
#                                                         (default work/out/host/lib), linked directly
#   REPRO_DRIVER=kosmickrisp host/moltenvk/repro/run.sh <libvulkan_kosmickrisp.dylib>
#                                                         KosmicKrisp through the Khronos loader
#                                                         (Homebrew vulkan-loader, test only: steamac
#                                                         opens the driver without a loader)
#   REPRO_CASE=shared_image ...                         only the #58 sharing test (either driver)
#                                                       MoltenVK OPTIMAL imports skip automatically
#                                                       (known Metal row-pitch validation abort);
#                                                       LINEAR remains a sharing control.
#   REPRO_CASE=sentry-94-uploads ...                    compressed mip upload + sync stress only
#   REPRO_CASE=sentry-g-brackets ...                    deep KK control flow + ALU control only
#   REPRO_CASE=fp16-denorm ...                          KK FP16 denormal properties + arithmetic only
#   REPRO_CASE=nan-const ...                            KK float NaN constant bit patterns only
#   REPRO_CASE=tess-components ...                      direct + KK indirect tessellation invocation counts
#   REPRO_CASE=indirect-count ...                       GPU-culled indexed indirect count draws, CS2 frame shape
#   REPRO_CASE=generated-commands ...                   KK device-generated draws and dispatches only
#   REPRO_CASE=projected-samples ...                    KK texture reads at projected sample-rate inputs only
#   REPRO_CASE=shader-lanes ...                         KK loop registers + subgroup ballots with MSAA only
#   REPRO_CASE=undef-images ...                         KK shaders with undefined images only
#   REPRO_CASE=sparse-streaming ...                     KK sparse BC contents + mixed sparse bind order only
#   REPRO_CASE=pipeline-memory ...                      KK heap of 64 pipelines sharing a fragment shader only
#   REPRO_CASE=cmd-buffer-memory ...                    KK heap of 4096 command buffers + replay of a long one only
#   REPRO_CASE=pipeline-translate ...                   KK creation time of pipelines with large shaders only
#   REPRO_CASE=pipeline-async ...                       KK pipelines created in the background only
# 1. gamescope_cs.c: fetches gamescope 3.16.28 (pinned), compiles src/shaders/cs_*.comp with
#    glslang like gamescope's meson build (glslangValidator -V) and creates every pipeline
#    variant; cs_composite_blit must write the expected pixels from s_samplers[0] and from
#    the Y'CbCr (NV12) array s_ycbcr_samplers[0]. Metal argument buffers stay on (default). Run twice:
#    as gamescope creates its device, and with robustBufferAccess + robustBufferAccess2 (bounds-checked
#    MSL; the packed mat3x4 u_ctm[] select of the composite shaders failed to compile). KosmicKrisp:
#    with draws and dispatches left out while their program compiles (0106/0107, the default), as in
#    the guest: a compute-only one-time-submit command buffer must still wait (0107 left it black).
# 2. geometry.c: shaders/ (zink-style passthrough geometry shader with gl_PrimitiveIDIn,
#    list and strip draws, an array output varying: one mesh vertex member per element; DXVK-style
#    value-returning helpers, also nested helpers emitting vertices; vertex shaders with inactive or
#    duplicate builtin inputs: the object wrapper must match the wrapped vertex function's arguments) and
#    draws/dispatches with a VK_NULL_HANDLE pipeline bound (what Venus replays when host pipeline
#    creation failed).
# 3. depth_stencil.c: depth/stencil images with the usages zink gives GL renderbuffers (with
#    and without HOST_TRANSFER): every accepted usage must be allocatable and read back the
#    cleared depth/stencil values.
# 4. linear_pitch.c: LINEAR image with VkImageDrmFormatModifierExplicitCreateInfoEXT rowPitch
#    (virglrenderer dma-buf imports): layouts, memory size and pixel data use that pitch.
#    sentry_ag.c (STEAMAC-AG/G, MoltenVK): RDR2's invalid statistics pools keep
#    the feature disabled but return deterministic zero counters with availability;
#    8192 timestamps sample and resolve across Metal's 4096-entry buffer limit.
#    Mapped/imported and host-copy 1D/2D images check CPU pitches and every byte.
# 5. xfb.c: transform feedback captured by geometry shaders (DXVK stream-output style without
#    position and with rasterizer discard, strips with varying vertex counts, lines, 2 buffers,
#    buffer offsets/sizes, counter buffers), buffer contents checked; transform feedback queries
#    (primitives written/needed, overflow, other streams, vkd3d-proton and Venus result copies).
# 6. zero_init.c: compute shaders with zero-initialized workgroup memory (literal and
#    specialization-constant workgroup sizes), read back after a dispatch dirtied the memory.
# 7. free_after_signal.c: memory freed after a timeline semaphore signalled while the command buffer
#    that signalled it still runs (DXVK; Heroes Olden Era device loss).
#    dedicated_alias.c (MoltenVK only; STEAMAC-10Y/AZ): images and buffers destroyed after the dedicated
#    memory they shared with another image, or that refused them.
# 8. robust_access.c: robustBufferAccess2 MSL (texel buffer atomic store, struct/packed matrix/array
#    loads, read-modify-write, runtime array after a header) with limited buffer ranges: in-bounds data,
#    out-of-bounds zeros, out-of-bounds stores discarded; a store through an OpCopyObject of an access chain
#    into a function-local array (dxil-spirv), values read back.
# 9. invalid_usage.c: VK_NULL_HANDLE set layouts in a pipeline layout (independent sets, from Venus),
#    rasterizationSamples 8 (not supported by Apple GPUs) and VK_NULL_HANDLE descriptor sets bound among others
#    (Counter-Strike 2, STEAMAC-25: buffers of the sets around the null one written by a dispatch and a draw); then
#    a pipeline whose MSL does not compile, whose MSL must be logged as "[mvk-msl] " lines on stderr.
# 10. vertex_input.c: vertex input layouts Metal's always-on vertex descriptor validation aborts on (zero
#    strides, static/dynamic/per instance/zero divisor, attributes past the stride, attributes of undescribed
#    bindings, with and without geometry shader emulation), one process per case; points check the
#    elements read; a shader input without a vertex attribute (STEAMAC-2Y: Metal failed the pipeline) reads zeros;
#    packed vertex formats (10-10-10-2, RG11B10F, RGB9E5, BGRA8) through geometry shader emulation read their values
#    (American Truck Simulator's 2_10_10_10 normals failed pipeline creation under zink's provoking-vertex geometry shader);
#    a used binding at maxVertexInputBindings fails creation instead of aborting (STEAMAC-DY/DZ: buffer index 4294967295)
#    and a vertex buffer bind there no longer overwrites the index buffer binding.
# 11. device_address.c: atomics on vector components behind buffer device addresses (vkd3d-proton's
#    scalar-layout uvec3 counter, std430 uvec4 with a dynamic component, ivec2), values read back; an atomic
#    through an address held as a uvec2 and bitcast to a pointer in a helper (dxil-spirv's
#    RobustPhysicalAtomicCounter, Ratchet & Clank: Rift Apart, #49: the MSL took the address of the cast).
# 12. queries.c: occlusion query results copied from a later command buffer, one copy per query with
#    availability and wait (Venus' query feedback): availability of queries other than 0; a timestamp pool of 8192;
#    48 one-query timestamp pools on two devices (more than Metal's 32 counter heaps per process, which every guest
#    device shares under virglrenderer) and occlusion pools of 32760, 8 and 40000 queries (more than one 256 KB
#    visibility result buffer) with one render pass counting samples in queries of all of them (STEAMAC-G: Dota 2 /
#    Counter-Strike 2 "vkCmdBeginQuery resulted in CS error" after a query pool failed to create on KosmicKrisp);
#    300 occlusion pools of 4096 (vkd3d-proton's size; 128 were KosmicKrisp's per-device limit) with 40 timestamp pools
#    of 8192 created between them (327680 queries, more than the 131072 counter heap entries Metal gives a process),
#    one render pass counting samples in queries of five occlusion pools with timestamps before, inside and after it,
#    and 3 rounds of 4096 command buffers writing one timestamp each (counter heap entries return at reset), 16 timestamps
#    written back to back (Metal's relaxed granularity sampled only 4 of a compute encoder)
#    (STEAMAC-2X: Path of Exile 2's GPU context died on "vkCmdResetQueryPool resulted in CS error").
#    1 and 3 timestamp pools of 65536 with every query reset and written in one one-time-submit command buffer
#    (#45: Ratchet & Clank: Rift Apart's ~790k; past Metal 4's per-command-buffer capacity 65536 read 0 with VkResult
#    0 and 786432 lost the device): completed, every query available, the first pool non-zero and not decreasing.
# 13. texel_buffer.c: texel buffer views at offsets that are not 16-byte aligned (single texel alignment, required by
#    vkd3d-proton): uniform/storage texel buffers, arrays, variable-count arrays, copies and push descriptors, values
#    read back; storage buffer array sizes written one element per update; R32G32B32 uniform texel buffers (vkd3d-proton's
#    views of 12-byte structured buffers; KosmicKrisp crashed in vkCreateBufferView, STEAMAC-2Z: skipped where the formats
#    have no uniform texel buffer feature, MoltenVK) and on KosmicKrisp a view of a format without texel buffer features
#    reading as a null descriptor.
#    texel_limits.c (MoltenVK, STEAMAC-9E/79): the captured 536346624-wide view and
#    explicit/WHOLE_SIZE views one texel past Metal's limit, also through an alignment
#    prefix, are narrowed before Metal (0072); advertised-maximum, partial-final-texel and (0070,
#    STEAMAC-G) 209715200-texel views, above the advertised limit, update descriptors as well.
#    sampler_limits.c (STEAMAC-G, BioShock Infinite): 3008 different samplers alive at once select
#    their own LOD, or nearly that where Metal has 1024 (KosmicKrisp 0159, M1 and M2).
# 14. multi_entry.c: modules with vertex, fragment and compute entry points (shaders/multi_entry/ linked with
#    spirv-link, SPIR-V 1.0 and 1.6) whose compute entry point has workgroup variables (one zero-initialized):
#    the vertex/fragment pipeline draws, the compute pipeline counts in workgroup memory.
# 15. wgsize.c: threadgroup size of compute shaders with LocalSize / LocalSizeId (constants, specialization
#    constant) and zero-initialized workgroup memory (DXVK's new compiler: LocalSizeId + OpConstantNull ran
#    1x1x1 threadgroups); every invocation and the shared counter of each workgroup checked.
# 16. descriptor_heap.c: vkd3d-proton's descriptor heaps without descriptor buffers / mutable descriptors (one
#    variable-count update-after-bind set per descriptor type, a pool per heap sized exactly for its sets), heaps
#    of 1 to 1000000 views and 1 to 2048 samplers, shader-visible and host, and pools of one such set: every set
#    allocates and is written null (variable sets with buffer sizes counted the size of each element twice, and
#    texel offsets made it worse: Stellar Blade's first heap failed with VK_ERROR_OUT_OF_POOL_MEMORY and Venus
#    stopped the game's command stream); descriptors at element 999997 read back (dh_read.comp), the raw SSBO
#    through two declarations of its binding, restrict and not (the alias's cast dropped __restrict); a graphics
#    pipeline whose fragment shader loads heap descriptors in a loop header block (shaders/heap/, Stellar Blade's
#    shape: SPIRV-Cross declared their access chains as temporaries that Metal rejects); memory per pipeline
#    over 16 specialized variants using the 1000000-descriptor heaps (< 4 MB: Metal kept a 32 MB table per
#    inline array<T, 1000000> and program, ~100 MB per pipeline).
# 17. msl_helpers.c: fragment helpers with an OpKill-only block, directly and through a nested caller
#    (STEAMAC-1Q): discard left-half pixels, render right-half colors, suppress writes after discard;
#    user helpers named log10(float) (STEAMAC-1R) and rgb9e5(uint) (STEAMAC-A9)
#    preserve their own implementations, checking all decoded RGB9E5 channels.
#    keyword_names.comp (STEAMAC-VB): instruction results named "half", "short" and "class".
#    array_from_struct.comp (STEAMAC-11M/11N): an array extracted from a loaded buffer struct.
#    a graphics link failure with a missing clip distance (STEAMAC-2M/41) must retain reflected stage diagnostics.
#    texture_helpers.c (STEAMAC-3W): robust sampling through a sampler2D helper with an immutable YCbCr
#    conversion must compile, and sampling a null descriptor must return four zeros.
# 18. frag_output.c: fragment outputs of another numeric type than their color attachment (STEAMAC-2C: an unsigned
#    output to R32_SINT failed in Metal): signedness changes, a padded scalar, location 1 next to a matching output,
#    an output array indexed dynamically, float to R32_UINT and ivec4 to RGBA8_UNORM (bits checked on MoltenVK only),
#    two outputs packed into one location's components; every pipeline must be created and write the output's bits.
#    MoltenVK also checks absent/real dual-source blend outputs, pixels and pipeline-cache roundtrips (STEAMAC-75).
# 19. device_lost.c (KosmicKrisp only): a device loss must be printed on stderr (STEAMAC-G: a release build lost
#    the device silently and Venus only logged "vkQueueSubmit resulted in CS error"); the runtime's queue-loss
#    path (a timeline signal of value 0) stands in for a failed Metal command buffer, which can't be provoked.
# 20. host_memory.c: 16 KiB host-visible allocations as virglrenderer makes them (POSIX shm imported as host memory,
#    the shm fd plus two dups per mapped allocation; STEAMAC-G: Left 4 Dead 2's context died after a blob export and
#    shm_open failed): at a Finder launch's soft RLIMIT_NOFILE of 256 they run out of fds within 256 / 3 allocations,
#    the driver never failing; at the limit steamac-vm raises itself to, 8192 live ones, 20000 free + allocate rounds and
#    8192 live plain allocations of that type succeed, and every fd is closed after the frees.
# shared_image.c (#58): two devices import independent mappings of the same exported shm fd,
#    as virglrenderer's macOS dma-buf emulation does. OPTIMAL and LINEAR, plain and dedicated,
#    A->B and B->A clears/readbacks must share every pixel (no native Vulkan OPAQUE_FD on Metal).
# 21. sparse.c (KosmicKrisp only): vkd3d-proton's Tiled Resources Tier 2 feature gate, standard 2D tiles and
#    per-layer mip tails, strict unbound image/buffer reads and shader residency, minimum-LOD clamps,
#    binary/timeline sparse bind ordering, page relocation and image/plain-buffer aliases; vkd3d-proton's remap stress
#    (100 rounds of tile range updates batched like its UpdateTileMappings: NULL ranges ending a vkQueueBindSparse must
#    unmap); texel buffer views of sparse buffers made before and after binds, following rebinds and unmaps, and the
#    residency of OpImageSparseRead/OpImageSparseFetch through them (CheckAccessFullyMapped after typed buffer loads,
#    4- and 16-byte texels); residency of explicit-gradient, explicit-LOD, fragment implicit-LOD samples, fetches and
#    gathers reaching or passing the last level (NEAREST and LINEAR mip), through samplers clamping the LOD and through
#    views with baseMipLevel > 0 (also fetches, explicit-LOD samples through a MIN reduction sampler and imageLoad of
#    storage views of levels > 0: Metal reported the image's level lod instead of base + lod); gathers whose footprint
#    crosses into an unbound tile (Metal reported them resident); a D32 sparse depth attachment with unbound tiles,
#    plain and MUTABLE_FORMAT (depth tests read 0 and writes are dropped across render passes; within one render pass
#    tile memory keeps them, printed as INFO: Tiled Resources Tier 2 allows it), and a buffer-to-image copy into it
#    (the bound tile reads the copy back; #51: on Apple10 its clears and depth writes were lost); R32/R8 sampler MIN/MAX reduction over bilinear footprints and
#    adjacent mip levels, with weighted-average controls, through immutable samplers, update-after-bind sets that get
#    the reduction sampler after recording (replayed at submission, and one-time-submit) and sets rewritten before a
#    resubmission; then (sparse minmax-log, MESA_KK_DEBUG=minmax) where KosmicKrisp emulates MIN/MAX (before Apple10),
#    dispatches without a reduction sampler bound must run the pipeline's program without the emulation (its log
#    names every other program compiled: none until a reduction sampler is bound, then the emulating one once; a
#    pipeline created after its layout got one compiles the emulating program first and the plain one on first use).
# 22. residency.c (KosmicKrisp only; STEAMAC-G): Metal 4 takes an attachment as resident only when its base texture object
#    is in a residency set of the command buffer or queue (not the heap it was placed in, the buffer it was made from or
#    the view bound). Every kind of attachment KosmicKrisp makes is rendered (clear/store, meta clears, resolves, a blit):
#    textures in heaps of the device-local and host-visible types, in the private heap of a host pointer import (tiled)
#    and of the imported buffer (LINEAR, also through the 2D array view input attachments get), 4x MSAA color/depth/stencil
#    (also host-imported), depth/stencil, format views, layer views, 2D views of 3D images, sparse binding images, images
#    at offsets of one allocation. Run with MTL_DEBUG_LAYER_WARNING_MODE=nslog (Metal does not report it otherwise; with
#    warnings logged the error assert mode aborts on it), any "not added to any residency set" line fails it.
# 23. provoking_last.c (KosmicKrisp only; STEAMAC-G): flat varyings with the last vertex provoking (zink keeps GL's) in
#    strips, an instanced strip, fans and lists drawn into a 2560x1600 LINEAR B8G8R8A8 host pointer import (zink's window
#    buffer); both triangles of each cell must take the last vertex's color, and the command buffers' records
#    (MESA_KK_DEBUG=cbs, child process) must show one render pass: the unroll kernel ended the render pass around every
#    such draw (Steam's web helper's first frame: 13 window-sized render passes, where M3+ GPUs lost the device). Direct
#    draws (no compute encoder either: the CPU writes their indices); indexed draws whose indices a vkCmdUpdateBuffer
#    earlier in the command buffer writes (the unroll kernels run before the render pass, after the update); two command
#    buffers unrolling different indices, the first waiting for a timeline semaphore at its submission, the second
#    submitted after it (each keeps its own colors); indexed indirect draws with a geometry shader draw among them (2
#    render passes: the GS's compute pass ends the first, the unrolls' heap allocations must survive it). The records'
#    Metal command buffers: one for direct draws, 2 for the indexed ones (the render pass in one of its own after the
#    update and unrolls), and one for a clear, 8 blits and 8 render passes without unrolls in one command buffer (a Metal
#    command buffer per render pass doubled the GPU time of Steam's web helper's blits). 600 render passes of one indexed
#    draw each (KK 0140, STEAMAC-P4/CX: OpenGL games' recordings of 77 GB) must stay within 40 Metal command buffers and
#    600 MB of command storage, with every color right.
# 24. compilers.c (KosmicKrisp only; STEAMAC-31/39): 8 threads create an instance and a device each at the same moment
#    (virglrenderer: one per Venus context, a ring thread each, all created as a guest session starts) and then compile
#    16 compute pipelines each at the same time: the devices must share one MTL4Compiler (KK_WORKAROUND_11; concurrent
#    compiles on several MTL4Compilers corrupted the heap on macOS 27 betas 1-4, where KosmicKrisp had turned it off) and
#    compiles must still overlap on it (MESA_KK_DEBUG=compiles, child process); a compiling thread must be named after
#    its compile (crash reports show every thread's name).
# 25. atomic64.c: 64-bit atomic min/max on a storage buffer (32768 invocations hammering
#    OpAtomicUMax/UMin, with the CPU recomputing every expectation; the racy fetch results
#    checked against the values written, and the fetch result checked exactly with one invocation, through
#    a descriptor and through a buffer device address: nir_to_msl's bounds-check `if` around the descriptor
#    form hid a redeclared result temp that the pointer form rejected) and
#    64-bit atomics in workgroup memory, with signed 64-bit min/max in a pipeline of its own because
#    MSL has no atomic_long at all — Dragon's Dogma 2's first shader gap
#    (VK_KHR_shader_atomic_int64: Metal has only a void min/max on device atomic_ulong, and nothing in
#    threadgroup memory).
# 26. wave_vertex.c: wave ops in the vertex stage — lane id, ballot, exclusive scan, broadcast-first,
#    with a full and a partial-SIMD-group draw, plus the same ops in the fragment stage as a control.
#    Dragon's Dogma 2's second gap: Metal rejects the [[thread_index_in_simdgroup]] attribute in a
#    vertex function while allowing every SIMD-group function there.
# 27. image_atomic64.c: the storage-image counterpart of 25 (VK_EXT_shader_image_atomic_int64):
#    512 workgroups x 64 invocations race 64-bit imageAtomicMax/imageAtomicMin over two 16x16
#    R64_UINT storage images, with the CPU recomputing every texel from the same mix() and the same
#    coordinate mapping, plus a single-invocation pipeline that checks the returned (fetch) value
#    exactly when uncontended.
# 28. tess_components.c: two tessellation pipelines whose vertex shader writes POSITION (float3) one component at a
#    time next to TEXCOORD in the same location (dxil-spirv's packing, Ratchet & Clank: Rift Apart, #49). The
#    pipeline must compile (component stores to the captured outputs, SPIRV-Cross 0042) and draw: the vertex stage
#    packed both into one 16-byte vector while the control stage read them as two members (32 bytes), so patches
#    took their corners from the wrong vertices and nothing was drawn (SPIRV-Cross 0056). The second control
#    shader reads only POSITION; dummy padding must retain the unused TEXCOORD's stride. Every pixel checked.
#    stage_widths.c (MoltenVK, historical STEAMAC-2M/88): ordinary raster vector
#    widths retain written lanes, zero absent ones, and preserve logical shader
#    values across plain/component/array/block interfaces and cache round trips.
#    sentry-87-components.sh (MoltenVK, STEAMAC-87/BB): split location components
#    retain distinct vertex/fragment user names beside a width-linked varying,
#    including interface blocks, float3+float, and serialized-cache reversal.
#    sentry-2m-link.sh (MoltenVK, STEAMAC-2M): fragment inputs whose vertex output has
#    another numeric type read its bits, ones without a vertex output read zeros.
# indirect_count.c (STEAMAC-G, Counter-Strike 2 PageFaults): frames of five render passes (four MSAA 2x) with six
# vkCmdDrawIndexedIndirectCount batches each (maxDrawCount 21, stride 20) whose counts and commands a compute
# pass writes between render passes, also in the previous command buffer of the submit; three frames in flight.
# Every draw below the count must run its own frame's command with the right gl_DrawID, none past it. Also with
# command buffers recorded once and submitted every third frame, and with the draws in secondary command buffers.
# On KosmicKrisp also the line command queue errors print of these commands (MESA_KK_DEBUG=cbs prints it too).
# generated_commands.c (KosmicKrisp only, BeamNG.drive): VK_EXT_device_generated_commands with the token streams
# vkd3d-proton makes of D3D12 command signatures: constants, sequence index, vertex and index buffers per draw,
# 52-byte stride, GPU counts, explicit preprocessing, strips with restart, geometry shaders and tessellation.
# projected_samples.c (KosmicKrisp only, Red Dead Redemption 2 on M1 and M2): textures read at a quotient of two
# components of a sample-rate input, which Metal's compiler could not link; eight shapes against a reference.
# shader_lanes.c (KosmicKrisp only, 0164/0166): values carried by loops, and subgroup ballots in a loop that helper
# invocations skip, at 1 and 4 samples (Godot 4's light clusters).
# A SPIR-V 1.6 module that leaves its buffer out of the entry point's interface must compile as well (0183, #242).
# undef_images.c (KosmicKrisp only, 0174/0178): shaders that sample, load, query and store an undefined image.
# sparse_streaming.c (KosmicKrisp only, #224/#225): BC sparse images with TRANSFER_DST usage keep what is copied into
# every level, down to images of one block, and read zero where unbound; bursts of sparse binds that mix read-only,
# storage and BC images and residency buffers complete.
# pipeline_memory.c (KosmicKrisp only, #226): 64 pipelines with one large fragment shader hold its MSL about once,
# draw with their own vertex shaders and give the heap back when destroyed.
# cmd_buffer_memory.c (KosmicKrisp only): 4096 reset command buffers hold little heap (Counter-Strike 2 keeps as many),
# and a recording of 6000 updates submitted twice, the second time replayed from its command list, writes them all.
# 25-27 print the capability they need and skip when the driver does not advertise it, so an honest
# driver stays green; when it is advertised, the values must be right. REPRO_FORCE=1 skips the
# capability check and makes the pipeline fail to compile, reproducing the game's failure on the host.
# image_views.c (KosmicKrisp only; STEAMAC-62/64/3/G): single-layer non-array
# 2D slice overflow is recovered and checked by clear/readback. Other invalid
# ranges (empty, REMAINING_ARRAY_LAYERS, 3D slices, narrowed counts) and formats
# still fail before Metal; valid remaining-layer and 3D-slice controls create.
# nir_cache.c (KosmicKrisp only; STEAMAC-6M/6K): corrupted precompiled NIR,
# checksum corruption, missing checksum and legacy entries must be cache misses
# before nir_deserialize; an unmodified control and every rebuilt pipeline dispatch
# and read back 42. Each rejected entry logs once, not on the second lookup.
# linear_images.c (KosmicKrisp only; STEAMAC-3F/6Y): LINEAR images with mips, layers, volume depth or
# samples beyond what the format query advertises are refused by vkCreateImage (each case in its own
# process: the old driver reached Metal's `Linear texture: cannot be mipmapped` abort on bind); valid
# LINEAR and seven-mip OPTIMAL images, imported or not, still create, bind and view their last mip.
# encoder_shapes.c (KosmicKrisp only; STEAMAC-74/73): with MESA_KK_DEBUG=shapes (Apple9+ logs without it) each
# render encoder shape is logged once per thread: 100 shapes over 30 frames must log exactly the lines of one frame
# (0073's direct-mapped cache logged 2275 render shape lines), and 300 shapes stop at 256 with one note.
# sentry-ah-no-vertex.c (KosmicKrisp only; STEAMAC-AH): a graphics pipeline without a vertex shader (fragment
# shader only) must fail creation instead of faulting the process (the bind dereferenced the missing vertex
# shader); a vertex + fragment control draws every pixel green.
# compile_pool.c (KosmicKrisp only; KK 0109): the process-wide compile pool on the real driver, with the Mesa
# disk cache off so every program compiles: 200 programs from a reusable command buffer; 60 dispatched after a
# render pass from one-time-submit frames (async on: left out while compiling, all must land within 30 s);
# a device destroyed with 300 destroyed programs queued; the pool restarting for a new device; two devices on
# two threads, one destroyed while the other compiles. Default thread count and MESA_KK_COMPILE_THREADS=1.
# Then (KK 0130, STEAMAC-P4/MQ) a device that never submits creates and destroys 2000 programs with a 1 MiB
# budget: creation waits for the pool and all compile. KK 0135 checks the cap across two simultaneous devices,
# including running jobs, and exercises pressure limits, recovery and queued-job cancellation.
# sentry-bj-destroyed-view.c (KosmicKrisp only, REPRO_CASE=sentry-bj; STEAMAC-BJ/BK): a render pass with a live
# view clears to green without a log line; one whose framebuffer view was destroyed must be named ("not alive")
# and the render pass, its clears and draws left out (KK 0141, STEAMAC-ZF/ZG): it faulted Mesa's common
# vkCmdBeginRenderPass. Commands after it in the command buffer still run.
# sentry-bn-entrypoint.m (KosmicKrisp only, REPRO_CASE=sentry-bn; STEAMAC-BN/BP): the driver's
# mtl_new_render_pipeline with a missing, fragment-stage or absent vertex function must return NULL instead of
# Metal's `vertexFunction must not be nil` abort; a valid pair draws 16 green pixels.
# sentry-bn-bc6h.c (KosmicKrisp only, REPRO_CASE=sentry-bn-bc6h; STEAMAC-BN/D5 on 1.9.15): a graphics pipeline with a
# BC6H_UFLOAT color attachment (never advertised as COLOR_ATTACHMENT) must fail creation instead of aborting in
# Metal's "not color renderable" descriptor validation; an RGBA8 control draws 16 green pixels.
# sentry-cg-mesh.c (KosmicKrisp only, REPRO_CASE=sentry-cg-mesh; STEAMAC-CG/CH): a mesh + fragment pipeline, which has no
# input assembly state, must fail creation on a driver without mesh shading instead of faulting kk_gather_program.
# sentry-ct-encoders.c (KosmicKrisp only, REPRO_CASE=sentry-ct-encoders; STEAMAC-G/CT): 40,000 clear-only render
# passes and 40,000 dependent buffer copies in one command buffer; Metal 4 failed the single Metal command buffer at
# commit with OutOfMemory (nothing ran, M1 Max: past ~37,000 render passes) until KosmicKrisp split it every 4096
# encoders. Every copy must see the one before it. Uses several GB of command-allocator storage.
# sentry_ag.c statistics on KosmicKrisp (REPRO_CASE=sentry-dn-statistics, also in the full KosmicKrisp run;
# STEAMAC-DN/DP): vkCmdBeginQuery on a pipeline statistics pool (not supported) faulted kk_CmdBeginQueryIndexedEXT
# on the pool's NULL occlusion index table; its queries must report zero counters with availability.
# queue_residency.c (REPRO_CASE=queue-residency; STEAMAC-3/D8/D9): 40 VkDevices alive at once on one physical
# device each fill and read back their own buffer, then half are replaced; MoltenVK aborted at the 33rd
# (32 residency sets per shared MTLCommandQueue).
# sentry-5-copy-range.c (MoltenVK only, REPRO_CASE=sentry-5-copy-range; STEAMAC-5/D3/D4): a 128x128 readback is
# checked byte for byte and its shape logged once ("[mvk-copy] shape"); the same copy into a 4 KiB buffer is logged
# ("buffer span past the Metal buffer") and not encoded, where Metal API validation aborted the process.
# sentry-e9-cache-msl.c (MoltenVK only, REPRO_CASE=sentry-e9-cache-msl, also in the full MoltenVK run; STEAMAC-E9): a
# pipeline cache whose cached MSL has zeroed bytes (a damaged cache file) must drop that entry ("[mvk-cache] dropped")
# instead of compiling the source cut off at the zero byte ("Shader library compile failed"); a pipeline created with
# the cache still writes its value. The unmodified cache is the control.
# fp16_denorm.c (KosmicKrisp only, #174): check advertised FP16 denorm preservation and 32-bit-only
# independence, and dispatch an explicit DenormPreserve 16 compute shader. Subnormal inputs must
# produce exact normal results, and normal inputs must produce exact subnormal results.
# nan_const.c (KosmicKrisp only, 0155): float NaN constants keep raw bits: payloads,
# signaling NaNs, -0, runtime bitmask, and f16 (when shaderFloat16 is supported).
# doom_eternal.c (KosmicKrisp only, #172): only the game's Vulkan application name gets both
# depthBounds and wideLines. Check the reported range and create the device with both enabled.
# All run with Metal API validation in assert mode (MTL_DEBUG_LAYER), so a Metal validation error
# fails the run instead of aborting a VM later.
# All applicable tests must pass on MoltenVK. On KosmicKrisp all but 5 and 10 must pass (1 sizes the descriptor pool with
# combinedImageSamplerDescriptorCount like gamescope; 2 skips the VK_NULL_HANDLE binds, which virglrenderer no
# longer passes to the driver; 9 without the MSL log, which is MoltenVK's; 13 expects (0, 0, 0, 0) past the end of
# an RGBA8 view, MoltenVK returns alpha 1); not run there: 5 (Mesa !44928 is a draft: strip-GS transform feedback
# pipelines fail to create, the counter overshoots on overflow), 10 (expects MoltenVK's clean creation failures;
# KosmicKrisp creates and draws these layouts).
set -eu

GAMESCOPE_REPO=https://github.com/ValveSoftware/gamescope.git
GAMESCOPE_TAG=3.16.28
GAMESCOPE_COMMIT=fa0b4d3342078f01eadff0193e09c3b561f40c03

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
inc=$root/work/build/host-moltenvk/src/Package/Release/MoltenVK/include
driver=${REPRO_DRIVER:-moltenvk}
case $driver in
moltenvk)
	work=$root/work/build/host-moltenvk/repro
	libdir=${1:-$root/work/out/host/lib}
	link="-L$libdir -lMoltenVK -Wl,-rpath,$libdir"
	export MVK_CONFIG_LOG_LEVEL=1
	;;
kosmickrisp)
	work=$root/work/build/host-kosmickrisp/repro
	kk=${1:?usage: REPRO_DRIVER=kosmickrisp $0 <libvulkan_kosmickrisp.dylib>}
	# The loader resolves library_path relative to the ICD file's directory, so make it absolute
	# (vkCreateInstance fails with VK_ERROR_INCOMPATIBLE_DRIVER otherwise).
	case $kk in
	/*) ;;
	*) kk=$PWD/$kk ;;
	esac
	brew list --versions vulkan-loader > /dev/null 2>&1 || brew install vulkan-loader
	loader=$(brew --prefix vulkan-loader)/lib
	link="-L$loader -lvulkan -Wl,-rpath,$loader"
	mkdir -p "$work"
	printf '{"file_format_version": "1.0.1", "ICD": {"library_path": "%s", "api_version": "1.4.0"}}\n' \
		"$kk" > "$work/kosmickrisp_icd.json"
	export VK_DRIVER_FILES="$work/kosmickrisp_icd.json"
	unset VK_ICD_FILENAMES
	# Every case reads back exact results, so draws and dispatches wait for their programs instead of
	# being left out of a "frame" while they compile (0106/0107; with a cold Metal cache after a fresh
	# build that blanked random draw cases). Cases that cover the async path set it back on.
	export MESA_KK_ASYNC_DRAWS=0
	;;
*)
	echo "REPRO_DRIVER must be moltenvk or kosmickrisp" >&2
	exit 2
	;;
esac
export MTL_DEBUG_LAYER=1 MTL_DEBUG_LAYER_ERROR_MODE=assert

brew list --versions glslang > /dev/null 2>&1 || brew install glslang
brew list --versions spirv-tools > /dev/null 2>&1 || brew install spirv-tools
mkdir -p "$work"

# build <program> [cflags...]: $here/<program>.c -> $work/<program>, linked against the driver
build() {
	prog=$1
	shift
	# shellcheck disable=SC2086
	xcrun clang -std=c11 -Wall -Werror -O1 "$@" -I"$inc" "$here/$prog.c" $link -o "$work/$prog"
}

run_sentry_ag() {
	build sentry_ag
	ag_log=$work/sentry-ag.log
	"$work/sentry_ag" > "$ag_log" 2>&1 || { cat "$ag_log"; return 1; }
	cat "$ag_log"
	if grep -E 'Invalid sample buffer length|Could not create MTLCounterSampleBuffer|AGX: Texture read/write assertion' "$ag_log"; then
		echo "sentry-ag: unexpected Metal counter/pitch failure" >&2
		return 1
	fi
	python3 "$here/sentry_ag_gpu.py" "${REPRO_MOLTENVK_SOURCE:-$root/work/build/host-moltenvk/src}" "$work/sentry-ag-gpu"
}

# run_sentry_e9 <sentry_e9.comp.spv>
run_sentry_e9() {
	build sentry-e9-cache-msl
	for mode in control damaged; do
		e9_log=$work/sentry-e9-$mode.log
		"$work/sentry-e9-cache-msl" "$1" "$mode" > "$e9_log" 2>&1 || { cat "$e9_log"; return 1; }
		grep '^OK sentry-e9' "$e9_log"
		if grep -q 'Shader library compile failed' "$e9_log"; then
			cat "$e9_log"
			echo "FAIL sentry-e9-cache-msl $mode: Metal compiled a cached MSL source" >&2
			return 1
		fi
		dropped=$(grep -c '^\[mvk-cache\] dropped' "$e9_log" || true)
		expected=0
		[ "$mode" = damaged ] && expected=1
		if [ "$dropped" -ne "$expected" ]; then
			cat "$e9_log"
			echo "FAIL sentry-e9-cache-msl $mode: $dropped dropped cache entries, expected $expected" >&2
			return 1
		fi
	done
}

if [ "${REPRO_CASE:-}" = shared_image ]; then
	build shared_image
	"$work/shared_image"
	exit
fi
if [ "${REPRO_CASE:-}" = sentry-94-uploads ]; then
	build sentry-94-uploads
	"$work/sentry-94-uploads"
	exit
fi
if [ "${REPRO_CASE:-}" = sentry-g-brackets ]; then
	[ "$driver" = kosmickrisp ] || { echo "sentry-g-brackets requires KosmicKrisp" >&2; exit 2; }
	exec "$here/sentry-g-brackets.sh" "$kk"
fi
# #107: keep keys beyond a small inline budget. Test warm and evicted disk
# data in separate processes so a live pipeline cannot hide a missing write.
run_pipeline_cache() (
	set -eu
	tmp=$(mktemp -d "$work/pipeline-cache.XXXXXXXX")
	trap 'rm -rf "$tmp"' EXIT
	export MESA_KK_PIPELINE_CACHE_KB=16 MESA_SHADER_CACHE_DIR="$tmp/warm"
	export MESA_SHADER_CACHE_DISABLE=false
	mkdir "$tmp/warm" "$tmp/cold"
	"$work/compile_pool" "$work/compile_pool.spv" "$tmp/cache" save
	"$work/compile_pool" "$work/compile_pool.spv" "$tmp/cache" warm
	MESA_SHADER_CACHE_DIR="$tmp/cold" "$work/compile_pool" "$work/compile_pool.spv" "$tmp/cache" cold
	export MESA_SHADER_CACHE_DISABLE=true
	"$work/compile_pool" "$work/compile_pool.spv" "$tmp/full" standalone
	"$work/compile_pool" "$work/compile_pool.spv" "$tmp/full" warm
	"$work/compile_pool" "$work/compile_pool.spv" "$tmp/cache" cold
)

build_compile_pool() {
	glslangValidator -V --quiet "$here/shaders/compile_pool.comp" -o "$work/compile_pool.spv"
	glslangValidator -V --quiet -x "$here/shaders/sentry_ah.vert" -o "$work/sentry_ah.vert.inc"
	glslangValidator -V --quiet -x "$here/shaders/compile_pool.frag" -o "$work/compile_pool.frag.inc"
	glslangValidator -V --quiet -x -DWRITE_ARGS "$here/shaders/compile_pool.frag" -o "$work/compile_pool.writer.inc"
	glslangValidator -V --quiet -x "$here/shaders/compile_pool_giant.comp" -o "$work/compile_pool_giant.comp.inc"
	build compile_pool -lpthread -I"$work"
}

run_compile_pool() {
	MESA_SHADER_CACHE_DISABLE=1 MESA_KK_ASYNC_DRAWS= "$work/compile_pool" "$work/compile_pool.spv"
	MESA_SHADER_CACHE_DISABLE=1 MESA_KK_ASYNC_DRAWS= MESA_KK_COMPILE_THREADS=1 "$work/compile_pool" "$work/compile_pool.spv"
	MESA_SHADER_CACHE_DISABLE=1 MESA_KK_ASYNC_DRAWS=1 MESA_KK_COMPILE_WAIT_MS=2 MESA_KK_COMPILE_THREADS=1 \
		"$work/compile_pool" "$work/compile_pool.spv" draws
	MESA_SHADER_CACHE_DISABLE=1 MESA_KK_COMPILE_QUEUE_MIB=1 "$work/compile_pool" "$work/compile_pool.spv" flood
	run_compile_memory
}

run_compile_memory() (
	export MESA_SHADER_CACHE_DISABLE=1
	MESA_KK_COMPILE_QUEUE_MIB=1 "$work/compile_pool" "$work/compile_pool.spv" memory
	MESA_KK_COMPILE_QUEUE_MIB=1 MESA_KK_COMPILE_THREADS=1 "$work/compile_pool" "$work/compile_pool.spv" giant
	for threads in 1 3; do
		MESA_KK_COMPILE_QUEUE_MIB=0 MESA_KK_COMPILE_THREADS=$threads \
			"$work/compile_pool" "$work/compile_pool.spv" pressure
	done
)

case ${REPRO_CASE:-} in
compile-pool|compile-memory)
	[ "$driver" = kosmickrisp ] || { echo "$REPRO_CASE requires KosmicKrisp" >&2; exit 2; }
	build_compile_pool
	if [ "$REPRO_CASE" = compile-memory ]; then
		run_compile_memory
	else
		run_compile_pool
	fi
	exit 0
	;;
esac

if [ "${REPRO_CASE:-}" = pipeline-cache ]; then
	build_compile_pool
	run_pipeline_cache
	exit 0
fi

run_tess_components() {
	tspv=$work/tess-spv
	mkdir -p "$tspv"
	for s in "$here"/shaders/tess_components/*; do
		glslangValidator -V --quiet "$s" -o "$tspv/$(basename "$s").spv"
	done
	build tess_components
	"$work/tess_components" "$tspv"
	if [ "$driver" = kosmickrisp ]; then
		for s in tc.vert tc.tesc; do
			glslangValidator -V --quiet -DCOUNT_INVOCATIONS "$here/shaders/tess_components/$s" -o "$tspv/count_$s.spv"
		done
		"$work/tess_components" "$tspv" indirect
	fi
}

run_indirect_count() {
	icspv=$work/indirect-count-spv
	mkdir -p "$icspv"
	for s in "$here"/shaders/indirect_count/*; do
		glslangValidator -V --quiet --target-env vulkan1.2 "$s" -o "$icspv/$(basename "$s").spv"
	done
	build indirect_count
	"$work/indirect_count" "$icspv" "${REPRO_FRAMES:-3000}"
	"$work/indirect_count" "$icspv" "${REPRO_FRAMES:-3000}" reuse
	"$work/indirect_count" "$icspv" "${REPRO_FRAMES:-3000}" secondary
	[ "$driver" = kosmickrisp ] || return 0
	# What command queue errors report of the GPU's commands (patch 0134)
	MESA_KK_DEBUG=cbs "$work/indirect_count" "$icspv" 6 > "$work/counted.log" 2>&1 || { cat "$work/counted.log"; exit 1; }
	MESA_KK_DEBUG=cbs "$work/indirect_count" "$icspv" 6 past-indices > "$work/past-indices.log" 2>&1 || { cat "$work/past-indices.log"; exit 1; }
	python3 - "$work/counted.log" "$work/past-indices.log" <<'PY'
import pathlib, re, sys
for path, past in zip(sys.argv[1:], (False, True)):
    text = pathlib.Path(path).read_text()
    lines = re.findall(r'kk: indirect count draws: (\d+) ran, max count=(\d+) vertices=(\d+) instances=(\d+) first=(\d+) '
                       r'vertex-offset=(\d+) first-instance=(\d+), (\d+) past the index buffer; completed command buffers: (\d+) ran', text)
    assert lines, f'FAIL: no indirect count draw diagnostics in {path}'
    rows = [tuple(map(int, line)) for line in lines]
    for ran, count, vertices, instances, first, offset, instance, beyond, _ in rows:
        assert ran and 0 < count <= 21 and (vertices, instances, first, offset) == (3, 1, 0, 0), rows
        assert 32 <= instance < 7 * 32, rows
        assert beyond == (ran if past else 0), rows
    # The test checks a frame when its ring slot comes up again: frames 1 to 4 of 6
    drawn = int(re.search(r'(\d+) counted draws', text).group(1))
    assert sum(row[0] for row in rows if row[6] >> 5 <= 4) == drawn, (rows, drawn)
print('OK   indirect count draw diagnostics: ran, maxima and draws past the index buffer')
PY
}

if [ "${REPRO_CASE:-}" = indirect-count ]; then
	run_indirect_count
	exit 0
fi

run_sparse_streaming() {
	build sparse_streaming
	"$work/sparse_streaming" contents
	"$work/sparse_streaming" order
}

if [ "${REPRO_CASE:-}" = sparse-streaming ]; then
	[ "$driver" = kosmickrisp ] || { echo "$REPRO_CASE requires KosmicKrisp" >&2; exit 2; }
	run_sparse_streaming
	exit 0
fi

run_pipeline_memory() {
	pmspv=$work/pipeline-memory-spv
	mkdir -p "$pmspv"
	glslangValidator -V --quiet "$here/shaders/pipeline_memory/pipeline_memory.vert" -o "$pmspv/pipeline_memory.vert.spv"
	python3 - > "$pmspv/pipeline_memory.frag" <<'PY'
print('#version 450\nlayout(location = 0) in vec4 v;\nlayout(location = 0) out vec4 color;\nvoid main()\n{\n\tvec4 c = v;')
for i in range(300):
    print(f'\tc = c.yzxw * {1 + i / 4096:.6f} + '
          f'vec4(c.x * {i % 7 + 1}.0, {i}.0 - c.y, c.z / (abs(c.x) + {i + 1}.0), 0.0) * 0.001;')
print('\tcolor = vec4(c.xyz, v.w);\n}')
PY
	glslangValidator -V --quiet "$pmspv/pipeline_memory.frag" -o "$pmspv/pipeline_memory.frag.spv"
	build pipeline_memory
	# Without Metal's validation layer, whose own allocations would count
	MESA_SHADER_CACHE_DISABLE=1 MTL_DEBUG_LAYER=0 "$work/pipeline_memory" "$pmspv"
}

if [ "${REPRO_CASE:-}" = pipeline-memory ]; then
	[ "$driver" = kosmickrisp ] || { echo "$REPRO_CASE requires KosmicKrisp" >&2; exit 2; }
	run_pipeline_memory
	exit 0
fi

build_large_shaders() {
	ptspv=$work/pipeline-translate-spv
	mkdir -p "$ptspv"
	for s in vert frag comp write; do
		python3 "$here/shaders/pipeline_translate/generate.py" "$s" > "$ptspv/large.$s"
		stage=$s
		[ "$s" != write ] || stage=frag
		glslangValidator -V --quiet -S "$stage" "$ptspv/large.$s" -o "$ptspv/$s.spv"
	done
}

run_pipeline_async() {
	build_large_shaders
	build pipeline_async
	MESA_SHADER_CACHE_DISABLE=1 MESA_KK_ASYNC_DRAWS= "$work/pipeline_async" "$ptspv" async
	MESA_SHADER_CACHE_DISABLE=1 MESA_KK_ASYNC_DRAWS=0 "$work/pipeline_async" "$ptspv" sync
}

if [ "${REPRO_CASE:-}" = pipeline-async ]; then
	[ "$driver" = kosmickrisp ] || { echo "$REPRO_CASE requires KosmicKrisp" >&2; exit 2; }
	run_pipeline_async
	exit 0
fi

run_pipeline_translate() {
	build_large_shaders
	build pipeline_translate
	MESA_SHADER_CACHE_DISABLE=1 "$work/pipeline_translate" "$ptspv"
}

if [ "${REPRO_CASE:-}" = pipeline-translate ]; then
	[ "$driver" = kosmickrisp ] || { echo "$REPRO_CASE requires KosmicKrisp" >&2; exit 2; }
	run_pipeline_translate
	exit 0
fi

run_projected_samples() {
	pspv=$work/projected-spv
	mkdir -p "$pspv"
	glslangValidator -V --quiet "$here/shaders/projected.vert" -o "$pspv/projected.vert.spv"
	for shape in 0 1 2 3 4 5 6 7 8; do
		glslangValidator -V --quiet -DSHAPE=$shape "$here/shaders/projected.frag" -o "$pspv/projected-$shape-0.frag.spv"
		glslangValidator -V --quiet -DSHAPE=$shape -DREFERENCE "$here/shaders/projected.frag" -o "$pspv/projected-$shape-1.frag.spv"
	done
	build projected_samples
	"$work/projected_samples" "$pspv"
	"$work/projected_samples" "$pspv" generated-commands
}

if [ "${REPRO_CASE:-}" = projected-samples ]; then
	[ "$driver" = kosmickrisp ] || { echo "$REPRO_CASE requires KosmicKrisp" >&2; exit 2; }
	run_projected_samples
	exit 0
fi

run_shader_lanes() {
	lanes=$work/shader-lanes-spv
	mkdir -p "$lanes"
	for s in loop_registers.comp msaa_helper.vert msaa_helper.frag; do
		glslangValidator -V --quiet --target-env vulkan1.3 "$here/shaders/shader_lanes/$s" -o "$lanes/$s.spv"
	done
	# The same shader without its buffer in the entry point's interface
	spirv-dis "$lanes/loop_registers.comp.spv" | sed 's/^\( *OpEntryPoint GLCompute %main "main"\).*/\1/' > "$lanes/unlisted.spvasm"
	spirv-as --target-env vulkan1.3 "$lanes/unlisted.spvasm" -o "$lanes/unlisted.comp.spv"
	build shader_lanes
	"$work/shader_lanes" "$lanes"
}

if [ "${REPRO_CASE:-}" = shader-lanes ]; then
	[ "$driver" = kosmickrisp ] || { echo "$REPRO_CASE requires KosmicKrisp" >&2; exit 2; }
	run_shader_lanes
	exit 0
fi

run_undef_images() {
	undef=$work/undef-images-spv
	mkdir -p "$undef"
	glslangValidator -V --quiet "$here/shaders/v.vert" -o "$undef/v.vert.spv"
	for s in sample.frag storage.frag storage.comp; do
		spirv-as --target-env vulkan1.1 "$here/shaders/undef_images/$s.spvasm" -o "$undef/$s.spv"
	done
	build undef_images
	"$work/undef_images" frag "$undef/sample.frag.spv" "$undef/v.vert.spv"
	"$work/undef_images" frag "$undef/storage.frag.spv" "$undef/v.vert.spv"
	"$work/undef_images" comp "$undef/storage.comp.spv"
}

if [ "${REPRO_CASE:-}" = undef-images ]; then
	[ "$driver" = kosmickrisp ] || { echo "$REPRO_CASE requires KosmicKrisp" >&2; exit 2; }
	run_undef_images
	exit 0
fi

run_generated_commands() {
	build generated_commands
	"$work/generated_commands"
}

if [ "${REPRO_CASE:-}" = generated-commands ]; then
	[ "$driver" = kosmickrisp ] || { echo "$REPRO_CASE requires KosmicKrisp" >&2; exit 2; }
	run_generated_commands
	exit 0
fi

run_cmd_buffer_memory() {
	build cmd_buffer_memory
	MTL_DEBUG_LAYER=0 "$work/cmd_buffer_memory"
}

if [ "${REPRO_CASE:-}" = cmd-buffer-memory ]; then
	[ "$driver" = kosmickrisp ] || { echo "$REPRO_CASE requires KosmicKrisp" >&2; exit 2; }
	run_cmd_buffer_memory
	exit 0
fi

if [ "${REPRO_CASE:-}" = tess-components ]; then
	run_tess_components
	exit 0
fi

run_split_queries() {
	"$work/queries" "$1" 2x
	"$work/queries" "$1" 4x
}

if [ "${REPRO_CASE:-}" = queries ] || [ "${REPRO_CASE:-}" = split-queries ]; then
	for s in v.vert f.frag; do
		glslangValidator -V --quiet "$here/shaders/$s" -o "$work/$s.spv"
	done
	build queries
	if [ "$REPRO_CASE" = split-queries ]; then
		[ "$driver" = kosmickrisp ] || { echo "split-queries requires KosmicKrisp" >&2; exit 2; }
		run_split_queries "$work"
		exit 0
	fi
	exec "$work/queries" "$work"
fi
if [ "${REPRO_CASE:-}" = command-allocator ]; then
	[ "$driver" = kosmickrisp ] || { echo "command-allocator requires KosmicKrisp" >&2; exit 2; }
	exec "$here/command-allocator.sh" "$kk"
fi

if [ "${REPRO_CASE:-}" = attachmentless ]; then
	[ "$driver" = kosmickrisp ] || { echo "attachmentless requires KosmicKrisp" >&2; exit 2; }
	dir=$work/attachmentless-spv
	mkdir -p "$dir"
	for s in msaa.vert msaa.frag; do
		glslangValidator -V --quiet "$here/shaders/$s" -o "$dir/$s.spv"
	done
	build invalid_usage
	exec "$work/invalid_usage" "$dir" attachmentless
fi

run_meta_push() {
	glslangValidator -V --quiet -DMULTISAMPLE "$here/shaders/meta_push.frag" -o "$1/meta_push_ms.frag.spv"
	"$work/geometry" "$1" meta-push
}

if [ "${REPRO_CASE:-}" = meta-push ]; then
	[ "$driver" = kosmickrisp ] || { echo "meta-push requires KosmicKrisp" >&2; exit 2; }
	dir=$work/meta-push-spv
	mkdir -p "$dir"
	for s in v.vert meta_push.frag; do
		glslangValidator -V --quiet "$here/shaders/$s" -o "$dir/$s.spv"
	done
	build geometry
	run_meta_push "$dir"
	exit 0
fi

if [ "${REPRO_CASE:-}" = provoking-last ]; then
	[ "$driver" = kosmickrisp ] || { echo "provoking-last requires KosmicKrisp" >&2; exit 2; }
	dir=$work/provoking-last-spv
	mkdir -p "$dir"
	for s in flat_last.vert flat_last.frag flat_last.geom; do
		glslangValidator -V --quiet "$here/shaders/$s" -o "$dir/$s.spv"
	done
	build provoking_last
	"$work/provoking_last" "$dir"
	exit 0
fi

if [ "${REPRO_CASE:-}" = msaa-resolve ]; then
	[ "$driver" = kosmickrisp ] || { echo "msaa-resolve requires KosmicKrisp" >&2; exit 2; }
	build residency
	residency_log=$work/msaa-resolve.log
	MESA_KK_DEBUG=cbs MTL_DEBUG_LAYER_WARNING_MODE=nslog "$work/residency" > "$residency_log" 2>&1 ||
		{ cat "$residency_log"; exit 1; }
	# A bound resolve texture requires a resolve on every actual Metal pass.
	# Barriers alone don't restart one; a clear does. Suspension stores samples only.
	for shape in '1 2 1' '2 4 2' '2 4 1'; do
		set -- $shape
		grep -Fq ": $1 render passes ($1 MSAA, max ${2}x, color-resolves=$3)" "$residency_log" ||
			{ grep 'MSAA' "$residency_log"; echo "FAIL ${2}x MSAA: expected $1 passes, $3 resolves"; exit 1; }
	done
	grep '^OK.*MSAA' "$residency_log"
	exit 0
fi
if [ "${REPRO_CASE:-}" = sentry-g-views ]; then
	[ "$driver" = kosmickrisp ] || { echo "sentry-g-views requires KosmicKrisp" >&2; exit 2; }
	build image_views
	exec python3 "$here/image-view-diagnostics.py" "$work/image_views"
fi
if [ "${REPRO_CASE:-}" = sentry-ah ]; then
	glslangValidator -V --quiet -x "$here/shaders/sentry_ah.vert" -o "$work/sentry_ah.vert.inc"
	glslangValidator -V --quiet -x "$here/shaders/sentry_ah.frag" -o "$work/sentry_ah.frag.inc"
	build sentry-ah-no-vertex -I"$work"
	"$work/sentry-ah-no-vertex"
	exit
fi
if [ "${REPRO_CASE:-}" = sentry-bj ]; then
	[ "$driver" = kosmickrisp ] || { echo "sentry-bj requires KosmicKrisp" >&2; exit 2; }
	build sentry-bj-destroyed-view
	"$work/sentry-bj-destroyed-view" live > "$work/sentry-bj-live.log" 2>&1 || { cat "$work/sentry-bj-live.log"; exit 1; }
	cat "$work/sentry-bj-live.log"
	if grep -q 'not alive' "$work/sentry-bj-live.log"; then
		echo "sentry-bj: a live view was reported" >&2
		exit 1
	fi
	"$work/sentry-bj-destroyed-view" destroyed > "$work/sentry-bj.log" 2>&1 || { cat "$work/sentry-bj.log"; exit 1; }
	cat "$work/sentry-bj.log"
	grep -q 'attachment 0/1 (framebuffer, format 37, samples 1) image view 0x[0-9a-f]* is not alive' "$work/sentry-bj.log" || {
		echo "sentry-bj: the destroyed attachment view was not named" >&2
		exit 1
	}
	echo "OK destroyed: the attachment's destroyed view is named and its render pass left out"
	exit
fi
if [ "${REPRO_CASE:-}" = sentry-bn ]; then
	[ "$driver" = kosmickrisp ] || { echo "sentry-bn requires KosmicKrisp" >&2; exit 2; }
	xcrun clang -Wall -Werror -fno-objc-arc -framework Metal -framework Foundation \
		"$here/sentry-bn-entrypoint.m" -o "$work/sentry-bn-entrypoint"
	offset=$(nm "$kk" | awk '$3 == "_mtl_new_render_pipeline" { print $1 }')
	[ -n "$offset" ] || { echo "sentry-bn: no _mtl_new_render_pipeline in $kk" >&2; exit 1; }
	for mode in valid missing wrong-stage nil; do
		"$work/sentry-bn-entrypoint" "$kk" "$offset" "$mode"
	done
	exit
fi
if [ "${REPRO_CASE:-}" = sentry-bn-bc6h ]; then
	[ "$driver" = kosmickrisp ] || { echo "sentry-bn-bc6h requires KosmicKrisp" >&2; exit 2; }
	glslangValidator -V --quiet -x "$here/shaders/sentry_ah.vert" -o "$work/sentry_ah.vert.inc"
	glslangValidator -V --quiet -x "$here/shaders/sentry_ah.frag" -o "$work/sentry_ah.frag.inc"
	build sentry-bn-bc6h -I"$work"
	"$work/sentry-bn-bc6h"
	exit
fi
if [ "${REPRO_CASE:-}" = sentry-cg-mesh ]; then
	[ "$driver" = kosmickrisp ] || { echo "sentry-cg-mesh requires KosmicKrisp" >&2; exit 2; }
	glslangValidator -V --quiet --target-env vulkan1.3 -S mesh -x "$here/shaders/sentry_cg.mesh" -o "$work/sentry_cg.mesh.inc"
	glslangValidator -V --quiet -x "$here/shaders/sentry_ah.frag" -o "$work/sentry_ah.frag.inc"
	build sentry-cg-mesh -I"$work"
	"$work/sentry-cg-mesh"
	exit
fi
if [ "${REPRO_CASE:-}" = sentry-ct-encoders ]; then
	[ "$driver" = kosmickrisp ] || { echo "sentry-ct-encoders requires KosmicKrisp" >&2; exit 2; }
	build sentry-ct-encoders
	"$work/sentry-ct-encoders"
	exit
fi
if [ "${REPRO_CASE:-}" = device-lost ]; then
	[ "$driver" = kosmickrisp ] || { echo "device-lost requires KosmicKrisp" >&2; exit 2; }
	build device_lost
	"$work/device_lost"
	exit
fi
if [ "${REPRO_CASE:-}" = doom-eternal ]; then
	[ "$driver" = kosmickrisp ] || { echo "doom-eternal requires KosmicKrisp" >&2; exit 2; }
	build doom_eternal
	"$work/doom_eternal"
	exit
fi
run_fp16_denorm() {
	spv_path=$work/fp16_denorm.comp.spv
	spirv-as --target-env vulkan1.3 "$here/shaders/fp16_denorm/preserve.comp.spvasm" -o "$spv_path"
	spirv-val --target-env vulkan1.3 "$spv_path"
	build fp16_denorm
	"$work/fp16_denorm" "$spv_path"
}

if [ "${REPRO_CASE:-}" = fp16-denorm ]; then
	[ "$driver" = kosmickrisp ] || { echo "fp16-denorm requires KosmicKrisp" >&2; exit 2; }
	run_fp16_denorm
	exit
fi

run_nan_const() {
	spv_path=$work/nan_const.comp.spv
	f16_spv_path=$work/nan_const_f16.comp.spv
	glslangValidator -V --quiet --target-env vulkan1.3 "$here/shaders/nan_const.comp" -o "$spv_path"
	glslangValidator -V --quiet --target-env vulkan1.3 "$here/shaders/nan_const_f16.comp" -o "$f16_spv_path"
	build nan_const
	"$work/nan_const" "$spv_path" "$f16_spv_path"
}

if [ "${REPRO_CASE:-}" = nan-const ]; then
	[ "$driver" = kosmickrisp ] || { echo "nan-const requires KosmicKrisp" >&2; exit 2; }
	run_nan_const
	exit
fi
if [ "${REPRO_CASE:-}" = sentry-dn-statistics ]; then
	[ "$driver" = kosmickrisp ] || { echo "sentry-dn-statistics requires KosmicKrisp" >&2; exit 2; }
	build sentry_ag
	"$work/sentry_ag" statistics
	exit
fi
if [ "${REPRO_CASE:-}" = sentry-5-copy-range ]; then
	[ "$driver" = moltenvk ] || { echo "sentry-5-copy-range requires MoltenVK" >&2; exit 2; }
	build sentry-5-copy-range
	log=$work/sentry-5-copy-range.log
	"$work/sentry-5-copy-range" > "$log" 2>&1 || { cat "$log"; exit 1; }
	cat "$log"
	grep -q '^\[mvk-copy\] shape vkCmdCopyImageToBuffer: texture MTLPixelFormatRGBA8Uint' "$log" ||
		{ echo "FAIL sentry-5-copy-range: no shape line for the valid copy" >&2; exit 1; }
	grep -q '^\[mvk-copy\] buffer span past the Metal buffer vkCmdCopyImageToBuffer' "$log" ||
		{ echo "FAIL sentry-5-copy-range: the out-of-range copy was not reported" >&2; exit 1; }
	for operand in source destination; do
		grep -q "skipping vkCmdCopyBuffer: missing $operand buffer" "$log" ||
			{ echo "FAIL sentry-5-copy-range: missing $operand not reported" >&2; exit 1; }
	done
	exit
fi
if [ "${REPRO_CASE:-}" = sentry-g-draw-index ]; then
	[ "$driver" = moltenvk ] || { echo "sentry-g-draw-index requires MoltenVK" >&2; exit 2; }
	dir=$work/draw-index-spv
	mkdir -p "$dir"
	for s in sentry-g-draw-index.vert glin.geom f.frag; do
		glslangValidator -V --quiet "$here/shaders/$s" -o "$dir/$s.spv"
	done
	build geometry
	"$work/geometry" "$dir" draw-index
	exit
fi
if [ "${REPRO_CASE:-}" = sentry-e9-cache-msl ]; then
	[ "$driver" = moltenvk ] || { echo "sentry-e9-cache-msl requires MoltenVK" >&2; exit 2; }
	glslangValidator -V --quiet --target-env vulkan1.3 "$here/shaders/sentry_e9.comp" -o "$work/sentry_e9.comp.spv"
	run_sentry_e9 "$work/sentry_e9.comp.spv"
	exit
fi
if [ "${REPRO_CASE:-}" = sentry-ag ]; then
	[ "$driver" = moltenvk ] || { echo "sentry-ag requires MoltenVK" >&2; exit 2; }
	run_sentry_ag
	exit
fi
if [ "${REPRO_CASE:-}" = sentry-87-components ]; then
	[ "$driver" = moltenvk ] || { echo "sentry-87-components requires MoltenVK" >&2; exit 2; }
	exec "$here/sentry-87-components.sh" "$libdir" "$work/sentry-87-components"
fi
if [ "${REPRO_CASE:-}" = queue-residency ]; then
	build queue_residency
	"$work/queue_residency"
	exit
fi

src=$work/gamescope
if [ ! -d "$src/.git" ]; then
	git init -q "$src"
	git -C "$src" remote add origin "$GAMESCOPE_REPO"
fi
if ! git -C "$src" cat-file -e "$GAMESCOPE_COMMIT^{commit}" 2> /dev/null; then
	git -C "$src" fetch -q --depth 1 origin "refs/tags/$GAMESCOPE_TAG:refs/tags/$GAMESCOPE_TAG"
fi
test "$(git -C "$src" rev-parse "$GAMESCOPE_TAG^{commit}")" = "$GAMESCOPE_COMMIT"
git -C "$src" checkout -q -f --detach "$GAMESCOPE_COMMIT"

spv=$work/spv
rm -rf "$spv"
mkdir -p "$spv"
for s in "$src"/src/shaders/cs_*.comp; do
	glslangValidator -V --quiet "$s" -o "$spv/$(basename "$s" .comp).spv"
done

build gamescope_cs
MESA_KK_ASYNC_DRAWS= "$work/gamescope_cs" "$spv"
MESA_KK_ASYNC_DRAWS= "$work/gamescope_cs" "$spv" robust2

gspv=$work/geometry-spv
rm -rf "$gspv"
mkdir -p "$gspv"
for s in "$here"/shaders/*.vert "$here"/shaders/*.tesc "$here"/shaders/*.tese "$here"/shaders/*.geom "$here"/shaders/*.frag; do
	glslangValidator -V --quiet "$s" -o "$gspv/$(basename "$s").spv"
done
for s in "$here"/shaders/*.comp; do
	glslangValidator -V --quiet --target-env vulkan1.3 "$s" -o "$gspv/$(basename "$s").spv"
done
for s in "$here"/shaders/*.spvasm; do
	spirv-as --target-env vulkan1.0 "$s" -o "$gspv/$(basename "$s" .spvasm).spv"
done
build geometry
"$work/geometry" "$gspv"
if [ "$driver" = kosmickrisp ]; then
	run_meta_push "$gspv"
fi

build depth_stencil
"$work/depth_stencil"

build linear_pitch
"$work/linear_pitch"
if [ "$driver" = moltenvk ]; then
	run_sentry_ag
else
	build sentry_ag
	"$work/sentry_ag" statistics
fi

if [ "$driver" = moltenvk ]; then
	build xfb
	"$work/xfb" "$gspv"
fi

build zero_init
"$work/zero_init" "$gspv"

glslangValidator -V --quiet -x "$here/shaders/busy.comp" -o "$work/busy.comp.inc"
build free_after_signal -I"$work"
"$work/free_after_signal"

if [ "$driver" = moltenvk ]; then
	build dedicated_alias
	MallocScribble=1 "$work/dedicated_alias"
fi

build robust_access
"$work/robust_access" "$gspv"

build invalid_usage
"$work/invalid_usage" "$gspv"
if [ "$driver" = kosmickrisp ]; then
	"$work/invalid_usage" "$gspv" attachmentless
fi
if [ "$driver" = moltenvk ]; then
	# Library errors happen before the failed-pipeline logger can run (STEAMAC-6V/87).
	# Keep the complete small source, including helper templates, with unique line numbers.
	msl_log=$work/msl-log.txt
	"$work/invalid_usage" "$gspv" msl-log 2> "$msl_log"
	msl_context=$(grep '^\[mvk-msl\] [0-9][0-9]*: ' "$msl_log" || true)
	if grep -q '^\[mvk-msl\] // Library failure MSL bytes=.*capture=full$' "$msl_log" &&
		grep -q '^\[mvk-msl\] [0-9][0-9]*: #include <metal_stdlib>$' "$msl_log" &&
		grep -q '^\[mvk-msl\] [0-9][0-9]*: template<' "$msl_log" &&
		[ "$(printf '%s\n' "$msl_context" | grep -c 'double')" -eq 2 ] &&
		[ -z "$(printf '%s\n' "$msl_context" | sed 's/: .*//' | sort | uniq -d)" ]; then
		echo "OK complete small failed library source logged, including templates and both error lines"
	else
		echo "FAIL failing library source lacks full replayable diagnostics:"
		cat "$msl_log"
		exit 1
	fi

	build vertex_input
	"$work/vertex_input" "$gspv"
	run_sentry_e9 "$gspv/sentry_e9.comp.spv"
fi

if [ "$driver" = moltenvk ]; then
	# STEAMAC-67 / 3A / X: auxiliary buffer pressure and integer attachment blend validation.
	build pipeline_limits
	MVK_CONFIG_USE_METAL_ARGUMENT_BUFFERS=0 "$work/pipeline_limits" "$gspv" buffers
	"$work/pipeline_limits" "$gspv" blend
	# STEAMAC-83: tessellation+geometry is not implemented; never feed sentinel 255 to Metal.
	tessgeom_log=$work/tessgeom-log.txt
	"$work/pipeline_limits" "$gspv" tessgeom 2> "$tessgeom_log"
	if ! grep -q 'Tessellation pipelines with a geometry shader are not supported' "$tessgeom_log" ||
		grep -q 'buffer(255)\|Shader library compile failed' "$tessgeom_log"; then
		cat "$tessgeom_log"
		echo "FAIL combined tessellation+geometry lacks an explicit unsupported-feature diagnostic"
		exit 1
	fi
	# STEAMAC-8J: sample-rate projected sampling must link on M1 (missing itrproj intrinsic).
	"$work/pipeline_limits" "$gspv" projected
	build spec_ids
	"$work/spec_ids" "$gspv"
	# STEAMAC-76/77: imported optimal volumes still need placement-backed 2D aliases.
	build volume_views
	"$work/volume_views"
	"$work/volume_views" plain
	"$work/pipeline_limits" "$gspv" shared
	compute_log=$work/compute-memory-log.txt
	"$work/pipeline_limits" "$gspv" oversized 2> "$compute_log"
	if grep -q '^\[mvk-msl\] // Compute pipeline diagnostics: entry=main hash=.*shared-memory-limit=32768' "$compute_log" &&
		grep -q '^\[mvk-msl\] // Metal pipeline descriptor:' "$compute_log" &&
		! grep -q '^\[mvk-error\] Compute pipeline diagnostics:' "$compute_log" &&
		grep -q '^\[mvk-msl\] // Pipeline failure MSL stage=.*bytes=.*lines=' "$compute_log" &&
		grep -q 'threadgroup .*11616' "$compute_log"; then
		echo "OK oversized compute failure keeps workgroup, descriptor and MSL in one report stream"
	else
		cat "$compute_log"
		echo "FAIL oversized compute pipeline lacks memory/source diagnostics"
		exit 1
	fi
fi

build device_address
"$work/device_address" "$gspv"

run_tess_components
run_indirect_count

# 25./26./27.: Dragon's Dogma 2's shader gaps and 64-bit image atomics. shaders/dd2_wave/ is
# compiled here because subgroup ops need SPIR-V 1.3 (the generic .vert/.frag loop above targets
# SPIR-V 1.0); shaders/image_atomic64/ needs Vulkan 1.3 for the 64-bit image atomics.
for s in "$here"/shaders/dd2_wave/*.vert "$here"/shaders/dd2_wave/*.frag; do
	glslangValidator -V --quiet --target-env vulkan1.3 "$s" -o "$gspv/$(basename "$s").spv"
done
for s in "$here"/shaders/image_atomic64/*.comp; do
	glslangValidator -V --quiet --target-env vulkan1.3 "$s" -o "$gspv/$(basename "$s").spv"
done
build atomic64
"$work/atomic64" "$gspv"
build wave_vertex
"$work/wave_vertex" "$gspv"
build image_atomic64
"$work/image_atomic64" "$gspv"

build queries
"$work/queries" "$gspv"
if [ "$driver" = kosmickrisp ]; then
	run_split_queries "$gspv"
fi

build sampler_limits
"$work/sampler_limits" "$gspv"

build texel_buffer
"$work/texel_buffer" "$gspv"
if [ "$driver" = moltenvk ]; then
	build texel_limits
	for case_id in captured explicit whole prefix boundary partial game; do
		"$work/texel_limits" "$case_id"
	done
fi

mspv=$work/multi-entry-spv
rm -rf "$mspv"
mkdir -p "$mspv"
for env in vulkan1.0 vulkan1.3; do
	glslangValidator -V --quiet --target-env $env -e vs_main --source-entrypoint main "$here/shaders/multi_entry/vs.vert" -o "$mspv/vs.$env.spv"
	glslangValidator -V --quiet --target-env $env -e fs_main --source-entrypoint main "$here/shaders/multi_entry/fs.frag" -o "$mspv/fs.$env.spv"
	glslangValidator -V --quiet --target-env $env -e cs_main --source-entrypoint main "$here/shaders/multi_entry/cs.comp" -o "$mspv/cs.$env.spv"
	spirv-link --target-env $env "$mspv/vs.$env.spv" "$mspv/fs.$env.spv" "$mspv/cs.$env.spv" -o "$mspv/multi_entry.$env.spv"
done
build multi_entry
"$work/multi_entry" "$mspv"

wspv=$work/wgsize-spv
rm -rf "$wspv"
mkdir -p "$wspv"
for s in "$here"/shaders/wgsize/*.spvasm; do
	spirv-as --target-env vulkan1.3 "$s" -o "$wspv/$(basename "$s" .spvasm).spv"
done
build wgsize
"$work/wgsize" "$wspv"

spirv-as --target-env vulkan1.3 "$here/shaders/heap/dh_loop_header.spvasm" -o "$gspv/dh_loop_header.spv"
build descriptor_heap
"$work/descriptor_heap" "$gspv"

build msl_helpers
"$work/msl_helpers" "$gspv"
if [ "$driver" = moltenvk ]; then
	link_log=$work/link-log.txt
	"$work/msl_helpers" "$gspv" link-log 2> "$link_log"
	if grep -q '^\[mvk-msl\] // vertex entry=main hash=' "$link_log" &&
		grep -q '^\[mvk-msl\] // fragment entry=main hash=' "$link_log" &&
		grep -q '^\[mvk-msl\] // in location=3 component=0 index=0 type=.* width=4 ' "$link_log" &&
		grep -q '^\[mvk-msl\] // Pipeline failure MSL stage=0 .*capture=full' "$link_log" &&
		grep -q '^\[mvk-msl\] // Pipeline failure MSL stage=4 .*capture=full' "$link_log" &&
		grep -q '^\[mvk-msl\] [0-9][0-9]*: .*fullSourceMiddle' "$link_log" &&
		grep -q '^\[mvk-msl\] [0-9][0-9]*: template<typename' "$link_log" &&
		grep -q '^\[mvk-msl\] // Vulkan static blend attachment=0 .*enabled=0 ' "$link_log" &&
		grep -q '^\[mvk-msl\] // Metal pipeline descriptor:' "$link_log"; then
		echo "OK graphics pipeline failure includes interfaces, complete small MSL and Metal descriptor"
	else
		cat "$link_log"
		echo "FAIL graphics pipeline failure lacks stage interfaces"
		exit 1
	fi
	# STEAMAC-AD: retain replayable source at 112824 bytes / 1137 lines and at the
	# inclusive byte/line limits, while keeping oversized diagnostics bounded.
	sh "$here/sentry-ad-capture.sh" "$libdir" "$work/ad-capture" "$inc"
fi

if [ "$driver" = moltenvk ]; then
	# STEAMAC-3W exercises SPIRV-Cross' dynamic sampler wrapper (KK uses its own NIR-to-MSL compiler).
	build texture_helpers
	"$work/texture_helpers" "$gspv"
fi

build frag_output
"$work/frag_output" "$gspv"
if [ "$driver" = moltenvk ]; then
	"$work/frag_output" "$gspv" dual-source
	sh "$here/stage-widths.sh" "$libdir" "$work/stage-widths"
	sh "$here/sentry-87-components.sh" "$libdir" "$work/sentry-87-components"
	sh "$here/sentry-2m-link.sh" "$libdir" "$work/sentry-2m-link"
	sh "$here/sentry-57-shared.sh" "$libdir/libMoltenVK.dylib" - "$inc" "$work/shared-memory"
fi

if [ "$driver" = kosmickrisp ]; then
	build device_lost
	"$work/device_lost"
	build doom_eternal
	"$work/doom_eternal"
	run_fp16_denorm
	run_nan_const
fi

build host_memory
"$work/host_memory"

build shared_image
"$work/shared_image"

# What vkd3d-proton derives for a D3D12 game from this driver, and which of it Metal cannot provide
# (Dragon's Dogma 2 refuses the GPU over a capability named in the game's own dialog).
build d3d12_caps
"$work/d3d12_caps"

if [ "$driver" = kosmickrisp ]; then
	build image_views
	python3 "$here/image-view-diagnostics.py" "$work/image_views"
	build linear_images
	"$work/linear_images"

	# Private cache robustness, not valid Vulkan input. Never let the disk cache
	# or a translated MSL entry hide the damaged precompiled NIR.
	build nir_cache
	for case_id in 0 1 2 3 4 5 6; do
		nir_log=$work/nir-cache-$case_id.log
		MESA_SHADER_CACHE_DISABLE=true "$work/nir_cache" "$gspv/nir_cache.comp.spv" "$case_id" > "$nir_log" 2>&1 ||
			{ cat "$nir_log"; exit 1; }
		expected=1
		[ "$case_id" != 0 ] || expected=0
		actual=$(grep -c 'rejecting cached precompiled NIR' "$nir_log" || true)
		if [ "$actual" != "$expected" ]; then
			cat "$nir_log"
			echo "FAIL nir_cache $case_id: $actual integrity rejection logs, expected $expected"
			exit 1
		fi
		grep '^OK nir_cache' "$nir_log"
	done

	# STEAMAC-74/73: encoder shape diagnostics must not grow with frames, and stay bounded per thread.
	build encoder_shapes
	shapes_log() { MESA_KK_DEBUG=shapes "$work/encoder_shapes" "$1" "$2" > "$work/encoder-shapes-$1-$2.log" 2>&1 ||
		{ cat "$work/encoder-shapes-$1-$2.log"; exit 1; }; grep -c '^kk: encoder render shape=.* cmd=' "$work/encoder-shapes-$1-$2.log" || true; }
	one=$(shapes_log 100 1)
	thirty=$(shapes_log 100 30)
	capped=$(shapes_log 300 2)
	notes=$(grep -c 'not logging new ones' "$work/encoder-shapes-300-2.log" || true)
	if [ "$one" != 100 ] || [ "$thirty" != 100 ] || [ "$capped" != 256 ] || [ "$notes" != 1 ]; then
		echo "FAIL encoder_shapes: render shape lines 1 frame $one, 30 frames $thirty (100 each), 300 shapes $capped (256) with $notes notes (1)"
		exit 1
	fi
	echo "OK encoder_shapes: 100 shapes logged once over 30 frames, 300 shapes capped at 256"

	REPRO_DRIVER=kosmickrisp "$here/metal-diagnostics.sh" "$kk"

	# STEAMAC-5E/5F: block-edge and volume scratch copies with Metal validation.
	build sentry-image-copy
	"$work/sentry-image-copy" compressed
	"$work/sentry-image-copy" color

	# STEAMAC-94: compressed asset upload patterns and completion ordering.
	build sentry-94-uploads
	"$work/sentry-94-uploads"

	# STEAMAC-G: Metal's 256-level parser limit, deep divergent control flow and jumps.
	"$here/sentry-g-brackets.sh" "$kk"

	# STEAMAC-AH: a graphics pipeline without a vertex shader must fail creation.
	glslangValidator -V --quiet -x "$here/shaders/sentry_ah.vert" -o "$work/sentry_ah.vert.inc"
	glslangValidator -V --quiet -x "$here/shaders/sentry_ah.frag" -o "$work/sentry_ah.frag.inc"
	build sentry-ah-no-vertex -I"$work"
	"$work/sentry-ah-no-vertex"

	# KK 0109/0120: the process-wide compile pool and internal commands under compile pressure
	build_compile_pool
	run_pipeline_cache
	run_compile_pool

	# STEAMAC-6H/6G: unused NULL sets and missing descriptor declarations.
	build sentry_descriptors
	for case_id in 0 1 2 3 4; do
		"$work/sentry_descriptors" "$gspv" "$case_id"
	done

	glslangValidator -V --quiet -x "$here/shaders/texture_descriptors.comp" -o "$work/texture_descriptors.comp.inc"
	build texture_descriptors -I"$work"
	"$work/texture_descriptors"

	build sparse
	"$work/sparse" "$gspv"
	"$work/sparse" "$gspv" minmax-log
	run_sparse_streaming
	run_pipeline_memory
	run_projected_samples
	run_shader_lanes
	run_undef_images
	run_generated_commands
	run_cmd_buffer_memory
	run_pipeline_translate
	run_pipeline_async

	# Metal reports a non-resident attachment as a validation warning (not printed by default): log warnings,
	# so the error assert mode fails on it, and fail on any such line it only logged.
	build residency
	residency_log=$work/residency.log
	MTL_DEBUG_LAYER_WARNING_MODE=nslog "$work/residency" > "$residency_log" 2>&1 || { cat "$residency_log"; exit 1; }
	if grep -q 'not added to any residency set' "$residency_log"; then
		cat "$residency_log"
		echo "FAIL residency: $(grep -c 'not added to any residency set' "$residency_log") attachments not in a residency set"
		exit 1
	fi
	grep -e '^OK' -e '^SKIP' "$residency_log"

	# Buffer-backed texture-buffer views share one resident buffer allocation, not one set entry per view.
	build residency_limits
	residency_limits_log=$work/residency-limits.log
	MTL_DEBUG_LAYER_WARNING_MODE=nslog "$work/residency_limits" "$gspv" > "$residency_limits_log" 2>&1 || { cat "$residency_limits_log"; exit 1; }
	if grep -q 'not added to any residency set' "$residency_limits_log"; then
		cat "$residency_limits_log"
		echo "FAIL residency limits: buffer-backed texture views are not resident"
		exit 1
	fi
	grep '^OK' "$residency_limits_log"

	build provoking_last
	"$work/provoking_last" "$gspv"

	build compilers
	"$work/compilers" "$gspv"
fi
