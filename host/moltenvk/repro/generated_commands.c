/* SPDX-License-Identifier: MIT
 * KosmicKrisp VK_EXT_device_generated_commands pixel/buffer regression.
 * Run by run.sh (REPRO_CASE=generated-commands). --bench measures generated draws.
 */
#define _DARWIN_C_SOURCE
#include <vulkan/vulkan.h>
#include <spawn.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define VK(call) do { VkResult r_ = (call); if (r_ != VK_SUCCESS) { \
   fprintf(stderr, "%s:%d: %s: %d\n", __FILE__, __LINE__, #call, (int)r_); \
   exit(1); } } while (0)
#define COUNT(a) (sizeof(a) / sizeof((a)[0]))
#define CHECK(x) do { if (!(x)) { fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #x); exit(1); } } while (0)
#define TOKEN(kind, byte) { .sType = VK_STRUCTURE_TYPE_INDIRECT_COMMANDS_LAYOUT_TOKEN_EXT, \
   .type = VK_INDIRECT_COMMANDS_TOKEN_TYPE_##kind##_EXT, .offset = (byte) }

static VkPhysicalDevice gpu;
static VkDevice dev;
static VkQueue queue;
static VkCommandPool pool;
static VkCommandBuffer main_cb, pre_cb;
static VkPipelineLayout pl;
static VkDescriptorSet set, alternate_set;
static VkImage image;
static VkImageView view, multiview;
static VkDeviceMemory image_memory;
static VkShaderModule vs, vb_vs, fs, gs, tcs, tes, cs;
static VkShaderModule stress_vs, swapped_fs, descriptor_fs, bench_vs, bench_fs;
static VkPhysicalDeviceMemoryProperties memories;
static VkPhysicalDeviceProperties props;
static PFN_vkCreateIndirectCommandsLayoutEXT create_layout;
static PFN_vkDestroyIndirectCommandsLayoutEXT destroy_layout;
static PFN_vkGetGeneratedCommandsMemoryRequirementsEXT get_req;
static PFN_vkCmdPreprocessGeneratedCommandsEXT preprocess;
static PFN_vkCmdExecuteGeneratedCommandsEXT execute;
static PFN_vkCmdBeginConditionalRenderingEXT begin_conditional;
static PFN_vkCmdEndConditionalRenderingEXT end_conditional;
static bool geom, tess;
static const VkShaderStageFlags push_stages =
   VK_SHADER_STAGE_ALL_GRAPHICS | VK_SHADER_STAGE_COMPUTE_BIT;

enum { WIDTH = 64, HEIGHT = 16 };
struct buffer { VkBuffer handle; VkDeviceMemory mem; VkDeviceAddress addr; void *map; };
static struct buffer readback, storage, alternate_storage, ib, vb, counter;

static uint32_t mem_type(uint32_t bits, VkMemoryPropertyFlags flags)
{
   for (uint32_t t = 0; t < memories.memoryTypeCount; t++)
      if ((bits & (1u << t)) && (memories.memoryTypes[t].propertyFlags & flags) == flags)
         return t;
   CHECK(false);
   return 0;
}

static struct buffer make_buffer(VkDeviceSize size, VkBufferUsageFlags2 usage,
                                 uint32_t bits, bool map)
{
   const bool address = (usage & VK_BUFFER_USAGE_2_SHADER_DEVICE_ADDRESS_BIT) != 0;
   VkBufferUsageFlags2CreateInfo use = {
      .sType = VK_STRUCTURE_TYPE_BUFFER_USAGE_FLAGS_2_CREATE_INFO, .usage = usage,
   };
   VkBufferCreateInfo bi = {
      .sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, .pNext = &use, .size = size,
   };
   struct buffer b = {0};
   VK(vkCreateBuffer(dev, &bi, NULL, &b.handle));
   VkMemoryRequirements req;
   vkGetBufferMemoryRequirements(dev, b.handle, &req);
   VkMemoryAllocateFlagsInfo flags = {
      .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_FLAGS_INFO,
      .flags = VK_MEMORY_ALLOCATE_DEVICE_ADDRESS_BIT,
   };
   VkMemoryAllocateInfo ai = {
      .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .pNext = address ? &flags : NULL,
      .allocationSize = req.size, .memoryTypeIndex = mem_type(req.memoryTypeBits & bits,
         map ? VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT : 0),
   };
   VK(vkAllocateMemory(dev, &ai, NULL, &b.mem));
   VK(vkBindBufferMemory(dev, b.handle, b.mem, 0));
   if (map)
      VK(vkMapMemory(dev, b.mem, 0, VK_WHOLE_SIZE, 0, &b.map));
   if (address) {
      VkBufferDeviceAddressInfo addr = { .sType = VK_STRUCTURE_TYPE_BUFFER_DEVICE_ADDRESS_INFO,
                                        .buffer = b.handle };
      b.addr = vkGetBufferDeviceAddress(dev, &addr);
      CHECK(b.addr);
   }
   return b;
}

static void drop_buffer(struct buffer b)
{
   if (b.map) vkUnmapMemory(dev, b.mem);
   vkDestroyBuffer(dev, b.handle, NULL);
   vkFreeMemory(dev, b.mem, NULL);
}

static const char push_glsl[] =
   "layout(push_constant) uniform Push { uint slot; uint r; uint g; uint b; uint a; } p;\n";
static const char vertex_glsl[] =
   "layout(location=0) in vec2 vin;\n"
   "const vec2 v[6] = vec2[6](vec2(-3,-3), vec2(3,-3), vec2(0,3),\n"
   "                          vec2(-3,5), vec2(3,5), vec2(0,11));\n"
   "void main() {\n"
   "#ifdef USE_VB\n"
   "  vec2 pos = vin;\n"
   "#else\n"
   "  vec2 pos = v[gl_VertexIndex % 6];\n"
   "#endif\n"
   "  vec2 pix = vec2(p.slot * 8 + 4, 4) + pos;\n"
   "  gl_Position = vec4(pix / vec2(32,8) - vec2(1), 0, 1);\n"
   "  if (gl_DrawIDARB != 0) gl_Position.x = 2;\n"
   "}\n";
static const char fragment_glsl[] =
   "layout(location=0) out vec4 color;\n"
   "void main() { color = vec4(p.r, p.g, p.b, p.a) / 255.0; }\n";
static const char geometry_glsl[] =
   "layout(triangles) in; layout(triangle_strip, max_vertices=3) out;\n"
   "void main() { for (int i=0; i<3; i++) { gl_Position=gl_in[i].gl_Position; EmitVertex(); } EndPrimitive(); }\n";
static const char control_glsl[] =
   "layout(vertices=3) out;\n"
   "void main() { gl_out[gl_InvocationID].gl_Position = gl_in[gl_InvocationID].gl_Position;\n"
   "  if (gl_InvocationID == 0) { gl_TessLevelInner[0]=1; gl_TessLevelOuter[0]=1;\n"
   "                             gl_TessLevelOuter[1]=1; gl_TessLevelOuter[2]=1; } }\n";
static const char eval_glsl[] =
   "layout(triangles, equal_spacing, ccw) in;\n"
   "void main() { gl_Position = gl_TessCoord.x * gl_in[0].gl_Position +\n"
   "  gl_TessCoord.y * gl_in[1].gl_Position + gl_TessCoord.z * gl_in[2].gl_Position; }\n";
static const char compute_glsl[] =
   "layout(local_size_x=4) in; layout(set=0, binding=0) buffer Out { uint data[]; };\n"
   "void main() { uint id=gl_GlobalInvocationID.x; data[p.slot + id]=p.r + id; }\n";

static const char stress_vertex_glsl[] =
   "const vec2 v[3] = vec2[3](vec2(-3,-3), vec2(3,-3), vec2(0,3));\n"
   "void main() {\n"
   "  bool valid = gl_VertexIndex >= 0 && gl_VertexIndex < 3;\n"
   "  vec2 pix = vec2(p.slot * 8 + 4, 4) + v[clamp(gl_VertexIndex, 0, 2)];\n"
   "  gl_Position = vec4(pix / vec2(32,8) - vec2(1), 0, 1);\n"
   "  if (gl_InstanceIndex != 11 || !valid) gl_Position.x = 2;\n"
   "}\n";
static const char swapped_fragment_glsl[] =
   "layout(location=0) out vec4 color;\n"
   "void main() { color = vec4(p.b, p.g, p.r, p.a) / 255.0; }\n";
static const char descriptor_fragment_glsl[] =
   "layout(location=0) out vec4 color;\n"
   "layout(set=0, binding=0) readonly buffer Out { uint data[]; };\n"
   "void main() { color = unpackUnorm4x8(data[0]); }\n";

#define BENCH_LOADS \
   "#extension GL_EXT_buffer_reference : require\n" \
   "layout(buffer_reference, std430) readonly buffer Value { vec4 value; };\n" \
   "layout(buffer_reference, std430) readonly buffer Node { Value next; };\n" \
   "layout(set=0, binding=0, std430) readonly buffer Table { Node entry[4]; } table;\n" \
   "layout(constant_id=0) const uint salt = 0;\n"
static const char bench_vertex_glsl[] = BENCH_LOADS
   "const vec2 v[3] = vec2[3](vec2(-3,-3), vec2(3,-3), vec2(0,3));\n"
   "void main() {\n"
   "  vec4 a = table.entry[(p.r + salt) & 3].next.value;\n"
   "  vec4 b = table.entry[(p.r + salt + 1) & 3].next.value;\n"
   "  vec2 pix = vec2(4,4) + v[gl_VertexIndex % 3] * (a.xy + b.xy) * 0.5;\n"
   "  gl_Position = vec4(pix / vec2(32,8) - vec2(1), float(salt) * 0.001, 1);\n"
   "}\n";
