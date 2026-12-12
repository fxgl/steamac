/* Vulkan permits trailing bytes after the last complete index of an
 * implicit index range. Exercise both Metal indexed entrypoints and the
 * count-buffer compute path on a 2x color attachment. */
#include <inttypes.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <vulkan/vulkan.h>

#define CK(call) do { VkResult r = (call); if (r != VK_SUCCESS) { \
   fprintf(stderr, "FAIL %s: %d\n", #call, r); exit(EXIT_FAILURE); } } while (0)

static VkDevice dev;
static VkPhysicalDeviceMemoryProperties memory;
static const VkFormat format = VK_FORMAT_R8G8B8A8_UNORM;
static const VkExtent2D extent = {16, 16};

static VkDeviceMemory
allocate(VkMemoryRequirements req, VkMemoryPropertyFlags flags)
{
   for (uint32_t i = 0; i < memory.memoryTypeCount; i++) {
      if ((req.memoryTypeBits & (1u << i)) &&
          (memory.memoryTypes[i].propertyFlags & flags) == flags) {
         VkDeviceMemory mem;
         CK(vkAllocateMemory(dev, &(VkMemoryAllocateInfo){
            VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
            .allocationSize = req.size, .memoryTypeIndex = i,
         }, NULL, &mem));
         return mem;
      }
   }
   fprintf(stderr, "FAIL no memory type for flags %#x\n", flags);
   exit(EXIT_FAILURE);
}

static VkShaderModule
make_shader(const uint32_t *code, size_t size)
{
   VkShaderModule module;
   CK(vkCreateShaderModule(dev, &(VkShaderModuleCreateInfo){
      VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO, .codeSize = size, .pCode = code,
   }, NULL, &module));
   return module;
}

static VkPipeline
make_pipeline(VkPipelineLayout layout)
{
   static const uint32_t vs[] = {
#include "indexed_count_2x.vert.inc"
   }, fs[] = {
#include "indexed_count_2x.frag.inc"
   };
   const VkShaderModule vert = make_shader(vs, sizeof(vs));
   const VkShaderModule frag = make_shader(fs, sizeof(fs));
   const VkPipelineShaderStageCreateInfo stages[] = {
      { VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
        .stage = VK_SHADER_STAGE_VERTEX_BIT, .module = vert, .pName = "main" },
      { VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
        .stage = VK_SHADER_STAGE_FRAGMENT_BIT, .module = frag, .pName = "main" },
   };
   VkPipeline pipeline;
   CK(vkCreateGraphicsPipelines(dev, VK_NULL_HANDLE, 1, &(VkGraphicsPipelineCreateInfo){
      VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO,
      .pNext = &(VkPipelineRenderingCreateInfo){ VK_STRUCTURE_TYPE_PIPELINE_RENDERING_CREATE_INFO,
         .colorAttachmentCount = 1, .pColorAttachmentFormats = &format },
      .stageCount = 2, .pStages = stages, .layout = layout,
      .pVertexInputState = &(VkPipelineVertexInputStateCreateInfo){
         VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO },
      .pInputAssemblyState = &(VkPipelineInputAssemblyStateCreateInfo){
         VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO,
         .topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST },
      .pViewportState = &(VkPipelineViewportStateCreateInfo){
         VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO,
         .viewportCount = 1, .pViewports = &(VkViewport){0, 0, extent.width, extent.height, 0, 1},
         .scissorCount = 1, .pScissors = &(VkRect2D){.extent = extent} },
      .pRasterizationState = &(VkPipelineRasterizationStateCreateInfo){
         VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO, .lineWidth = 1 },
      .pMultisampleState = &(VkPipelineMultisampleStateCreateInfo){
         VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO,
         .rasterizationSamples = VK_SAMPLE_COUNT_2_BIT },
      .pColorBlendState = &(VkPipelineColorBlendStateCreateInfo){
         VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO,
         .attachmentCount = 1, .pAttachments = &(VkPipelineColorBlendAttachmentState){
            .colorWriteMask = VK_COLOR_COMPONENT_R_BIT | VK_COLOR_COMPONENT_G_BIT |
                              VK_COLOR_COMPONENT_B_BIT | VK_COLOR_COMPONENT_A_BIT } },
   }, NULL, &pipeline));
   vkDestroyShaderModule(dev, frag, NULL);
   vkDestroyShaderModule(dev, vert, NULL);
   return pipeline;
}

static void
run_case(VkQueue queue, VkCommandBuffer cmd, VkPipeline pipeline,
         VkImage image, VkImageView view, VkQueryPool queries,
         uint32_t index_size)
{
   const struct draw_data {
      uint32_t counts[3];
      VkDrawIndexedIndirectCommand args[2];
   } draws = { .counts = {0, 1, 3}, .args = {
      { .indexCount = 3, .instanceCount = 1 }, { .indexCount = 3, .instanceCount = 1 },
   } };
   const VkDeviceSize index_offset = sizeof(draws);
   VkBuffer buffer;
   CK(vkCreateBuffer(dev, &(VkBufferCreateInfo){ VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
      .size = index_offset + 3 * index_size + 1,
      .usage = VK_BUFFER_USAGE_INDEX_BUFFER_BIT | VK_BUFFER_USAGE_INDIRECT_BUFFER_BIT,
   }, NULL, &buffer));
   VkMemoryRequirements req;
   vkGetBufferMemoryRequirements(dev, buffer, &req);
   VkDeviceMemory mem = allocate(req, VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT |
                                     VK_MEMORY_PROPERTY_HOST_COHERENT_BIT);
   CK(vkBindBufferMemory(dev, buffer, mem, 0));
   void *map;
   CK(vkMapMemory(dev, mem, 0, VK_WHOLE_SIZE, 0, &map));
   memcpy(map, &draws, sizeof(draws));
   if (index_size == 2)
      memcpy((char *)map + index_offset, (const uint16_t[]){0, 1, 2}, 6);
   else
      memcpy((char *)map + index_offset, (const uint32_t[]){0, 1, 2}, 12);
   *((uint8_t *)map + index_offset + 3 * index_size) = 0xff;
   vkUnmapMemory(dev, mem);

   CK(vkBeginCommandBuffer(cmd, &(VkCommandBufferBeginInfo){
      VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO, .flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT,
   }));
   vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT,
      VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT, 0, 0, NULL, 0, NULL, 1,
      &(VkImageMemoryBarrier){ VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
         .dstAccessMask = VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT,
         .oldLayout = VK_IMAGE_LAYOUT_UNDEFINED, .newLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
         .srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED, .dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
         .image = image, .subresourceRange = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1} });
   vkCmdResetQueryPool(cmd, queries, 0, 4);
   vkCmdBeginRendering(cmd, &(VkRenderingInfo){ VK_STRUCTURE_TYPE_RENDERING_INFO,
      .renderArea.extent = extent, .layerCount = 1, .colorAttachmentCount = 1,
      .pColorAttachments = &(VkRenderingAttachmentInfo){ VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO,
         .imageView = view, .imageLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
         .loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR, .storeOp = VK_ATTACHMENT_STORE_OP_STORE },
   });
   vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, pipeline);
   vkCmdBindIndexBuffer(cmd, buffer, index_offset,
                        index_size == 2 ? VK_INDEX_TYPE_UINT16 : VK_INDEX_TYPE_UINT32);
   vkCmdBeginQuery(cmd, queries, 0, VK_QUERY_CONTROL_PRECISE_BIT);
   vkCmdDrawIndexed(cmd, 3, 1, 0, 0, 0);
   vkCmdEndQuery(cmd, queries, 0);
   for (uint32_t i = 0; i < 3; i++) {
      vkCmdBeginQuery(cmd, queries, i + 1, VK_QUERY_CONTROL_PRECISE_BIT);
      vkCmdDrawIndexedIndirectCount(cmd, buffer, offsetof(struct draw_data, args),
         buffer, i * sizeof(uint32_t), 2, sizeof(draws.args[0]));
      vkCmdEndQuery(cmd, queries, i + 1);
   }
   vkCmdEndRendering(cmd);
   CK(vkEndCommandBuffer(cmd));
   CK(vkQueueSubmit(queue, 1, &(VkSubmitInfo){ VK_STRUCTURE_TYPE_SUBMIT_INFO,
      .commandBufferCount = 1, .pCommandBuffers = &cmd }, VK_NULL_HANDLE));
   CK(vkQueueWaitIdle(queue));
   uint64_t results[4];
   CK(vkGetQueryPoolResults(dev, queries, 0, 4, sizeof(results), results,
                            sizeof(results[0]), VK_QUERY_RESULT_64_BIT));
   if (!results[0] || results[1] || results[2] != results[0] || results[3] != 2 * results[0]) {
      fprintf(stderr, "FAIL uint%u samples: direct=%" PRIu64 " count=0:%" PRIu64
                      " count=1:%" PRIu64 " count>max:%" PRIu64 "\n",
              8 * index_size, results[0], results[1], results[2], results[3]);
      exit(EXIT_FAILURE);
   }
   printf("OK uint%u: 2x direct and predicated indexed draws\n", 8 * index_size);
   vkDestroyBuffer(dev, buffer, NULL);
   vkFreeMemory(dev, mem, NULL);
}

