/* Run inside a throwaway Venus guest (STEAMAC-YR/YS: the VM crashed in vkDestroyPipeline on MoltenVK
 * while a killed game's context was torn down).
 * glslangValidator -V -S vert --vn vert_spv exit_while_drawing.vert -o vert.h ; same for frag
 * gcc -O2 -std=gnu11 -Wall -Wextra -Werror exit_while_drawing.c -lvulkan -o exit_while_drawing
 * exit_while_drawing [rounds]
 * Each round starts three processes that create graphics pipelines and keep the GPU drawing with
 * them, and kills them at different moments. Afterwards Vulkan must still work. On the host, run the
 * launcher with NSZombieEnabled=YES MallocScribble=1 to catch a pipeline released twice.
 */
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/wait.h>
#include <unistd.h>
#include <vulkan/vulkan.h>
#include "vert.h"
#include "frag.h"

#define CHECK(call) do { VkResult r = (call); if (r != VK_SUCCESS) { \
   fprintf(stderr, "%s: VkResult %d\n", #call, r); exit(1); } } while (0)
enum { PIPELINES = 48, SIZE = 1024 };

static VkShaderModule module(VkDevice d, const uint32_t *code, size_t size)
{
   VkShaderModuleCreateInfo ci = { .sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO, .codeSize = size, .pCode = code };
   VkShaderModule m;
   CHECK(vkCreateShaderModule(d, &ci, NULL, &m));
   return m;
}

/* ready_fd < 0: draw once, wait and return */
static void draw(uint32_t seed, int ready_fd)
{
   VkApplicationInfo app = { .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO, .apiVersion = VK_API_VERSION_1_3 };
   VkInstanceCreateInfo ici = { .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app };
   VkInstance instance;
   CHECK(vkCreateInstance(&ici, NULL, &instance));
   uint32_t n = 1;
   VkPhysicalDevice physical;
   CHECK(vkEnumeratePhysicalDevices(instance, &n, &physical));
   if (!n) exit(1);
   float priority = 1;
   VkDeviceQueueCreateInfo qci = { .sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, .queueCount = 1, .pQueuePriorities = &priority };
   VkPhysicalDeviceVulkan13Features f13 = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES, .dynamicRendering = VK_TRUE };
   VkDeviceCreateInfo dci = { .sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, .pNext = &f13, .queueCreateInfoCount = 1, .pQueueCreateInfos = &qci };
   VkDevice d;
   CHECK(vkCreateDevice(physical, &dci, NULL, &d));
   VkQueue queue;
   vkGetDeviceQueue(d, 0, 0, &queue);

   const VkFormat format = VK_FORMAT_R8G8B8A8_UNORM;
   VkImageCreateInfo ii = { .sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, .imageType = VK_IMAGE_TYPE_2D, .format = format,
      .extent = { SIZE, SIZE, 1 }, .mipLevels = 1, .arrayLayers = 1, .samples = VK_SAMPLE_COUNT_1_BIT, .usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT };
   VkImage image;
   CHECK(vkCreateImage(d, &ii, NULL, &image));
   VkMemoryRequirements mr;
   vkGetImageMemoryRequirements(d, image, &mr);
   VkMemoryAllocateInfo mi = { .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .allocationSize = mr.size,
      .memoryTypeIndex = (uint32_t)__builtin_ctz(mr.memoryTypeBits) };
   VkDeviceMemory memory;
   CHECK(vkAllocateMemory(d, &mi, NULL, &memory));
   CHECK(vkBindImageMemory(d, image, memory, 0));
   VkImageViewCreateInfo vi = { .sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO, .image = image, .viewType = VK_IMAGE_VIEW_TYPE_2D,
      .format = format, .subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 } };
   VkImageView view;
   CHECK(vkCreateImageView(d, &vi, NULL, &view));

   VkPipelineLayoutCreateInfo pli = { .sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO };
   VkPipelineLayout layout;
   CHECK(vkCreatePipelineLayout(d, &pli, NULL, &layout));
   VkSpecializationMapEntry entry = { 0, 0, 4 };
   VkPipelineShaderStageCreateInfo stages[2] = {
      { .sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_VERTEX_BIT, .module = module(d, vert_spv, sizeof(vert_spv)), .pName = "main" },
      { .sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_FRAGMENT_BIT, .module = module(d, frag_spv, sizeof(frag_spv)), .pName = "main" } };
   VkPipelineVertexInputStateCreateInfo vis = { .sType = VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO };
   VkPipelineInputAssemblyStateCreateInfo ias = { .sType = VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO, .topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST };
   VkViewport vp = { 0, 0, SIZE, SIZE, 0, 1 };
   VkRect2D area = { { 0, 0 }, { SIZE, SIZE } };
   VkPipelineViewportStateCreateInfo vps = { .sType = VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO, .viewportCount = 1, .pViewports = &vp, .scissorCount = 1, .pScissors = &area };
   VkPipelineRasterizationStateCreateInfo rs = { .sType = VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO, .lineWidth = 1 };
   VkPipelineMultisampleStateCreateInfo ms = { .sType = VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO, .rasterizationSamples = VK_SAMPLE_COUNT_1_BIT };
   VkPipelineColorBlendAttachmentState cba = { .colorWriteMask = 0xf };
   VkPipelineColorBlendStateCreateInfo cbs = { .sType = VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO, .attachmentCount = 1, .pAttachments = &cba };
   VkPipelineRenderingCreateInfo ri = { .sType = VK_STRUCTURE_TYPE_PIPELINE_RENDERING_CREATE_INFO, .colorAttachmentCount = 1, .pColorAttachmentFormats = &format };
   VkPipeline pipelines[PIPELINES];
   for (uint32_t i = 0; i < PIPELINES; i++) {
      uint32_t value = seed * PIPELINES + i;
      VkSpecializationInfo si = { 1, &entry, 4, &value };
      stages[1].pSpecializationInfo = &si;
      VkGraphicsPipelineCreateInfo gi = { .sType = VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO, .pNext = &ri, .stageCount = 2, .pStages = stages,
         .pVertexInputState = &vis, .pInputAssemblyState = &ias, .pViewportState = &vps, .pRasterizationState = &rs,
         .pMultisampleState = &ms, .pColorBlendState = &cbs, .layout = layout };
      CHECK(vkCreateGraphicsPipelines(d, VK_NULL_HANDLE, 1, &gi, NULL, &pipelines[i]));
      if (ready_fd < 0) break;
   }

   VkCommandPoolCreateInfo cpi = { .sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO };
   VkCommandPool pool;
   CHECK(vkCreateCommandPool(d, &cpi, NULL, &pool));
   VkCommandBufferAllocateInfo ai = { .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, .commandPool = pool, .commandBufferCount = 1 };
   VkCommandBuffer cb;
   CHECK(vkAllocateCommandBuffers(d, &ai, &cb));
   VkCommandBufferBeginInfo bi = { .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO, .flags = VK_COMMAND_BUFFER_USAGE_SIMULTANEOUS_USE_BIT };
   CHECK(vkBeginCommandBuffer(cb, &bi));
   VkImageMemoryBarrier barrier = { .sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER, .dstAccessMask = VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT,
      .newLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL, .image = image, .subresourceRange = vi.subresourceRange };
   vkCmdPipelineBarrier(cb, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT, 0, 0, NULL, 0, NULL, 1, &barrier);
   VkRenderingAttachmentInfo att = { .sType = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO, .imageView = view,
      .imageLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL, .loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR, .storeOp = VK_ATTACHMENT_STORE_OP_STORE };
   VkRenderingInfo rend = { .sType = VK_STRUCTURE_TYPE_RENDERING_INFO, .renderArea = area, .layerCount = 1, .colorAttachmentCount = 1, .pColorAttachments = &att };
   vkCmdBeginRendering(cb, &rend);
   for (uint32_t i = 0; i < (ready_fd < 0 ? 1 : PIPELINES); i++) {
      vkCmdBindPipeline(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, pipelines[i]);
      vkCmdDraw(cb, 3, 1, 0, 0);
   }
   vkCmdEndRendering(cb);
   CHECK(vkEndCommandBuffer(cb));
   VkFenceCreateInfo fi = { .sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO };
   VkFence fences[3];
   for (int i = 0; i < 3; i++) CHECK(vkCreateFence(d, &fi, NULL, &fences[i]));
   VkSubmitInfo submit = { .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO, .commandBufferCount = 1, .pCommandBuffers = &cb };
   for (uint32_t i = 0;; i++) { /* two or three submissions in flight until killed */
      if (i >= 3) {
         CHECK(vkWaitForFences(d, 1, &fences[i % 3], VK_TRUE, UINT64_MAX));
         CHECK(vkResetFences(d, 1, &fences[i % 3]));
      }
      CHECK(vkQueueSubmit(queue, 1, &submit, fences[i % 3]));
      if (ready_fd < 0) { CHECK(vkWaitForFences(d, 1, &fences[0], VK_TRUE, UINT64_MAX)); return; }
      if (!i && write(ready_fd, "r", 1) != 1) exit(1);
   }
}