static const char bench_fragment_glsl[] = BENCH_LOADS
   "layout(location=0) out vec4 color;\n"
   "void main() {\n"
   "  vec4 a = table.entry[(p.r + salt + 2) & 3].next.value;\n"
   "  vec4 b = table.entry[(p.r + salt + 3) & 3].next.value;\n"
   "  color = (a + b) * 0.5;\n"
   "}\n";

static VkShaderModule shader(const char *stage, const char *source, bool vertex_buffer)
{
   const char *dir = getenv("TMPDIR");
   if (!dir) dir = "/tmp";
   char in[4096], out[4096];
   CHECK(snprintf(in, sizeof(in), "%s/kk-dgc.XXXXXX", dir) < (int)sizeof(in));
   int fd = mkstemp(in);
   CHECK(fd >= 0);
   CHECK(snprintf(out, sizeof(out), "%s.spv", in) < (int)sizeof(out));
   FILE *fp = fdopen(fd, "w");
   CHECK(fp);
   fprintf(fp, "#version 460\n#extension GL_ARB_shader_draw_parameters : enable\n%s%s%s",
           vertex_buffer ? "#define USE_VB\n" : "", push_glsl, source);
   CHECK(!fclose(fp));
   char *args[] = { "glslangValidator", "--quiet", "-V", "--target-env", "vulkan1.3",
                    "-S", (char *)stage, "-o", out, in, NULL };
   extern char **environ;
   pid_t child;
   CHECK(!posix_spawnp(&child, args[0], NULL, NULL, args, environ));
   int status;
   CHECK(waitpid(child, &status, 0) == child);
   unlink(in);
   CHECK(WIFEXITED(status) && WEXITSTATUS(status) == 0);
   fp = fopen(out, "rb");
   CHECK(fp);
   CHECK(!fseek(fp, 0, SEEK_END));
   long size = ftell(fp);
   CHECK(size > 0);
   rewind(fp);
   uint32_t *code = malloc((size_t)size);
   CHECK(code && fread(code, 1, (size_t)size, fp) == (size_t)size);
   fclose(fp);
   unlink(out);
   VkShaderModuleCreateInfo si = { .sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO,
                                  .codeSize = (size_t)size, .pCode = code };
   VkShaderModule module;
   VK(vkCreateShaderModule(dev, &si, NULL, &module));
   free(code);
   return module;
}

static VkPipelineShaderStageCreateInfo stage(VkShaderStageFlagBits bit, VkShaderModule mod)
{
   return (VkPipelineShaderStageCreateInfo) { .sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
                                            .stage = bit, .module = mod, .pName = "main" };
}

struct config {
   const char *name;
   bool indexed, seq, vertex_token, index_token, pre, with_gs, with_tess, cond;
   VkPrimitiveTopology topology;
   uint32_t max, count;
   bool count_buffer, bench, gpu_count, oob, vulkan_index, multiview, stress, swapped, dynamic_raster;
   bool descriptor;
   uint32_t executes, specialization;
};

struct timing { double cpu_ns, gpu_ns; };

static VkPipeline gfx_pipeline(struct config c)
{
   VkPipelineShaderStageCreateInfo shaders[5] = {
      stage(VK_SHADER_STAGE_VERTEX_BIT, c.bench ? bench_vs :
            c.stress ? stress_vs : c.vertex_token ? vb_vs : vs),
      stage(VK_SHADER_STAGE_FRAGMENT_BIT, c.bench ? bench_fs :
            c.swapped ? swapped_fs : c.descriptor ? descriptor_fs : fs),
   };
   const VkSpecializationMapEntry entry = { .size = sizeof(c.specialization) };
   const VkSpecializationInfo spec = {
      .mapEntryCount = 1, .pMapEntries = &entry, .dataSize = sizeof(c.specialization),
      .pData = &c.specialization,
   };
   if (c.bench) shaders[0].pSpecializationInfo = shaders[1].pSpecializationInfo = &spec;
   uint32_t n = 2;
   if (c.with_gs) shaders[n++] = stage(VK_SHADER_STAGE_GEOMETRY_BIT, gs);
   if (c.with_tess) {
      shaders[n++] = stage(VK_SHADER_STAGE_TESSELLATION_CONTROL_BIT, tcs);
      shaders[n++] = stage(VK_SHADER_STAGE_TESSELLATION_EVALUATION_BIT, tes);
   }
   VkVertexInputBindingDescription binding = { .stride = 8 };
   VkVertexInputAttributeDescription attrib = { .format = VK_FORMAT_R32G32_SFLOAT };
   VkPipelineVertexInputStateCreateInfo vi = {
      .sType = VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO,
      .vertexBindingDescriptionCount = c.vertex_token, .pVertexBindingDescriptions = &binding,
      .vertexAttributeDescriptionCount = c.vertex_token, .pVertexAttributeDescriptions = &attrib,
   };
   VkPipelineInputAssemblyStateCreateInfo ia = {
      .sType = VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO, .topology = c.topology,
      .primitiveRestartEnable = c.topology == VK_PRIMITIVE_TOPOLOGY_TRIANGLE_STRIP,
   };
   VkPipelineTessellationStateCreateInfo ts = {
      .sType = VK_STRUCTURE_TYPE_PIPELINE_TESSELLATION_STATE_CREATE_INFO, .patchControlPoints = 3,
   };
   VkRect2D rect = { .extent = { WIDTH, HEIGHT } };
   VkViewport vp = { .width = WIDTH, .height = HEIGHT, .maxDepth = 1 };
   VkPipelineViewportStateCreateInfo vp_state = {
      .sType = VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO,
      .viewportCount = 1, .pViewports = &vp, .scissorCount = 1, .pScissors = &rect,
   };
   VkPipelineRasterizationStateCreateInfo rs = {
      .sType = VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO, .lineWidth = 1,
   };
   VkPipelineMultisampleStateCreateInfo ms = {
      .sType = VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO, .rasterizationSamples = 1,
   };
   VkPipelineColorBlendAttachmentState color = {
      .colorWriteMask = 15, .blendEnable = c.stress,
      .srcColorBlendFactor = c.dynamic_raster ? VK_BLEND_FACTOR_CONSTANT_COLOR : VK_BLEND_FACTOR_SRC_ALPHA,
      .dstColorBlendFactor = c.dynamic_raster ? VK_BLEND_FACTOR_ONE_MINUS_CONSTANT_COLOR : VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA,
      .srcAlphaBlendFactor = VK_BLEND_FACTOR_ONE,
      .dstAlphaBlendFactor = VK_BLEND_FACTOR_ZERO,
   };
   VkPipelineColorBlendStateCreateInfo cb = {
      .sType = VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO,
      .attachmentCount = 1, .pAttachments = &color,
   };
   VkDynamicState dyn[4];
   uint32_t ndyn = 0;
   if (c.vertex_token)
      dyn[ndyn++] = VK_DYNAMIC_STATE_VERTEX_INPUT_BINDING_STRIDE;
   if (c.dynamic_raster) {
      dyn[ndyn++] = VK_DYNAMIC_STATE_VIEWPORT;
      dyn[ndyn++] = VK_DYNAMIC_STATE_SCISSOR;
      dyn[ndyn++] = VK_DYNAMIC_STATE_BLEND_CONSTANTS;
   }
   VkPipelineDynamicStateCreateInfo dynamic = {
      .sType = VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO,
      .dynamicStateCount = ndyn, .pDynamicStates = dyn,
   };
   VkFormat format = VK_FORMAT_R8G8B8A8_UNORM;
   VkPipelineRenderingCreateInfo ri = {
      .sType = VK_STRUCTURE_TYPE_PIPELINE_RENDERING_CREATE_INFO,
      .viewMask = c.multiview ? 3 : 0,
      .colorAttachmentCount = 1, .pColorAttachmentFormats = &format,
   };
   VkGraphicsPipelineCreateInfo ci = {
      .sType = VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO,
      .pNext = &ri, .stageCount = n, .pStages = shaders,
      .pVertexInputState = &vi, .pInputAssemblyState = &ia, .pTessellationState = c.with_tess ? &ts : NULL,
      .pViewportState = &vp_state, .pRasterizationState = &rs, .pMultisampleState = &ms,
      .pColorBlendState = &cb, .pDynamicState = ndyn ? &dynamic : NULL, .layout = pl,
   };
   VkPipeline pipeline;
   VK(vkCreateGraphicsPipelines(dev, VK_NULL_HANDLE, 1, &ci, NULL, &pipeline));
   return pipeline;
}

struct generated {
   VkGeneratedCommandsPipelineInfoEXT pipeline;
   VkGeneratedCommandsInfoEXT info;
   struct buffer input, scratch;
   VkDeviceSize scratch_stride;
};