int
main(void)
{
   VkInstance instance;
   CK(vkCreateInstance(&(VkInstanceCreateInfo){ VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
      .pApplicationInfo = &(VkApplicationInfo){ VK_STRUCTURE_TYPE_APPLICATION_INFO,
         .pApplicationName = "indexed_count_2x", .apiVersion = VK_API_VERSION_1_3 },
   }, NULL, &instance));
   VkPhysicalDevice pd;
   uint32_t n = 1;
   CK(vkEnumeratePhysicalDevices(instance, &n, &pd));
   if (!n) {
      fputs("FAIL no Vulkan device\n", stderr);
      return EXIT_FAILURE;
   }
   vkGetPhysicalDeviceMemoryProperties(pd, &memory);
   const float priority = 1;
   CK(vkCreateDevice(pd, &(VkDeviceCreateInfo){ VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
      .queueCreateInfoCount = 1, .pQueueCreateInfos = &(VkDeviceQueueCreateInfo){
         VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, .queueCount = 1, .pQueuePriorities = &priority },
      .pEnabledFeatures = &(VkPhysicalDeviceFeatures){ .multiDrawIndirect = VK_TRUE,
         .occlusionQueryPrecise = VK_TRUE },
      .pNext = &(VkPhysicalDeviceVulkan12Features){ VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES,
         .drawIndirectCount = VK_TRUE, .pNext = &(VkPhysicalDeviceVulkan13Features){
            VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES, .dynamicRendering = VK_TRUE } },
   }, NULL, &dev));
   VkQueue queue;
   vkGetDeviceQueue(dev, 0, 0, &queue);
   VkCommandPool pool;
   CK(vkCreateCommandPool(dev, &(VkCommandPoolCreateInfo){ VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
      .flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT }, NULL, &pool));
   VkCommandBuffer cmd;
   CK(vkAllocateCommandBuffers(dev, &(VkCommandBufferAllocateInfo){
      VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, .commandPool = pool, .commandBufferCount = 1 }, &cmd));
   VkPipelineLayout layout;
   CK(vkCreatePipelineLayout(dev, &(VkPipelineLayoutCreateInfo){
      VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO }, NULL, &layout));
   VkPipeline pipeline = make_pipeline(layout);
   VkQueryPool queries;
   CK(vkCreateQueryPool(dev, &(VkQueryPoolCreateInfo){ VK_STRUCTURE_TYPE_QUERY_POOL_CREATE_INFO,
      .queryType = VK_QUERY_TYPE_OCCLUSION, .queryCount = 4 }, NULL, &queries));
   VkImage image;
   CK(vkCreateImage(dev, &(VkImageCreateInfo){ VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO,
      .imageType = VK_IMAGE_TYPE_2D, .format = format, .extent = {extent.width, extent.height, 1},
      .mipLevels = 1, .arrayLayers = 1, .samples = VK_SAMPLE_COUNT_2_BIT,
      .usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT,
   }, NULL, &image));
   VkMemoryRequirements req;
   vkGetImageMemoryRequirements(dev, image, &req);
   VkDeviceMemory mem = allocate(req, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
   CK(vkBindImageMemory(dev, image, mem, 0));
   VkImageView view;
   CK(vkCreateImageView(dev, &(VkImageViewCreateInfo){ VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO,
      .image = image, .viewType = VK_IMAGE_VIEW_TYPE_2D, .format = format,
      .subresourceRange = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1},
   }, NULL, &view));

   run_case(queue, cmd, pipeline, image, view, queries, 2);
   run_case(queue, cmd, pipeline, image, view, queries, 4);

   vkDestroyCommandPool(dev, pool, NULL);
   vkDestroyImageView(dev, view, NULL);
   vkDestroyImage(dev, image, NULL);
   vkFreeMemory(dev, mem, NULL);
   vkDestroyQueryPool(dev, queries, NULL);
   vkDestroyPipeline(dev, pipeline, NULL);
   vkDestroyPipelineLayout(dev, layout, NULL);
   vkDestroyDevice(dev, NULL);
   vkDestroyInstance(instance, NULL);
   return EXIT_SUCCESS;
}