int main(int argc, char **argv)
{
   const uint32_t rounds = argc > 1 ? (uint32_t)atoi(argv[1]) : 40;
   const uint32_t base = (uint32_t)getpid() << 8;
   setvbuf(stdout, NULL, _IONBF, 0);
   for (uint32_t round = 0; round < rounds; round++) {
      int ready[2];
      if (pipe(ready)) return 1;
      pid_t child[3];
      for (uint32_t i = 0; i < 3; i++)
         if (!(child[i] = fork())) { draw(base + round * 3 + i, ready[1]); _exit(1); }
      close(ready[1]);
      char c;
      for (int i = 0; i < 3; i++)
         if (read(ready[0], &c, 1) != 1) { printf("FAIL round %u: a process could not draw\n", round); return 1; }
      close(ready[0]);
      usleep(round % 8 * 7000);
      for (int i = 0; i < 3; i++) kill(child[i], SIGKILL);
      for (int i = 0; i < 3; i++) waitpid(child[i], NULL, 0);
   }
   pid_t last = fork();
   if (!last) { draw(base, -1); _exit(0); }
   int status;
   waitpid(last, &status, 0);
   printf("%s %u rounds of 3 killed processes, then a new one drew\n", status ? "FAIL" : "PASS", rounds);
   return status != 0;
}