static struct generated make_generated(VkPipeline pipeline, VkShaderStageFlags stages,
                                      struct config c, uint32_t stride,
                                      uint32_t ntokens, const VkIndirectCommandsLayoutTokenEXT *tokens)
{
   VkIndirectCommandsLayoutCreateInfoEXT li = {
      .sType = VK_STRUCTURE_TYPE_INDIRECT_COMMANDS_LAYOUT_CREATE_INFO_EXT,
      .flags = c.pre ? VK_INDIRECT_COMMANDS_LAYOUT_USAGE_EXPLICIT_PREPROCESS_BIT_EXT : 0,
      .shaderStages = stages, .indirectStride = stride, .pipelineLayout = pl,
      .tokenCount = ntokens, .pTokens = tokens,
   };
   VkIndirectCommandsLayoutEXT layout;
   VK(create_layout(dev, &li, NULL, &layout));
   struct generated g = {
      .pipeline = { .sType = VK_STRUCTURE_TYPE_GENERATED_COMMANDS_PIPELINE_INFO_EXT, .pipeline = pipeline },
   };
   VkGeneratedCommandsMemoryRequirementsInfoEXT qi = {
      .sType = VK_STRUCTURE_TYPE_GENERATED_COMMANDS_MEMORY_REQUIREMENTS_INFO_EXT,
      .pNext = &g.pipeline, .indirectCommandsLayout = layout, .maxSequenceCount = c.max,
   };
   VkMemoryRequirements2 req = { .sType = VK_STRUCTURE_TYPE_MEMORY_REQUIREMENTS_2 };
   get_req(dev, &qi, &req);
   VkMemoryRequirements r = req.memoryRequirements;
   CHECK(r.size && r.alignment && r.memoryTypeBits);
   g.input = make_buffer((uint64_t)c.max * stride + 4,
                         VK_BUFFER_USAGE_2_INDIRECT_BUFFER_BIT | VK_BUFFER_USAGE_2_SHADER_DEVICE_ADDRESS_BIT,
                         UINT32_MAX, true);
   g.scratch_stride = (r.size + r.alignment - 1) & ~(r.alignment - 1);
   g.scratch = make_buffer(g.scratch_stride * (c.executes ? c.executes : 1),
                           VK_BUFFER_USAGE_2_PREPROCESS_BUFFER_BIT_EXT | VK_BUFFER_USAGE_2_SHADER_DEVICE_ADDRESS_BIT,
                           r.memoryTypeBits, false);
   CHECK(g.scratch.addr % r.alignment == 0);
   g.info = (VkGeneratedCommandsInfoEXT) {
      .sType = VK_STRUCTURE_TYPE_GENERATED_COMMANDS_INFO_EXT, .shaderStages = stages,
      .indirectCommandsLayout = layout, .indirectAddress = g.input.addr + 4,
      .indirectAddressSize = (uint64_t)c.max * stride, .preprocessAddress = g.scratch.addr,
      .preprocessSize = r.size, .maxSequenceCount = c.max,
      .sequenceCountAddress = c.count_buffer ? counter.addr : 0,
   };
   *(uint32_t *)counter.map = c.gpu_count ? 0 : c.count;
   return g;
}

static void drop_generated(struct generated g)
{
   drop_buffer(g.scratch);
   drop_buffer(g.input);
   destroy_layout(dev, g.info.indirectCommandsLayout, NULL);
}

static void begin(VkCommandBuffer cmd)
{
   VkCommandBufferBeginInfo info = { .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
                                    .flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT };
   VK(vkResetCommandBuffer(cmd, 0));
   VK(vkBeginCommandBuffer(cmd, &info));
}

static void barrier(VkPipelineStageFlags2 src, VkAccessFlags2 src_access,
                    VkPipelineStageFlags2 dst, VkAccessFlags2 dst_access)
{
   VkMemoryBarrier2 m = { .sType = VK_STRUCTURE_TYPE_MEMORY_BARRIER_2,
      .srcStageMask = src, .srcAccessMask = src_access, .dstStageMask = dst, .dstAccessMask = dst_access };
   VkDependencyInfo d = { .sType = VK_STRUCTURE_TYPE_DEPENDENCY_INFO, .memoryBarrierCount = 1, .pMemoryBarriers = &m };
   vkCmdPipelineBarrier2(main_cb, &d);
}

static void sync_preprocess(void)
{
   barrier(VK_PIPELINE_STAGE_2_COMMAND_PREPROCESS_BIT_EXT, VK_ACCESS_2_COMMAND_PREPROCESS_WRITE_BIT_EXT,
           VK_PIPELINE_STAGE_2_DRAW_INDIRECT_BIT, VK_ACCESS_2_INDIRECT_COMMAND_READ_BIT);
}

static void explicit_preprocess(const VkGeneratedCommandsInfoEXT *info)
{
   begin(pre_cb);
   preprocess(pre_cb, info, main_cb);
   VK(vkEndCommandBuffer(pre_cb));
}

static void submit_recorded(bool pre, bool wait)
{
   const VkCommandBuffer cmds[] = { pre_cb, main_cb };
   VkSubmitInfo info = { .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO,
                        .commandBufferCount = pre ? 2 : 1,
                        .pCommandBuffers = pre ? cmds : cmds + 1 };
   VK(vkQueueSubmit(queue, 1, &info, VK_NULL_HANDLE));
   if (wait) VK(vkQueueWaitIdle(queue));
}

static void submit(bool pre)
{
   VK(vkEndCommandBuffer(main_cb));
   submit_recorded(pre, true);
}

static void transition(VkImageLayout old, VkImageLayout next,
                       VkPipelineStageFlags2 src, VkAccessFlags2 sa,
                       VkPipelineStageFlags2 dst, VkAccessFlags2 da,
                       uint32_t layers)
{
   VkImageMemoryBarrier2 b = { .sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER_2,
      .srcStageMask = src, .srcAccessMask = sa, .dstStageMask = dst, .dstAccessMask = da,
      .oldLayout = old, .newLayout = next, .srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
      .dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED, .image = image,
      .subresourceRange = { .aspectMask = VK_IMAGE_ASPECT_COLOR_BIT, .levelCount = 1, .layerCount = layers } };
   VkDependencyInfo d = { .sType = VK_STRUCTURE_TYPE_DEPENDENCY_INFO, .imageMemoryBarrierCount = 1, .pImageMemoryBarriers = &b };
   vkCmdPipelineBarrier2(main_cb, &d);
}

static void begin_color_rendering(bool mv, VkRenderingFlags flags)
{
   VkRenderingAttachmentInfo a = { .sType = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO,
      .imageView = mv ? multiview : view, .imageLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
      .loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR, .storeOp = VK_ATTACHMENT_STORE_OP_STORE };
   VkRenderingInfo r = { .sType = VK_STRUCTURE_TYPE_RENDERING_INFO,
      .flags = flags, .renderArea.extent = { WIDTH, HEIGHT }, .layerCount = 1, .viewMask = mv ? 3 : 0,
      .colorAttachmentCount = 1, .pColorAttachments = &a };
   vkCmdBeginRendering(main_cb, &r);
}

static void start_rendering_flags(bool mv, VkRenderingFlags flags)
{
   transition(VK_IMAGE_LAYOUT_UNDEFINED, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
              VK_PIPELINE_STAGE_2_NONE, 0, VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT,
              VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT, mv ? 2 : 1);
   begin_color_rendering(mv, flags);
}

static void start_rendering(bool mv)
{
   start_rendering_flags(mv, 0);
}

static void copy_pixels(uint32_t layers)
{
   transition(VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
              VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT, VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT,
              VK_PIPELINE_STAGE_2_COPY_BIT, VK_ACCESS_2_TRANSFER_READ_BIT, layers);
   VkBufferImageCopy copy = { .imageSubresource = { .aspectMask = VK_IMAGE_ASPECT_COLOR_BIT, .layerCount = layers },
                              .imageExtent = { WIDTH, HEIGHT, 1 } };
   vkCmdCopyImageToBuffer(main_cb, image, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, readback.handle, 1, &copy);
   barrier(VK_PIPELINE_STAGE_2_COPY_BIT, VK_ACCESS_2_TRANSFER_WRITE_BIT,
           VK_PIPELINE_STAGE_2_HOST_BIT, VK_ACCESS_2_HOST_READ_BIT);
}

static void check_pixel(const char *name, uint32_t layer, uint32_t slot, uint32_t row, uint32_t expected)
{
   const uint32_t *pixels = readback.map;
   uint32_t got = pixels[(layer * HEIGHT + row) * WIDTH + slot * 8 + 4];
   if (got != expected) {
      fprintf(stderr, "%s: pixel (%u,%u,L%u): %08x, expected %08x\n", name, slot * 8 + 4, row, layer, got, expected);
      exit(1);
   }
}

static double now_ns(void)
{
   return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

static void conditional(bool enabled)
{
   ((uint32_t *)counter.map)[1] = enabled;
   VkConditionalRenderingBeginInfoEXT cond = {
      .sType = VK_STRUCTURE_TYPE_CONDITIONAL_RENDERING_BEGIN_INFO_EXT,
      .buffer = counter.handle, .offset = 4,
   };
   begin_conditional(main_cb, &cond);
}

static void run_gfx(struct config c)
{
   VkPipeline pipeline = gfx_pipeline(c);
   VkShaderStageFlags stages = VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT;
   if (c.with_gs) stages |= VK_SHADER_STAGE_GEOMETRY_BIT;
   if (c.with_tess) stages |= VK_SHADER_STAGE_TESSELLATION_CONTROL_BIT | VK_SHADER_STAGE_TESSELLATION_EVALUATION_BIT;
   VkIndirectCommandsLayoutTokenEXT tokens[5];
   uint32_t offset = 0, n = 0;
   const VkIndirectCommandsVertexBufferTokenEXT vertex = { .vertexBindingUnit = 0 };
   const VkIndirectCommandsIndexBufferTokenEXT index = {
      .mode = c.vulkan_index ? VK_INDIRECT_COMMANDS_INPUT_MODE_VULKAN_INDEX_BUFFER_EXT :
                              VK_INDIRECT_COMMANDS_INPUT_MODE_DXGI_INDEX_BUFFER_EXT,
   };
   if (c.vertex_token) {
      tokens[n] = (VkIndirectCommandsLayoutTokenEXT) TOKEN(VERTEX_BUFFER, offset);
      tokens[n++].data.pVertexBuffer = &vertex;
      offset += 16;
   }
   if (c.index_token) {
      tokens[n] = (VkIndirectCommandsLayoutTokenEXT) TOKEN(INDEX_BUFFER, offset);
      tokens[n++].data.pIndexBuffer = &index;
      offset += 16;
   }
   const VkIndirectCommandsPushConstantTokenEXT seq = { .updateRange = { .size = 4 } };
   if (c.seq) {
      tokens[n] = (VkIndirectCommandsLayoutTokenEXT) TOKEN(SEQUENCE_INDEX, offset);
      tokens[n++].data.pPushConstant = &seq;
   }
   const VkIndirectCommandsPushConstantTokenEXT push = {
      .updateRange = { .offset = c.seq ? 4 : 0, .size = c.seq ? 16 : 20 },
   };
   tokens[n] = (VkIndirectCommandsLayoutTokenEXT) TOKEN(PUSH_CONSTANT, offset);
   tokens[n++].data.pPushConstant = &push;
   offset += push.updateRange.size;
   tokens[n++] = c.indexed ? (VkIndirectCommandsLayoutTokenEXT) TOKEN(DRAW_INDEXED, offset) :
                            (VkIndirectCommandsLayoutTokenEXT) TOKEN(DRAW, offset);
   const uint32_t stride = offset + (c.indexed ? 20 : 16) + 12;
   struct generated g = make_generated(pipeline, stages, c, stride, n, tokens);
   g.info.pNext = &g.pipeline;
   const bool restart = c.topology == VK_PRIMITIVE_TOPOLOGY_TRIANGLE_STRIP;
   for (uint32_t i = 0; i < c.max; i++) {
      uint8_t *p = (uint8_t *)g.input.map + 4 + i * stride;
      if (c.vertex_token) {
         uint64_t addr = vb.addr + (i % 2 ? 80 : 4);
         uint32_t binding[] = { (uint32_t)addr, (uint32_t)(addr >> 32), 48, i % 2 ? 20 : 16 };
         memcpy(p, binding, sizeof(binding));
         p += sizeof(binding);
      }
      if (c.index_token) {
         uint64_t addr = ib.addr + (c.oob ? 6 : i % 2 ? 32 : 4);
         uint32_t format = c.vulkan_index ? (i % 2 ? VK_INDEX_TYPE_UINT32 : VK_INDEX_TYPE_UINT16) :
                                            (i % 2 ? 42 : 57);
         uint32_t binding[] = {
            (uint32_t)addr, (uint32_t)(addr >> 32), c.oob ? 4 : i % 2 ? 28 : 14, format,
         };
         memcpy(p, binding, sizeof(binding));
         p += sizeof(binding);
      }
      uint32_t pc[] = { i, 29u + i, 47, 134, 255 };
      memcpy(p, pc + c.seq, push.updateRange.size);
      p += push.updateRange.size;
      if (c.indexed) {
         VkDrawIndexedIndirectCommand draw = { .indexCount = restart ? 7 : 3, .instanceCount = 1 };
         memcpy(p, &draw, sizeof(draw));
      } else {
         VkDrawIndirectCommand draw = { .vertexCount = 3, .instanceCount = 1 };
         memcpy(p, &draw, sizeof(draw));
      }
   }

   begin(main_cb);
   if (c.pre) sync_preprocess();
   if (c.gpu_count) {
      vkCmdUpdateBuffer(main_cb, counter.handle, 0, sizeof(c.count), &c.count);
      barrier(VK_PIPELINE_STAGE_2_COPY_BIT, VK_ACCESS_2_TRANSFER_WRITE_BIT,
              VK_PIPELINE_STAGE_2_DRAW_INDIRECT_BIT, VK_ACCESS_2_INDIRECT_COMMAND_READ_BIT);
   }
   start_rendering(c.multiview);
   vkCmdBindPipeline(main_cb, VK_PIPELINE_BIND_POINT_GRAPHICS, pipeline);
   vkCmdBindIndexBuffer(main_cb, ib.handle, c.index_token ? 64 : 4, VK_INDEX_TYPE_UINT16);
   const uint32_t base[] = { 7, 23, 228, 15, 255 };
   vkCmdPushConstants(main_cb, pl, push_stages, 0, sizeof(base), base);
   if (c.vertex_token) {
      const VkDeviceSize off = 0, size = 8, vb_stride = 0;
      vkCmdBindVertexBuffers2(main_cb, 0, 1, &vb.handle, &off, &size, &vb_stride);
   }
   if (c.pre) explicit_preprocess(&g.info);
   if (c.cond) conditional(false);
   execute(main_cb, c.pre, &g.info);
   if (c.cond) end_conditional(main_cb);

   /* Affected state is poisoned by Vulkan, so set it again; retain the
    * bound pipeline and other graphics state for this direct draw. */
   vkCmdPushConstants(main_cb, pl, push_stages, 0, sizeof(base), base);
   if (c.vertex_token) {
      const VkDeviceSize off = 4, size = 48, vb_stride = 16;
      vkCmdBindVertexBuffers2(main_cb, 0, 1, &vb.handle, &off, &size, &vb_stride);
   }
   if (c.index_token)
      vkCmdBindIndexBuffer(main_cb, ib.handle, 4, VK_INDEX_TYPE_UINT16);
   if (c.indexed) vkCmdDrawIndexed(main_cb, 3, 1, 0, 0, 0);
   else vkCmdDraw(main_cb, 3, 1, 0, 0);
   vkCmdEndRendering(main_cb);
   const uint32_t layers = c.multiview ? 2 : 1;
   copy_pixels(layers);
   submit(c.pre);

   const uint32_t active = c.cond ? 0 : c.count_buffer ? c.count : c.max;
   for (uint32_t layer = 0; layer < layers; layer++) {
      for (uint32_t i = 0; i < c.max; i++) {
         uint32_t expected = i < active ? 0xff862f1du + i : 0;
         check_pixel(c.name, layer, i, 4, expected);
         check_pixel(c.name, layer, i, 12, restart ? expected : 0);
         check_pixel(c.name, layer, i, 8, 0);
      }
      check_pixel(c.name, layer, 7, 4, 0xff0fe417);
   }
   printf("PASS %s\n", c.name);
   drop_generated(g);
   vkDestroyPipeline(dev, pipeline, NULL);
}

static int compare_double(const void *pa, const void *pb)
{
   const double a = *(const double *)pa, b = *(const double *)pb;
   return (a > b) - (a < b);
}

struct indexed_sequence {
   uint32_t push[5];
   VkDrawIndexedIndirectCommand draw;
};

static struct generated indexed_generated(VkPipeline pipeline, struct config c)
{
   const VkIndirectCommandsPushConstantTokenEXT push = { .updateRange = { .size = 20 } };
   VkIndirectCommandsLayoutTokenEXT tokens[] = {
      TOKEN(PUSH_CONSTANT, 0), TOKEN(DRAW_INDEXED, offsetof(struct indexed_sequence, draw)),
   };
   tokens[0].data.pPushConstant = &push;
   return make_generated(pipeline, VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT,
                         c, sizeof(struct indexed_sequence), COUNT(tokens), tokens);
}

static struct indexed_sequence *sequence(struct generated *g, uint32_t i)
{
   return (struct indexed_sequence *)((uint8_t *)g->input.map + 4) + i;
}

static void record_gpu_count(uint32_t value)
{
   begin(pre_cb);
   vkCmdFillBuffer(pre_cb, counter.handle, 0, 4, value);
   VkMemoryBarrier2 m = { .sType = VK_STRUCTURE_TYPE_MEMORY_BARRIER_2,
      .srcStageMask = VK_PIPELINE_STAGE_2_CLEAR_BIT, .srcAccessMask = VK_ACCESS_2_TRANSFER_WRITE_BIT,
      .dstStageMask = VK_PIPELINE_STAGE_2_DRAW_INDIRECT_BIT,
      .dstAccessMask = VK_ACCESS_2_INDIRECT_COMMAND_READ_BIT };
   VkDependencyInfo d = { .sType = VK_STRUCTURE_TYPE_DEPENDENCY_INFO,
                          .memoryBarrierCount = 1, .pMemoryBarriers = &m };
   vkCmdPipelineBarrier2(pre_cb, &d);
   VK(vkEndCommandBuffer(pre_cb));
}

static void run_replay(void)
{
   const struct config c = { .max = 50, .executes = 24, .count_buffer = true, .stress = true,
      .topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST };
   struct config swapped = c;
   swapped.swapped = true;
   VkPipeline pipeline[] = { gfx_pipeline(c), gfx_pipeline(swapped) };
   struct generated g[] = { indexed_generated(pipeline[0], c), indexed_generated(pipeline[1], c) };
   struct buffer second = make_buffer(16, VK_BUFFER_USAGE_2_INDEX_BUFFER_BIT, UINT32_MAX, true);
   struct buffer first = make_buffer(16, VK_BUFFER_USAGE_2_INDEX_BUFFER_BIT, UINT32_MAX, true);
   const uint16_t a[] = { 4, 4, 4, 5, 6, 4, 4, 4 };
   const uint16_t b[] = { 1, 1, 2, 3, 1, 1, 1, 1 };
   memcpy(first.map, a, sizeof(a));
   memcpy(second.map, b, sizeof(b));
   ((uint32_t *)counter.map)[1] = 0;
   for (uint32_t p = 0; p < COUNT(g); p++) {
      g[p].info.pNext = &g[p].pipeline;
      for (uint32_t i = 0; i < c.max; i++) {
         *sequence(&g[p], i) = (struct indexed_sequence){
            .push = { p, i == 0 ? 255 : 0, i >= 2 ? 255 : 0, i == 1 ? 255 : 0, 128 },
            .draw = { .indexCount = 3, .instanceCount = 1, .firstIndex = 2,
                      .vertexOffset = p ? -1 : -4, .firstInstance = 11 },
         };
      }
   }

   const VkFormat format = VK_FORMAT_R8G8B8A8_UNORM;
   VkCommandBufferInheritanceRenderingInfo rendering = {
      .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_INHERITANCE_RENDERING_INFO,
      .flags = VK_RENDERING_CONTENTS_SECONDARY_COMMAND_BUFFERS_BIT,
      .colorAttachmentCount = 1, .pColorAttachmentFormats = &format,
      .rasterizationSamples = VK_SAMPLE_COUNT_1_BIT };
   VkCommandBufferInheritanceInfo inheritance = {
      .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_INHERITANCE_INFO, .pNext = &rendering };
   VkCommandBufferBeginInfo begin_secondary = {
      .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO, .pInheritanceInfo = &inheritance,
      .flags = VK_COMMAND_BUFFER_USAGE_RENDER_PASS_CONTINUE_BIT |
               VK_COMMAND_BUFFER_USAGE_SIMULTANEOUS_USE_BIT };
   VkCommandBufferAllocateInfo alloc = { .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
      .commandPool = pool, .level = VK_COMMAND_BUFFER_LEVEL_SECONDARY, .commandBufferCount = 1 };
   VkCommandBuffer secondary;
   VK(vkAllocateCommandBuffers(dev, &alloc, &secondary));
   VK(vkBeginCommandBuffer(secondary, &begin_secondary));
   for (uint32_t i = 0; i < c.executes; i++) {
      const uint32_t p = i >= c.executes / 2;
      if (i == 0 || i == c.executes / 2) {
         vkCmdBindPipeline(secondary, VK_PIPELINE_BIND_POINT_GRAPHICS, pipeline[p]);
         vkCmdBindIndexBuffer(secondary, p ? second.handle : first.handle, 0, VK_INDEX_TYPE_UINT16);
      }
      g[p].info.preprocessAddress = g[p].scratch.addr + i * g[p].scratch_stride;
      const bool counted = i == 0 || i == 7 || i == c.executes - 1;
      g[p].info.sequenceCountAddress = counter.addr + (counted ? 0 : 4);
      execute(secondary, false, &g[p].info);
   }
   VK(vkEndCommandBuffer(secondary));

   VkCommandBufferBeginInfo begin_replay = { .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
      .flags = VK_COMMAND_BUFFER_USAGE_SIMULTANEOUS_USE_BIT };
   VK(vkResetCommandBuffer(main_cb, 0));
   VK(vkBeginCommandBuffer(main_cb, &begin_replay));
   /* The second submission shares the image and preprocess buffers. */
   const VkAccessFlags2 rw = VK_ACCESS_2_MEMORY_READ_BIT | VK_ACCESS_2_MEMORY_WRITE_BIT;
   barrier(VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT, rw, VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT, rw);
   start_rendering_flags(false, VK_RENDERING_CONTENTS_SECONDARY_COMMAND_BUFFERS_BIT);
   vkCmdExecuteCommands(main_cb, 1, &secondary);
   vkCmdEndRendering(main_cb);
   copy_pixels(1);
   VK(vkEndCommandBuffer(main_cb));
   const uint32_t draws[] = { 2, 0, 1, 2 };
   const uint32_t normal[] = { 0, 0x800000c0, 0x80a00050 };
   const uint32_t swapped_pixels[] = { 0, 0x80800000, 0x80400080 };
   for (uint32_t i = 0; i < COUNT(draws); i++) {
      record_gpu_count(draws[i]);
      submit_recorded(true, false);
      if (i == 0)
         submit_recorded(false, false);
      VK(vkQueueWaitIdle(queue));
      check_pixel("secondary replay", 0, 0, 4, normal[draws[i]]);
      check_pixel("secondary replay", 0, 1, 4, swapped_pixels[draws[i]]);
   }
   printf("PASS chunk boundary, pipeline and index rebind, signed offsets, blend order and simultaneous secondary replay\n");
   VK(vkResetCommandBuffer(main_cb, 0));
   vkFreeCommandBuffers(dev, pool, 1, &secondary);
   drop_buffer(second);
   drop_buffer(first);
   for (uint32_t p = 0; p < COUNT(g); p++) {
      drop_generated(g[p]);
      vkDestroyPipeline(dev, pipeline[p], NULL);
   }
}

static void run_root_changes(void)
{
   const struct config c = { .max = 1, .executes = 2, .descriptor = true,
      .topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST };
   VkPipeline pipeline = gfx_pipeline(c);
   const VkIndirectCommandsLayoutTokenEXT token = TOKEN(DRAW, 0);
   struct generated g = make_generated(pipeline, VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT,
                                        c, sizeof(VkDrawIndirectCommand), 1, &token);
   g.info.pNext = &g.pipeline;
   const VkDrawIndirectCommand draw = { .vertexCount = 3, .instanceCount = 1 };
   memcpy((uint8_t *)g.input.map + 4, &draw, sizeof(draw));

   begin(main_cb);
   start_rendering(false);
   vkCmdBindPipeline(main_cb, VK_PIPELINE_BIND_POINT_GRAPHICS, pipeline);
   *(uint32_t *)storage.map = 0xff0000ff;
   *(uint32_t *)alternate_storage.map = 0xff00ff00;
   const uint32_t first[] = {0, 255, 0, 0, 255}, second[] = {1, 0, 255, 0, 255};
   vkCmdBindDescriptorSets(main_cb, VK_PIPELINE_BIND_POINT_GRAPHICS, pl, 0, 1, &set, 0, NULL);
   vkCmdPushConstants(main_cb, pl, push_stages, 0, sizeof(first), first);
   execute(main_cb, false, &g.info);
   vkCmdBindDescriptorSets(main_cb, VK_PIPELINE_BIND_POINT_GRAPHICS, pl, 0, 1, &alternate_set, 0, NULL);
   vkCmdPushConstants(main_cb, pl, push_stages, 0, sizeof(second), second);
   g.info.preprocessAddress += g.scratch_stride;
   execute(main_cb, false, &g.info);
   vkCmdEndRendering(main_cb);
   copy_pixels(1);
   submit(false);
   check_pixel("root changes", 0, 0, 4, 0xff0000ff);
   check_pixel("root changes", 0, 1, 4, 0xff00ff00);
   printf("PASS batched descriptor roots\n");
   drop_generated(g);
   vkDestroyPipeline(dev, pipeline, NULL);
}

static void run_order_and_state(void)
{
   const struct config c = { .max = 1, .executes = 4, .stress = true, .dynamic_raster = true,
      .topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST };
   VkPipeline pipeline = gfx_pipeline(c);
   const VkIndirectCommandsLayoutTokenEXT token = TOKEN(DRAW_INDEXED, 0);
   struct generated g = make_generated(pipeline, VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT,
                                        c, sizeof(VkDrawIndexedIndirectCommand), 1, &token);
   g.info.pNext = &g.pipeline;
   const VkDrawIndexedIndirectCommand draw = { .indexCount = 3, .instanceCount = 1, .firstInstance = 11 };
   memcpy((uint8_t *)g.input.map + 4, &draw, sizeof(draw));
   VkQueryPool queries;
   VkQueryPoolCreateInfo query = { .sType = VK_STRUCTURE_TYPE_QUERY_POOL_CREATE_INFO,
                                  .queryType = VK_QUERY_TYPE_OCCLUSION, .queryCount = 2 };
   VK(vkCreateQueryPool(dev, &query, NULL, &queries));
   const VkRect2D visible = { .extent = { WIDTH, HEIGHT } };
   const VkRect2D clipped = { .offset = { WIDTH - 1, HEIGHT - 1 }, .extent = { 1, 1 } };
   VkViewport vp = { .width = WIDTH, .height = HEIGHT, .maxDepth = 1 };
   const uint32_t red[] = {0, 255, 0, 0, 128}, green[] = {0, 0, 255, 0, 128};
   const uint32_t blue[] = {0, 0, 0, 255, 128};

   begin(main_cb);
   vkCmdResetQueryPool(main_cb, queries, 0, 2);
   start_rendering(false);
   vkCmdBindPipeline(main_cb, VK_PIPELINE_BIND_POINT_GRAPHICS, pipeline);
   vkCmdBindIndexBuffer(main_cb, ib.handle, 4, VK_INDEX_TYPE_UINT16);
   vkCmdSetViewport(main_cb, 0, 1, &vp);
   vkCmdSetScissor(main_cb, 0, 1, &visible);
   vkCmdSetBlendConstants(main_cb, (float[4]){0.5f, 0.5f, 0.5f, 0.5f});
   vkCmdPushConstants(main_cb, pl, push_stages, 0, sizeof(red), red);
   execute(main_cb, false, &g.info);

   vkCmdBeginQuery(main_cb, queries, 0, 0);
   vkCmdSetScissor(main_cb, 0, 1, &clipped);
   g.info.preprocessAddress += g.scratch_stride;
   execute(main_cb, false, &g.info);
   vkCmdEndQuery(main_cb, queries, 0);
   vkCmdSetScissor(main_cb, 0, 1, &visible);

   VkMemoryBarrier2 m = { .sType = VK_STRUCTURE_TYPE_MEMORY_BARRIER_2,
      .srcStageMask = VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT,
      .srcAccessMask = VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT,
      .dstStageMask = VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT,
      .dstAccessMask = VK_ACCESS_2_COLOR_ATTACHMENT_READ_BIT };
   VkDependencyInfo d = { .sType = VK_STRUCTURE_TYPE_DEPENDENCY_INFO,
      .dependencyFlags = VK_DEPENDENCY_BY_REGION_BIT, .memoryBarrierCount = 1, .pMemoryBarriers = &m };
   vkCmdPipelineBarrier2(main_cb, &d);
   vkCmdPushConstants(main_cb, pl, push_stages, 0, sizeof(green), green);
   vkCmdDrawIndexed(main_cb, 3, 1, 0, 0, 11);

   vkCmdBeginQuery(main_cb, queries, 1, 0);
   vkCmdPushConstants(main_cb, pl, push_stages, 0, sizeof(blue), blue);
   g.info.preprocessAddress += g.scratch_stride;
   execute(main_cb, false, &g.info);
   vkCmdEndQuery(main_cb, queries, 1);

   vp.x = 8;
   vkCmdSetViewport(main_cb, 0, 1, &vp);
   vkCmdSetBlendConstants(main_cb, (float[4]){1, 1, 1, 1});
   g.info.preprocessAddress += g.scratch_stride;
   execute(main_cb, false, &g.info);
   vkCmdEndRendering(main_cb);
   copy_pixels(1);
   submit(false);
   check_pixel("generated/direct blend order", 0, 0, 4, 0x80804020);
   check_pixel("generated viewport/blend", 0, 1, 4, 0x80ff0000);
   uint64_t samples[2];
   VK(vkGetQueryPoolResults(dev, queries, 0, 2, sizeof(samples), samples,
                            sizeof(samples[0]), VK_QUERY_RESULT_64_BIT | VK_QUERY_RESULT_WAIT_BIT));
   CHECK(!samples[0] && samples[1]);
   printf("PASS render barrier, scissor/viewport, direct draw order and occlusion queries\n");

   vkDestroyQueryPool(dev, queries, NULL);
   drop_generated(g);
   vkDestroyPipeline(dev, pipeline, NULL);
}

static void run_suspend(void)
{
   const struct config c = { .max = 1, .executes = 2,
      .topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST };
   VkPipeline pipeline = gfx_pipeline(c);
   const VkIndirectCommandsLayoutTokenEXT token = TOKEN(DRAW, 0);
   struct generated g = make_generated(pipeline, VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT,
                                        c, sizeof(VkDrawIndirectCommand), 1, &token);
   g.info.pNext = &g.pipeline;
   const VkDrawIndirectCommand draw = { .vertexCount = 3, .instanceCount = 1 };
   memcpy((uint8_t *)g.input.map + 4, &draw, sizeof(draw));

   begin(main_cb);
   start_rendering_flags(false, VK_RENDERING_SUSPENDING_BIT);
   vkCmdBindPipeline(main_cb, VK_PIPELINE_BIND_POINT_GRAPHICS, pipeline);
   const uint32_t first[] = {0, 255, 0, 0, 255}, second[] = {1, 0, 255, 0, 255};
   vkCmdPushConstants(main_cb, pl, push_stages, 0, sizeof(first), first);
   execute(main_cb, false, &g.info);
   vkCmdEndRendering(main_cb);
   begin_color_rendering(false, VK_RENDERING_RESUMING_BIT);
   vkCmdBindPipeline(main_cb, VK_PIPELINE_BIND_POINT_GRAPHICS, pipeline);
   vkCmdPushConstants(main_cb, pl, push_stages, 0, sizeof(second), second);
   g.info.preprocessAddress += g.scratch_stride;
   execute(main_cb, false, &g.info);
   vkCmdEndRendering(main_cb);
   copy_pixels(1);
   submit(false);
   check_pixel("suspended rendering", 0, 0, 4, 0xff0000ff);
   check_pixel("resumed rendering", 0, 1, 4, 0xff00ff00);
   printf("PASS suspended/resumed rendering\n");
   drop_generated(g);
   vkDestroyPipeline(dev, pipeline, NULL);
}

static void run_bounded_index(void)
{
   const struct config c = { .max = 1, .stress = true,
      .topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST };
   VkPipeline pipeline = gfx_pipeline(c);
   struct generated g = indexed_generated(pipeline, c);
   g.info.pNext = &g.pipeline;
   *sequence(&g, 0) = (struct indexed_sequence){
      .push = { 0, 255, 0, 0, 255 },
      .draw = { .indexCount = 3, .instanceCount = 1, .firstInstance = 11 },
   };

   struct buffer b = make_buffer(8, VK_BUFFER_USAGE_2_INDEX_BUFFER_BIT, UINT32_MAX, true);
   const uint16_t indices[] = { 1, 2, 1, 2 };
   memcpy(b.map, indices, sizeof(indices));

   begin(main_cb);
   start_rendering(false);
   vkCmdBindPipeline(main_cb, VK_PIPELINE_BIND_POINT_GRAPHICS, pipeline);
   vkCmdBindIndexBuffer2(main_cb, b.handle, 0, 4, VK_INDEX_TYPE_UINT16);
   execute(main_cb, false, &g.info);
   vkCmdEndRendering(main_cb);
   copy_pixels(1);
   submit(false);
   check_pixel("static index bound", 0, 0, 4, 0xff0000ff);
   printf("PASS robust static index bound\n");

   drop_buffer(b);
   drop_generated(g);
   vkDestroyPipeline(dev, pipeline, NULL);
}

static struct timing bench_sample(const struct config *c, VkPipeline pipeline,
                                  VkPipeline alternate, struct generated *g,
                                  VkQueryPool queries, bool direct)
{
   begin(main_cb);
   vkCmdResetQueryPool(main_cb, queries, 0, 2);
   vkCmdWriteTimestamp2(main_cb, VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT, queries, 0);
   start_rendering(false);
   vkCmdBindPipeline(main_cb, VK_PIPELINE_BIND_POINT_GRAPHICS, pipeline);
   vkCmdBindDescriptorSets(main_cb, VK_PIPELINE_BIND_POINT_GRAPHICS, pl, 0, 1, &set, 0, NULL);
   vkCmdBindIndexBuffer(main_cb, ib.handle, 4, VK_INDEX_TYPE_UINT16);
   const double start = now_ns();
   for (uint32_t i = 0; i < c->executes; i++) {
      if (alternate) {
         const VkPipeline p = (i & 1) ? alternate : pipeline;
         vkCmdBindPipeline(main_cb, VK_PIPELINE_BIND_POINT_GRAPHICS, p);
         g->pipeline.pipeline = p;
      }
      if (direct) {
         for (uint32_t j = 0; j < c->count; j++) {
            const uint32_t pc[] = {0, j, 0, 0, 0};
            vkCmdPushConstants(main_cb, pl, push_stages, 0, sizeof(pc), pc);
            vkCmdDrawIndexed(main_cb, 3, 1, 0, 0, 0);
         }
      } else {
         g->info.preprocessAddress = g->scratch.addr + i * g->scratch_stride;
         execute(main_cb, false, &g->info);
      }
   }
   const double cpu_ns = now_ns() - start;
   vkCmdEndRendering(main_cb);
   vkCmdWriteTimestamp2(main_cb, VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT, queries, 1);
   copy_pixels(1);
   submit(false);
   const uint32_t pixel = ((uint32_t *)readback.map)[4 * WIDTH + 4];
   CHECK(c->count ? (pixel & 0x00ffffff) == 0x00ffffff && pixel != 0xffffffff : !pixel);
   uint64_t ticks[2];
   VK(vkGetQueryPoolResults(dev, queries, 0, 2, sizeof(ticks), ticks,
                            sizeof(ticks[0]), VK_QUERY_RESULT_64_BIT | VK_QUERY_RESULT_WAIT_BIT));
   CHECK(ticks[1] > ticks[0]);
   return (struct timing){cpu_ns, (ticks[1] - ticks[0]) * (double)props.limits.timestampPeriod};
}

static void run_bench(bool direct_only, bool feature, bool rebind, bool lifetime)
{
   enum { COMPILES = 16, SAMPLES = 7 };
   struct config c = { .indexed = true, .bench = true, .count_buffer = true,
      .max = 50, .executes = 160, .topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST };
   if (lifetime)
      c.executes = 24;
   const uint32_t compile_count = lifetime ? 1 : COMPILES;
   VkPipeline pipelines[COMPILES];
   const double start = now_ns();
   for (uint32_t i = 0; i < compile_count; i++) {
      c.specialization = i;
      pipelines[i] = gfx_pipeline(c);
   }
   printf("PIPELINES %u: %.3f ms total (DGC %s)\n",
          compile_count, (now_ns() - start) / 1e6, feature ? "enabled" : "disabled");

   struct generated g = {0};
   if (!direct_only) {
      g = indexed_generated(pipelines[0], c);
      g.info.pNext = &g.pipeline;
      for (uint32_t i = 0; i < c.max; i++) {
         *sequence(&g, i) = (struct indexed_sequence){
            .push = {0, i, 0, 0, 0}, .draw = { .indexCount = 3, .instanceCount = 1 },
         };
      }
   }

   VkQueryPool queries;
   VkQueryPoolCreateInfo query = { .sType = VK_STRUCTURE_TYPE_QUERY_POOL_CREATE_INFO,
                                  .queryType = VK_QUERY_TYPE_TIMESTAMP, .queryCount = 2 };
   VK(vkCreateQueryPool(dev, &query, NULL, &queries));
   if (lifetime) {
      c.count = 6;
      *(uint32_t *)counter.map = c.count;
      for (uint32_t i = 0; i < 2048; i++)
         bench_sample(&c, pipelines[0], VK_NULL_HANDLE, &g, queries, false);
      printf("PASS 2048 record/submit/reset cycles, %u executes per cycle\n", c.executes);
   }

   const uint32_t counts[] = {0, 6, 50};
   for (uint32_t a = 0; !lifetime && a < COUNT(counts); a++) {
      c.count = counts[a];
      *(uint32_t *)counter.map = c.count;
      double cpu[2][SAMPLES], gpu[2][SAMPLES];
      for (int i = -2; i < SAMPLES; i++) {
         for (uint32_t direct = direct_only; direct < 2; direct++) {
            struct timing t = bench_sample(&c, pipelines[0], rebind ? pipelines[4] : VK_NULL_HANDLE,
                                           &g, queries, direct);
            if (i >= 0) {
               cpu[direct][i] = t.cpu_ns;
               gpu[direct][i] = t.gpu_ns;
            }
         }
      }
      for (uint32_t direct = direct_only; direct < 2; direct++) {
         qsort(cpu[direct], SAMPLES, sizeof(double), compare_double);
         qsort(gpu[direct], SAMPLES, sizeof(double), compare_double);
         printf("BENCH %s%s executes=%u slots=%u active=%u CPU %.3f ms GPU %.3f ms\n",
                direct ? "direct" : "generated", rebind ? " rebind" : "",
                c.executes, c.max, c.count,
                cpu[direct][SAMPLES / 2] / 1e6, gpu[direct][SAMPLES / 2] / 1e6);
      }
   }
   vkDestroyQueryPool(dev, queries, NULL);
   if (!direct_only) drop_generated(g);
   for (uint32_t i = 0; i < compile_count; i++) vkDestroyPipeline(dev, pipelines[i], NULL);
}

static void run_compute(bool pre)
{
   VkComputePipelineCreateInfo ci = { .sType = VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO,
                                     .stage = stage(VK_SHADER_STAGE_COMPUTE_BIT, cs), .layout = pl };
   VkPipeline pipeline;
   VK(vkCreateComputePipelines(dev, VK_NULL_HANDLE, 1, &ci, NULL, &pipeline));
   VkIndirectCommandsPushConstantTokenEXT pc = { .updateRange = { .size = 8 } };
   VkIndirectCommandsLayoutTokenEXT tokens[] = { TOKEN(PUSH_CONSTANT, 0), TOKEN(DISPATCH, 8) };
   tokens[0].data.pPushConstant = &pc;
   const struct config c = { .pre = pre, .max = 3, .count = pre ? 3 : 2, .count_buffer = true };
   struct generated g = make_generated(pipeline, VK_SHADER_STAGE_COMPUTE_BIT, c, 24, COUNT(tokens), tokens);
   g.info.pNext = &g.pipeline;
   for (uint32_t i = 0; i < c.max; i++) {
      const uint32_t cmd[] = { i * 8, 47 + i * 10, i == 1 ? 2 : 1, 1, 1, 0 };
      memcpy((uint8_t *)g.input.map + 4 + i * sizeof(cmd), cmd, sizeof(cmd));
   }
   memset(storage.map, 0, 64 * sizeof(uint32_t));
   begin(main_cb);
   if (pre) sync_preprocess();
   vkCmdBindPipeline(main_cb, VK_PIPELINE_BIND_POINT_COMPUTE, pipeline);
   vkCmdBindDescriptorSets(main_cb, VK_PIPELINE_BIND_POINT_COMPUTE, pl, 0, 1, &set, 0, NULL);
   const uint32_t base[] = { 48, 132, 0, 0, 0 };
   vkCmdPushConstants(main_cb, pl, push_stages, 0, sizeof(base), base);
   if (pre) explicit_preprocess(&g.info);
   execute(main_cb, pre, &g.info);
   vkCmdPushConstants(main_cb, pl, push_stages, 0, sizeof(base), base);
   vkCmdDispatch(main_cb, 1, 1, 1);
   barrier(VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT,
           VK_PIPELINE_STAGE_2_HOST_BIT, VK_ACCESS_2_HOST_READ_BIT);
   submit(pre);
   for (uint32_t j = 0; j < 64; j++) {
      uint32_t i = j / 8, k = j % 8;
      uint32_t expected = i < c.count && k < (i == 1 ? 8u : 4u) ? 47 + i * 10 + k : 0;
      if (j >= 48 && j < 52) expected = 132 + j - 48;
      uint32_t got = ((uint32_t *)storage.map)[j];
      if (got != expected) {
         fprintf(stderr, "dispatch (%s): word %u = %u, expected %u\n", pre ? "explicit" : "implicit", j, got, expected);
         exit(1);
      }
   }
   printf("PASS %s dispatch\n", pre ? "explicit" : "implicit");
   drop_generated(g);
   vkDestroyPipeline(dev, pipeline, NULL);
}

int main(int argc, char **argv)
{
   const bool feature = argc != 2 || strcmp(argv[1], "--bench-direct");
   const bool direct_only = !feature || (argc == 2 && !strcmp(argv[1], "--bench-direct-dgc"));
   const bool rebind = argc == 2 && !strcmp(argv[1], "--bench-rebind");
   const bool lifetime = argc == 2 && !strcmp(argv[1], "--bench-lifetime");
   const bool bench = direct_only || rebind || lifetime || (argc == 2 && !strcmp(argv[1], "--bench"));
   CHECK(argc == 1 || bench);
   VkApplicationInfo app = { .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO,
                             .pApplicationName = "generated_commands", .apiVersion = VK_API_VERSION_1_4 };
   VkInstanceCreateInfo ici = { .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app };
   VkInstance instance;
   VK(vkCreateInstance(&ici, NULL, &instance));
   uint32_t count = 1;
   VK(vkEnumeratePhysicalDevices(instance, &count, &gpu));
   vkGetPhysicalDeviceMemoryProperties(gpu, &memories);
   vkGetPhysicalDeviceProperties(gpu, &props);
   VkPhysicalDeviceDeviceGeneratedCommandsPropertiesEXT dgcp = {
      .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DEVICE_GENERATED_COMMANDS_PROPERTIES_EXT,
   };
   VkPhysicalDeviceProperties2 p2 = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2, .pNext = &dgcp };
   vkGetPhysicalDeviceProperties2(gpu, &p2);
   CHECK(dgcp.maxIndirectSequenceCount >= 10000);
   CHECK(dgcp.supportedIndirectCommandsInputModes & VK_INDIRECT_COMMANDS_INPUT_MODE_DXGI_INDEX_BUFFER_EXT);
   CHECK((dgcp.supportedIndirectCommandsShaderStages & push_stages) == push_stages);
   printf("%s: DGC max sequences %u\n", props.deviceName, dgcp.maxIndirectSequenceCount);

   VkPhysicalDeviceRobustness2FeaturesEXT robust = {
      .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_ROBUSTNESS_2_FEATURES_EXT, .robustBufferAccess2 = true,
   };
   VkPhysicalDeviceConditionalRenderingFeaturesEXT cond = {
      .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_CONDITIONAL_RENDERING_FEATURES_EXT,
      .pNext = &robust, .conditionalRendering = true,
   };
   VkPhysicalDeviceDeviceGeneratedCommandsFeaturesEXT dgc = {
      .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DEVICE_GENERATED_COMMANDS_FEATURES_EXT,
      .pNext = &cond, .deviceGeneratedCommands = feature,
   };
   VkPhysicalDeviceVulkan14Features f14 = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_4_FEATURES,
      .pNext = &dgc, .maintenance5 = true, .dynamicRenderingLocalRead = true };
   VkPhysicalDeviceVulkan13Features f13 = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES,
      .pNext = &f14, .dynamicRendering = true, .synchronization2 = true, .maintenance4 = true };
   VkPhysicalDeviceVulkan12Features f12 = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES,
      .pNext = &f13, .bufferDeviceAddress = true };
   VkPhysicalDeviceVulkan11Features f11 = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_1_FEATURES,
      .pNext = &f12, .shaderDrawParameters = true, .multiview = true };
   VkPhysicalDeviceFeatures supported;
   vkGetPhysicalDeviceFeatures(gpu, &supported);
   geom = supported.geometryShader;
   tess = supported.tessellationShader;
   VkPhysicalDeviceFeatures enabled = { .geometryShader = geom, .tessellationShader = tess,
                                       .robustBufferAccess = true, .drawIndirectFirstInstance = true };
   float priority = 1;
   VkDeviceQueueCreateInfo qci = { .sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
                                  .queueCount = 1, .pQueuePriorities = &priority };
   const char *ext[] = { VK_EXT_DEVICE_GENERATED_COMMANDS_EXTENSION_NAME,
                        VK_EXT_CONDITIONAL_RENDERING_EXTENSION_NAME, VK_EXT_ROBUSTNESS_2_EXTENSION_NAME };
   VkDeviceCreateInfo di = { .sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, .pNext = &f11,
      .queueCreateInfoCount = 1, .pQueueCreateInfos = &qci, .pEnabledFeatures = &enabled,
      .enabledExtensionCount = COUNT(ext), .ppEnabledExtensionNames = ext };
   VK(vkCreateDevice(gpu, &di, NULL, &dev));
   vkGetDeviceQueue(dev, 0, 0, &queue);
#define LOAD(var, Cmd) do { var = (PFN_vk##Cmd)vkGetDeviceProcAddr(dev, "vk" #Cmd); CHECK(var); } while (0)
   LOAD(create_layout, CreateIndirectCommandsLayoutEXT);
   LOAD(destroy_layout, DestroyIndirectCommandsLayoutEXT);
   LOAD(get_req, GetGeneratedCommandsMemoryRequirementsEXT);
   LOAD(preprocess, CmdPreprocessGeneratedCommandsEXT);
   LOAD(execute, CmdExecuteGeneratedCommandsEXT);
   LOAD(begin_conditional, CmdBeginConditionalRenderingEXT);
   LOAD(end_conditional, CmdEndConditionalRenderingEXT);
#undef LOAD

   VkCommandPoolCreateInfo pi = { .sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
                                  .flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT };
   VK(vkCreateCommandPool(dev, &pi, NULL, &pool));
   VkCommandBufferAllocateInfo ci = { .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
                                      .commandPool = pool, .commandBufferCount = 2 };
   VkCommandBuffer cmds[2];
   VK(vkAllocateCommandBuffers(dev, &ci, cmds));
   main_cb = cmds[0]; pre_cb = cmds[1];

   VkDescriptorSetLayoutBinding binding = { .descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER,
      .descriptorCount = 1, .stageFlags = VK_SHADER_STAGE_COMPUTE_BIT |
         VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT };
   VkDescriptorSetLayoutCreateInfo li = { .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
                                          .bindingCount = 1, .pBindings = &binding };
   VkDescriptorSetLayout sl;
   VK(vkCreateDescriptorSetLayout(dev, &li, NULL, &sl));
   VkPushConstantRange pc = { .stageFlags = push_stages, .size = 20 };
   VkPipelineLayoutCreateInfo pli = { .sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO,
      .setLayoutCount = 1, .pSetLayouts = &sl, .pushConstantRangeCount = 1, .pPushConstantRanges = &pc };
   VK(vkCreatePipelineLayout(dev, &pli, NULL, &pl));
   VkDescriptorPoolSize ps = { .type = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, .descriptorCount = 2 };
   VkDescriptorPoolCreateInfo dpi = { .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO,
                                      .maxSets = 2, .poolSizeCount = 1, .pPoolSizes = &ps };
   VkDescriptorPool dp;
   VK(vkCreateDescriptorPool(dev, &dpi, NULL, &dp));
   VkDescriptorSetAllocateInfo dsi = { .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO,
                                      .descriptorPool = dp, .descriptorSetCount = 1, .pSetLayouts = &sl };
   VK(vkAllocateDescriptorSets(dev, &dsi, &set));
   if (!bench)
      VK(vkAllocateDescriptorSets(dev, &dsi, &alternate_set));
   storage = make_buffer(64 * sizeof(uint32_t), VK_BUFFER_USAGE_2_STORAGE_BUFFER_BIT |
                         VK_BUFFER_USAGE_2_SHADER_DEVICE_ADDRESS_BIT, UINT32_MAX, true);
   VkDescriptorBufferInfo db = { .buffer = storage.handle, .range = VK_WHOLE_SIZE };
   VkWriteDescriptorSet write = { .sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = set,
      .descriptorCount = 1, .descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, .pBufferInfo = &db };
   vkUpdateDescriptorSets(dev, 1, &write, 0, NULL);
   if (!bench) {
      alternate_storage = make_buffer(16, VK_BUFFER_USAGE_2_STORAGE_BUFFER_BIT, UINT32_MAX, true);
      db.buffer = alternate_storage.handle;
      write.dstSet = alternate_set;
      vkUpdateDescriptorSets(dev, 1, &write, 0, NULL);
   }

   VkImageCreateInfo ii = { .sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, .imageType = VK_IMAGE_TYPE_2D,
      .format = VK_FORMAT_R8G8B8A8_UNORM, .extent = { WIDTH, HEIGHT, 1 }, .mipLevels = 1, .arrayLayers = 2,
      .samples = VK_SAMPLE_COUNT_1_BIT, .usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT };
   VK(vkCreateImage(dev, &ii, NULL, &image));
   VkMemoryRequirements req;
   vkGetImageMemoryRequirements(dev, image, &req);
   VkMemoryAllocateInfo ai = { .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
                              .allocationSize = req.size, .memoryTypeIndex = mem_type(req.memoryTypeBits, 0) };
   VK(vkAllocateMemory(dev, &ai, NULL, &image_memory));
   VK(vkBindImageMemory(dev, image, image_memory, 0));
   VkImageViewCreateInfo vi = { .sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO, .image = image,
      .viewType = VK_IMAGE_VIEW_TYPE_2D, .format = ii.format,
      .subresourceRange = { .aspectMask = VK_IMAGE_ASPECT_COLOR_BIT, .levelCount = 1, .layerCount = 1 } };
   VK(vkCreateImageView(dev, &vi, NULL, &view));
   vi.viewType = VK_IMAGE_VIEW_TYPE_2D_ARRAY;
   vi.subresourceRange.layerCount = 2;
   VK(vkCreateImageView(dev, &vi, NULL, &multiview));
   readback = make_buffer(WIDTH * HEIGHT * 4 * 2, VK_BUFFER_USAGE_2_TRANSFER_DST_BIT, UINT32_MAX, true);
   ib = make_buffer(128, VK_BUFFER_USAGE_2_SHADER_DEVICE_ADDRESS_BIT | VK_BUFFER_USAGE_2_INDEX_BUFFER_BIT, UINT32_MAX, true);
   vb = make_buffer(128, VK_BUFFER_USAGE_2_SHADER_DEVICE_ADDRESS_BIT | VK_BUFFER_USAGE_2_VERTEX_BUFFER_BIT, UINT32_MAX, true);
   counter = make_buffer(8, VK_BUFFER_USAGE_2_SHADER_DEVICE_ADDRESS_BIT | VK_BUFFER_USAGE_2_INDIRECT_BUFFER_BIT |
                           VK_BUFFER_USAGE_CONDITIONAL_RENDERING_BIT_EXT | VK_BUFFER_USAGE_2_TRANSFER_DST_BIT,
                           UINT32_MAX, true);
   const uint16_t indices16[] = { 0, 1, 2, UINT16_MAX, 3, 4, 5 };
   const uint32_t indices32[] = { 2, 0, 1, UINT32_MAX, 4, 5, 3 };
   memset(ib.map, 0, 128);
   memcpy((uint8_t *)ib.map + 4, indices16, sizeof(indices16));
   memcpy((uint8_t *)ib.map + 32, indices32, sizeof(indices32));
   const float vertices[][2] = { {-3,-3}, {3,-3}, {0,3} };
   memset(vb.map, 0, 128);
   for (uint32_t i = 0; i < COUNT(vertices); i++) {
      memcpy((uint8_t *)vb.map + 4 + i * 16, vertices[i], 8);
      memcpy((uint8_t *)vb.map + 80 + i * 20, vertices[i], 8);
   }
   if (bench) {
      for (uint32_t i = 0; i < 4; i++) {
         uint8_t *base = storage.map;
         const uint64_t next = storage.addr + 64 + i * 16;
         const uint64_t value = storage.addr + 128 + i * 16;
         const float rgba[4] = {1, 1, 1, 0.25f + 0.125f * i};
         memcpy(base + i * 8, &next, 8);
         memcpy(base + 64 + i * 16, &value, 8);
         memcpy(base + 128 + i * 16, rgba, 16);
      }
      bench_vs = shader("vert", bench_vertex_glsl, false);
      bench_fs = shader("frag", bench_fragment_glsl, false);
      run_bench(direct_only, feature, rebind, lifetime);
   } else {
      vs = shader("vert", vertex_glsl, false);
      vb_vs = shader("vert", vertex_glsl, true);
      fs = shader("frag", fragment_glsl, false);
      stress_vs = shader("vert", stress_vertex_glsl, false);
      swapped_fs = shader("frag", swapped_fragment_glsl, false);
      descriptor_fs = shader("frag", descriptor_fragment_glsl, false);
      if (geom) gs = shader("geom", geometry_glsl, false);
      if (tess) { tcs = shader("tesc", control_glsl, false); tes = shader("tese", eval_glsl, false); }
      cs = shader("comp", compute_glsl, false);
      const struct config tests[] = {
         { .name = "52-byte indexed: fixed count", .indexed = true, .max = 2 },
         { .name = "52-byte indexed: GPU count < max", .indexed = true, .max = 3,
           .count_buffer = true, .count = 2, .gpu_count = true },
         { .name = "52-byte indexed: count == max, explicit", .indexed = true, .pre = true, .max = 2, .count_buffer = true, .count = 2 },
         /* Not valid Vulkan, but what vkd3d-proton records for BeamNG.drive (0185) */
         { .name = "count written after preprocessing", .indexed = true, .pre = true, .max = 3,
           .count_buffer = true, .count = 2, .gpu_count = true },
         { .name = "52-byte indexed: zero count", .indexed = true, .max = 3, .count_buffer = true },
         { .name = "52-byte indexed: count clamped to max", .indexed = true, .max = 2,
           .count_buffer = true, .count = 9 },
         { .name = "plain draw + sequence index", .seq = true, .max = 2 },
         { .name = "vertex buffers: variable strides", .vertex_token = true, .pre = true, .max = 2 },
         { .name = "DXGI 16/32 index buffer", .indexed = true, .index_token = true, .max = 2 },
         { .name = "Vulkan 16/32 index buffer", .indexed = true, .index_token = true,
           .vulkan_index = true, .pre = true, .max = 2 },
         { .name = "robust dynamic index bound", .indexed = true, .index_token = true, .oob = true, .max = 1 },
         { .name = "multiview draw", .multiview = true, .max = 2 },
         { .name = "DXGI 16/32 strip restart", .indexed = true, .index_token = true, .max = 2,
           .topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_STRIP },
         { .name = "conditional rendering", .indexed = true, .cond = true, .max = 2 },
         { .name = "geometry shader", .indexed = true, .index_token = true, .with_gs = true, .max = 2 },
         { .name = "tessellation", .indexed = true, .index_token = true, .with_tess = true, .max = 2,
           .topology = VK_PRIMITIVE_TOPOLOGY_PATCH_LIST },
      };
      for (uint32_t i = 0; i < COUNT(tests); i++) {
         struct config t = tests[i];
         if ((t.with_gs && !geom) || (t.with_tess && !tess)) {
            printf("SKIP %s: not advertised\n", t.name);
            continue;
         }
         if (t.topology == VK_PRIMITIVE_TOPOLOGY_POINT_LIST)
            t.topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST;
         run_gfx(t);
      }
      run_compute(false);
      run_compute(true);
      run_replay();
      run_root_changes();
      run_order_and_state();
      run_suspend();
      run_bounded_index();
   }

   VkShaderModule shaders[] = { vs, vb_vs, fs, gs, tcs, tes, cs, stress_vs, swapped_fs,
                                descriptor_fs, bench_vs, bench_fs };
   for (uint32_t i = 0; i < COUNT(shaders); i++) vkDestroyShaderModule(dev, shaders[i], NULL);
   vkDestroyDescriptorPool(dev, dp, NULL);
   vkDestroyPipelineLayout(dev, pl, NULL);
   vkDestroyDescriptorSetLayout(dev, sl, NULL);
   vkDestroyCommandPool(dev, pool, NULL);
   vkDestroyImageView(dev, multiview, NULL);
   vkDestroyImageView(dev, view, NULL);
   vkDestroyImage(dev, image, NULL);
   vkFreeMemory(dev, image_memory, NULL);
   drop_buffer(counter); drop_buffer(vb); drop_buffer(ib); drop_buffer(readback); drop_buffer(storage);
   if (!bench) drop_buffer(alternate_storage);
   vkDestroyDevice(dev, NULL);
   vkDestroyInstance(instance, NULL);
   return 0;
}
