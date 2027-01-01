/*
 * Shader work must not hold the threads a frame needs (KosmicKrisp's kk_pipeline.c, MESA_KK_ASYNC_DRAWS). Counter-
 * Strike 2 creates large pipelines on its render thread during a match, and each took 0.1 s and more there.
 *
 *   pipeline_async <spv dir> async   Creating pipelines and recording draws with them must return at once: nothing
 *                                    translates or compiles in the call. Shader modules, layout, render pass and
 *                                    pipeline cache are destroyed right after it. The draws are left out, also of
 *                                    reusable command buffers, and appear in later submissions.
 *                                    What cannot be left out is right the first time: a dispatch of a command buffer
 *                                    without rendering, and a draw that writes an indirect buffer in
 *                                    frames submitted in another order than they were recorded.
 *                                    Else such a draw or dispatch is left out together with the indirect ones that
 *                                    read what it writes (Boltgun: 5 s in one frame of GPU particles).
 *                                    The first draws to a color image without a depth attachment are there at once:
 *                                    an application may draw them only once and keep the image. With one, or
 *                                    in later command buffers, they are left out.
 *   pipeline_async <spv dir> sync    MESA_KK_ASYNC_DRAWS=0: the very first submission has every draw
 *
 * Both: with samplers in a set that can be updated after it is bound, the program compiled in advance is the one draws
 * use; pipelines and the device destroyed while pipelines are being created; immutable samplers, their YCbCr conversion
 * and their set layout destroyed right after creating pipelines with them (STEAMAC-11A).
 */
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <time.h>
#include <unistd.h>
#include <vulkan/vulkan.h>

#define CK(x) do { VkResult r_ = (x); if (r_) { printf("FAIL %s = %d (line %d)\n", #x, r_, __LINE__); exit(1); } } while (0)
#define REQUIRE(x, ...) do { if (!(x)) { printf("FAIL " __VA_ARGS__); printf("\n"); exit(1); } } while (0)
#define PIPELINES 8u
/* Far from the 0.1 s one pipeline takes to translate, with room for a busy Mac */
#define AT_ONCE_MS 25.0

static VkPhysicalDevice pd;
static VkDevice dev;
static VkQueue queue;
static const char *dir;
static VkDescriptorSetLayout tex_layout, buf_layout;
static VkPipelineLayout tex_pl, buf_pl;
static VkCommandPool pool;
static uint32_t salt;
/* render_pass() and graphics() have a depth attachment */
static bool with_depth;

static double now_ms(void) { return (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e6; }

static VkShaderModule module(const char *name)
{
	char path[1024];
	snprintf(path, sizeof(path), "%s/%s.spv", dir, name);
	FILE *f = fopen(path, "rb");
	REQUIRE(f, "open %s", path);
	fseek(f, 0, SEEK_END);
	const long n = ftell(f);
	rewind(f);
	uint32_t *code = malloc((size_t)n);
	REQUIRE(fread(code, 1, (size_t)n, f) == (size_t)n, "read %s", path);
	fclose(f);
	VkShaderModule m;
	CK(vkCreateShaderModule(dev, &(VkShaderModuleCreateInfo){ VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO,
		.codeSize = (size_t)n, .pCode = code }, NULL, &m));
	free(code);
	return m;
}

static VkPipelineLayout pipeline_layout(VkDescriptorSetLayout dsl)
{
	VkPushConstantRange range = { VK_SHADER_STAGE_ALL, 0, 4 };
	VkPipelineLayout l;
	CK(vkCreatePipelineLayout(dev, &(VkPipelineLayoutCreateInfo){ VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO,
		.setLayoutCount = 1, .pSetLayouts = &dsl, .pushConstantRangeCount = 1, .pPushConstantRanges = &range }, NULL, &l));
	return l;
}

static VkRenderPass render_pass(void)
{
	VkAttachmentDescription a[2] = {
		{ .format = VK_FORMAT_R8G8B8A8_UNORM, .samples = VK_SAMPLE_COUNT_1_BIT,
		  .loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR, .storeOp = VK_ATTACHMENT_STORE_OP_STORE,
		  .finalLayout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL },
		{ .format = VK_FORMAT_D32_SFLOAT, .samples = VK_SAMPLE_COUNT_1_BIT,
		  .loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR, .storeOp = VK_ATTACHMENT_STORE_OP_DONT_CARE,
		  .finalLayout = VK_IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL } };
	VkAttachmentReference ref = { 0, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL };
	VkAttachmentReference depth_ref = { 1, VK_IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL };
	VkSubpassDescription sub = { .colorAttachmentCount = 1, .pColorAttachments = &ref,
		.pDepthStencilAttachment = with_depth ? &depth_ref : NULL };
	VkRenderPass rp;
	CK(vkCreateRenderPass(dev, &(VkRenderPassCreateInfo){ VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO,
		.attachmentCount = with_depth ? 2 : 1, .pAttachments = a, .subpassCount = 1, .pSubpasses = &sub }, NULL, &rp));
	return rp;
}

/* Everything it is created from goes right away, and what the create info pointed to is overwritten */
static VkPipeline graphics(const char *frag, VkDescriptorSetLayout dsl, uint32_t seed, double *ms)
{
	VkShaderModule vs = module("vert"), fs = module(frag);
	VkPipelineLayout layout = pipeline_layout(dsl);
	VkRenderPass rp = render_pass();
	VkPipelineCache cache;
	CK(vkCreatePipelineCache(dev, &(VkPipelineCacheCreateInfo){ VK_STRUCTURE_TYPE_PIPELINE_CACHE_CREATE_INFO }, NULL, &cache));
	float value = (float)(salt + seed);
	VkSpecializationMapEntry entry = { 0, 0, 4 };
	VkSpecializationInfo spec = { 1, &entry, 4, &value };
	char name[] = "main";
	VkPipelineShaderStageCreateInfo stages[2] = {
		{ VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_VERTEX_BIT, .module = vs,
		  .pName = name, .pSpecializationInfo = &spec },
		{ VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_FRAGMENT_BIT, .module = fs,
		  .pName = name, .pSpecializationInfo = &spec } };
	VkPipelineVertexInputStateCreateInfo vi = { VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO };
	VkPipelineInputAssemblyStateCreateInfo ia = { VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO,
		.topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST };
	VkRect2D scissor = { { 0, 0 }, { 1, 1 } };
	/* The viewport is dynamic: set before the draw, whenever the pipeline is there. The scissor is not. */
	VkPipelineViewportStateCreateInfo vp = { VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO, .viewportCount = 1,
		.pViewports = (const VkViewport *)16, .scissorCount = 1, .pScissors = &scissor };
	VkDynamicState states[] = { VK_DYNAMIC_STATE_VIEWPORT };
	VkPipelineDynamicStateCreateInfo dyn = { VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO,
		.dynamicStateCount = 1, .pDynamicStates = states };
	VkPipelineRasterizationStateCreateInfo rs = { VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO, .lineWidth = 1 };
	VkPipelineMultisampleStateCreateInfo ms_state = { VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO,
		.rasterizationSamples = VK_SAMPLE_COUNT_1_BIT };
	VkPipelineColorBlendAttachmentState att = { .colorWriteMask = 0xf };
	VkPipelineColorBlendStateCreateInfo cb = { VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO,
		.attachmentCount = 1, .pAttachments = &att };
	VkPipelineDepthStencilStateCreateInfo ds = { VK_STRUCTURE_TYPE_PIPELINE_DEPTH_STENCIL_STATE_CREATE_INFO };
	VkGraphicsPipelineCreateInfo ci = { VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO, .stageCount = 2,
		.pStages = stages, .pVertexInputState = &vi, .pInputAssemblyState = &ia, .pViewportState = &vp,
		.pRasterizationState = &rs, .pMultisampleState = &ms_state, .pDepthStencilState = &ds, .pColorBlendState = &cb, .pDynamicState = &dyn,
		.layout = layout, .renderPass = rp };
	VkPipeline p;
	const double t = now_ms();
	CK(vkCreateGraphicsPipelines(dev, cache, 1, &ci, NULL, &p));
	*ms = now_ms() - t;
	vkDestroyShaderModule(dev, vs, NULL);
	vkDestroyShaderModule(dev, fs, NULL);
	vkDestroyPipelineLayout(dev, layout, NULL);
	vkDestroyRenderPass(dev, rp, NULL);
	vkDestroyPipelineCache(dev, cache, NULL);
	memset(stages, 0xff, sizeof(stages));
	memset(&att, 0, sizeof(att));
	memset(&ci, 0xff, sizeof(ci));
	memset(name, 'x', sizeof(name) - 1);
	entry.offset = 1000;
	value = -1;
	scissor.extent.width = 0;
	return p;
}

static VkPipeline compute(uint32_t seed, double *ms)
{
	VkShaderModule m = module("comp");
	float value = (float)seed;
	VkSpecializationMapEntry entry = { 0, 0, 4 };
	VkSpecializationInfo spec = { 1, &entry, 4, &value };
	VkComputePipelineCreateInfo ci = { VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO, .stage = {
		VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_COMPUTE_BIT, .module = m,
		.pName = "main", .pSpecializationInfo = &spec }, .layout = buf_pl };
	VkPipeline p;
	const double t = now_ms();
	CK(vkCreateComputePipelines(dev, VK_NULL_HANDLE, 1, &ci, NULL, &p));
	*ms = now_ms() - t;
	vkDestroyShaderModule(dev, m, NULL);
	return p;
}

static uint32_t memory_type(uint32_t bits, VkMemoryPropertyFlags flags)
{
	VkPhysicalDeviceMemoryProperties mp;
	vkGetPhysicalDeviceMemoryProperties(pd, &mp);
	for (uint32_t i = 0; i < mp.memoryTypeCount; i++)
		if ((bits & (1u << i)) && (mp.memoryTypes[i].propertyFlags & flags) == flags) return i;
	REQUIRE(false, "no memory type");
}

static VkImageView image(uint32_t size, VkImageUsageFlags usage, VkImage *img)
{
	const bool depth = usage & VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT;
	const VkFormat format = depth ? VK_FORMAT_D32_SFLOAT : VK_FORMAT_R8G8B8A8_UNORM;
	CK(vkCreateImage(dev, &(VkImageCreateInfo){ VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, .imageType = VK_IMAGE_TYPE_2D,
		.format = format, .extent = { size, size, 1 }, .mipLevels = 1, .arrayLayers = 1,
		.samples = VK_SAMPLE_COUNT_1_BIT, .usage = usage }, NULL, img));
	VkMemoryRequirements mr;
	vkGetImageMemoryRequirements(dev, *img, &mr);
	VkDeviceMemory mem;
	CK(vkAllocateMemory(dev, &(VkMemoryAllocateInfo){ VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .allocationSize = mr.size,
		.memoryTypeIndex = memory_type(mr.memoryTypeBits, 0) }, NULL, &mem));
	CK(vkBindImageMemory(dev, *img, mem, 0));
	VkImageView v;
	CK(vkCreateImageView(dev, &(VkImageViewCreateInfo){ VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO, .image = *img,
		.viewType = VK_IMAGE_VIEW_TYPE_2D, .format = format,
		.subresourceRange = { depth ? VK_IMAGE_ASPECT_DEPTH_BIT : VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 } }, NULL, &v));
	return v;
}

static void submit(VkCommandBuffer cmd)
{
	CK(vkQueueSubmit(queue, 1, &(VkSubmitInfo){ VK_STRUCTURE_TYPE_SUBMIT_INFO, .commandBufferCount = 1,
		.pCommandBuffers = &cmd }, VK_NULL_HANDLE));
}

static void barrier(VkCommandBuffer cmd)
{
	VkMemoryBarrier b = { VK_STRUCTURE_TYPE_MEMORY_BARRIER, .srcAccessMask = VK_ACCESS_MEMORY_WRITE_BIT,
		.dstAccessMask = VK_ACCESS_MEMORY_READ_BIT | VK_ACCESS_MEMORY_WRITE_BIT };
	vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, 0, 1, &b, 0, NULL, 0, NULL);
}

/* A command buffer with a draw */
static void frame(VkCommandBuffer cmd, VkRenderPass rp, VkFramebuffer fb, VkPipeline p, VkDescriptorSet set)
{
	CK(vkBeginCommandBuffer(cmd, &(VkCommandBufferBeginInfo){ VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
		.flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT }));
	vkCmdBeginRenderPass(cmd, &(VkRenderPassBeginInfo){ VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO, .renderPass = rp,
		.framebuffer = fb, .renderArea.extent = { 1, 1 }, .clearValueCount = 1, .pClearValues =
		&(VkClearValue){ .color.float32 = { 0, 0, 0, 0 } } }, VK_SUBPASS_CONTENTS_INLINE);
	vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, p);
	vkCmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, tex_pl, 0, 1, &set, 0, NULL);
	vkCmdSetViewport(cmd, 0, 1, &(VkViewport){ 0, 0, 1, 1, 0, 1 });
	vkCmdPushConstants(cmd, tex_pl, VK_SHADER_STAGE_ALL, 0, 4, &(float){ 0 });
	vkCmdDraw(cmd, 3, 1, 0, 0);
	vkCmdEndRenderPass(cmd);
	CK(vkEndCommandBuffer(cmd));
	submit(cmd);
	CK(vkQueueWaitIdle(queue));
}

/* Freed memory reads as 0x41 from then on (never given back) */
static void *VKAPI_PTR poison_alloc(void *user, size_t size, size_t align, VkSystemAllocationScope scope)
{
	(void)user, (void)scope;
	align = align < 16 ? 16 : align;
	char *p = aligned_alloc(align, (align + size + align - 1) / align * align);
	*(size_t *)p = size;
	return p + align;
}

static void VKAPI_PTR poison_free(void *user, void *p)
{
	(void)user;
	/* Samplers and conversions have an alignment of at most 16 */
	if (p) memset(p, 0x41, *(size_t *)((char *)p - 16));
}

static void *VKAPI_PTR poison_realloc(void *user, void *p, size_t size, size_t align, VkSystemAllocationScope scope)
{
	(void)user, (void)p, (void)size, (void)align, (void)scope;
	return NULL;
}

static const VkAllocationCallbacks poison = { .pfnAllocation = poison_alloc, .pfnReallocation = poison_realloc,
	.pfnFree = poison_free };

int main(int argc, char **argv)
{
	if (argc != 3) return 2;
	setbuf(stdout, NULL);
	dir = argv[1];
	const bool async = !strcmp(argv[2], "async");
	salt = (uint32_t)time(NULL) % 100000u * 32u;
	VkInstance inst;
	CK(vkCreateInstance(&(VkInstanceCreateInfo){ VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo =
		&(VkApplicationInfo){ VK_STRUCTURE_TYPE_APPLICATION_INFO, .apiVersion = VK_API_VERSION_1_3 } }, NULL, &inst));
	uint32_t n = 1;
	CK(vkEnumeratePhysicalDevices(inst, &n, &pd));
	float prio = 1;
	VkPhysicalDeviceVulkan11Features f11 = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_1_FEATURES,
		.samplerYcbcrConversion = VK_TRUE };
	VkPhysicalDeviceVulkan12Features f12 = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES, .pNext = &f11, .samplerFilterMinmax = VK_TRUE,
		.descriptorIndexing = VK_TRUE, .descriptorBindingSampledImageUpdateAfterBind = VK_TRUE };
	VkPhysicalDeviceFeatures2 f2 = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2, .pNext = &f12,
		.features.fragmentStoresAndAtomics = VK_TRUE };
	CK(vkCreateDevice(pd, &(VkDeviceCreateInfo){ VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, .pNext = &f2,
		.queueCreateInfoCount = 1, .pQueueCreateInfos = &(VkDeviceQueueCreateInfo){
			VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, .queueCount = 1, .pQueuePriorities = &prio } }, NULL, &dev));
	vkGetDeviceQueue(dev, 0, 0, &queue);
	CK(vkCreateDescriptorSetLayout(dev, &(VkDescriptorSetLayoutCreateInfo){
		VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO, .bindingCount = 1, .pBindings = &(VkDescriptorSetLayoutBinding){
			0, VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, 4, VK_SHADER_STAGE_ALL } }, NULL, &tex_layout));
	CK(vkCreateDescriptorSetLayout(dev, &(VkDescriptorSetLayoutCreateInfo){
		VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO, .bindingCount = 1, .pBindings = &(VkDescriptorSetLayoutBinding){
			0, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1, VK_SHADER_STAGE_ALL } }, NULL, &buf_layout));
	tex_pl = pipeline_layout(tex_layout);
	buf_pl = pipeline_layout(buf_layout);
	CK(vkCreateCommandPool(dev, &(VkCommandPoolCreateInfo){ VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
		.flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT }, NULL, &pool));
	VkCommandBuffer cmds[2];
	CK(vkAllocateCommandBuffers(dev, &(VkCommandBufferAllocateInfo){ VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
		.commandPool = pool, .commandBufferCount = 2 }, cmds));
	VkCommandBuffer once = cmds[0], reusable = cmds[1];

	VkImage tex, target;
	VkImageView tex_view = image(1, VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT, &tex);
	VkImageView view = image(1, VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT, &target);
	VkRenderPass rp = render_pass();
	VkFramebuffer fb;
	CK(vkCreateFramebuffer(dev, &(VkFramebufferCreateInfo){ VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO, .renderPass = rp,
		.attachmentCount = 1, .pAttachments = &view, .width = 1, .height = 1, .layers = 1 }, NULL, &fb));
	VkBuffer buf;
	CK(vkCreateBuffer(dev, &(VkBufferCreateInfo){ VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, .size = 1024, .usage =
		VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_INDIRECT_BUFFER_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT }, NULL, &buf));
	VkMemoryRequirements mr;
	vkGetBufferMemoryRequirements(dev, buf, &mr);
	VkDeviceMemory mem;
	CK(vkAllocateMemory(dev, &(VkMemoryAllocateInfo){ VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .allocationSize = mr.size,
		.memoryTypeIndex = memory_type(mr.memoryTypeBits, VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT) },
		NULL, &mem));
	CK(vkBindBufferMemory(dev, buf, mem, 0));
	/* The same memory */
	VkBuffer plain;
	CK(vkCreateBuffer(dev, &(VkBufferCreateInfo){ VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, .size = 1024, .usage =
		VK_BUFFER_USAGE_STORAGE_BUFFER_BIT }, NULL, &plain));
	CK(vkBindBufferMemory(dev, plain, mem, 0));
	uint32_t *map;
	CK(vkMapMemory(dev, mem, 0, VK_WHOLE_SIZE, 0, (void **)&map));
	memset(map, 0, 1024);
	VkSampler sampler;
	CK(vkCreateSampler(dev, &(VkSamplerCreateInfo){ VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO }, NULL, &sampler));
	VkDescriptorPoolSize sizes[2] = { { VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, 4 }, { VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 3 } };
	VkDescriptorPool dp;
	CK(vkCreateDescriptorPool(dev, &(VkDescriptorPoolCreateInfo){ VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO, .maxSets = 4,
		.poolSizeCount = 2, .pPoolSizes = sizes }, NULL, &dp));
	VkDescriptorSetLayout dsls[4] = { tex_layout, buf_layout, buf_layout, buf_layout };
	VkDescriptorSet sets[4];
	CK(vkAllocateDescriptorSets(dev, &(VkDescriptorSetAllocateInfo){ VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO,
		.descriptorPool = dp, .descriptorSetCount = 4, .pSetLayouts = dsls }, sets));
	VkDescriptorImageInfo ii[4];
	for (unsigned k = 0; k < 4; k++) ii[k] = (VkDescriptorImageInfo){ sampler, tex_view, VK_IMAGE_LAYOUT_GENERAL };
	VkDescriptorBufferInfo bi = { buf, 0, 64 }, bi2 = { buf, 256, 64 }, bi3 = { plain, 0, 64 };
	VkWriteDescriptorSet writes[4] = {
		{ VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = sets[0], .descriptorCount = 4,
		  .descriptorType = VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, .pImageInfo = ii },
		{ VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = sets[1], .descriptorCount = 1,
		  .descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, .pBufferInfo = &bi },
		{ VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = sets[2], .descriptorCount = 1,
		  .descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, .pBufferInfo = &bi2 },
		{ VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = sets[3], .descriptorCount = 1,
		  .descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, .pBufferInfo = &bi3 } };
	vkUpdateDescriptorSets(dev, 4, writes, 0, NULL);

	/* The texture is 0x80; the device has submitted from here on */
	const VkCommandBufferBeginInfo begin_once = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
		.flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT };
	const VkImageSubresourceRange color = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 };
	CK(vkBeginCommandBuffer(once, &begin_once));
	VkImageMemoryBarrier ib = { VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER, .dstAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT,
		.newLayout = VK_IMAGE_LAYOUT_GENERAL, .srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
		.dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED, .image = tex, .subresourceRange = color };
	vkCmdPipelineBarrier(once, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 0, NULL, 0, NULL, 1, &ib);
	vkCmdClearColorImage(once, tex, VK_IMAGE_LAYOUT_GENERAL, &(VkClearColorValue){ .float32 = { 0.5f, 0.5f, 0.5f, 1 } }, 1, &color);
	barrier(once);
	CK(vkEndCommandBuffer(once));
	submit(once);
	CK(vkQueueWaitIdle(queue));

	/* The target has been drawn to before: what is left out below is what every frame draws */
	double ms;
	{
		VkPipeline q = graphics("frag", tex_layout, 24, &ms);
		frame(once, rp, fb, q, sets[0]);
		vkDestroyPipeline(dev, q, NULL);
	}

	/* 1. Creating returns at once */
	VkPipeline p[PIPELINES];
	double longest = 0, sum = 0;
	for (uint32_t i = 0; i < PIPELINES; i++) {
		p[i] = graphics("frag", tex_layout, i, &ms);
		sum += ms;
		if (ms > longest) longest = ms;
	}
	printf("     created %u pipelines in %.1f ms, longest %.1f ms\n", PIPELINES, sum, longest);
	REQUIRE(!async || longest < AT_ONCE_MS, "vkCreateGraphicsPipelines took %.1f ms", longest);

	/* 2. So does recording and submitting draws with them; every pipeline's draw appears. map[32 + i]: pixel */
	for (unsigned pass = 0; pass < 2; pass++) {
		VkCommandBuffer cmd = pass ? reusable : once;
		const uint32_t first = pass * PIPELINES / 2, count = PIPELINES / 2;
		unsigned frames = 0, there = 0, first_there = 0;
		longest = 0;
		for (const double start = now_ms(); there < count; frames++) {
			REQUIRE(now_ms() - start < 60000, "%u of %u draws after 60 s", there, count);
			memset(&map[32], 0, count * 4);
			const double t = now_ms();
			if (!pass || !frames) {
				CK(vkBeginCommandBuffer(cmd, pass ? &(VkCommandBufferBeginInfo){ VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO }
				                                  : &begin_once));
				for (uint32_t i = 0; i < count; i++) {
					vkCmdBeginRenderPass(cmd, &(VkRenderPassBeginInfo){ VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO, .renderPass = rp,
						.framebuffer = fb, .renderArea.extent = { 1, 1 }, .clearValueCount = 1, .pClearValues =
						&(VkClearValue){ .color.float32 = { 0, 0, 0, 0 } } }, VK_SUBPASS_CONTENTS_INLINE);
					vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, p[first + i]);
					vkCmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, tex_pl, 0, 1, &sets[0], 0, NULL);
					vkCmdSetViewport(cmd, 0, 1, &(VkViewport){ 0, 0, 1, 1, 0, 1 });
					vkCmdPushConstants(cmd, tex_pl, VK_SHADER_STAGE_ALL, 0, 4, &(float){ 0 });
					vkCmdDraw(cmd, 3, 1, 0, 0);
					vkCmdEndRenderPass(cmd);
					barrier(cmd);
					vkCmdCopyImageToBuffer(cmd, target, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, buf, 1, &(VkBufferImageCopy){
						.bufferOffset = (32 + i) * 4, .imageSubresource = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1 }, .imageExtent = { 1, 1, 1 } });
					barrier(cmd);
				}
				CK(vkEndCommandBuffer(cmd));
			}
			submit(cmd);
			ms = now_ms() - t;
			if (ms > longest) longest = ms;
			CK(vkQueueWaitIdle(queue));
			there = 0;
			for (uint32_t i = 0; i < count; i++) {
				const uint32_t red = map[32 + i] & 0xff;
				REQUIRE(!map[32 + i] || (red >= 0x7f && red <= 0x81), "pixel %u is %08x", i, map[32 + i]);
				there += map[32 + i] != 0;
			}
			if (!frames) first_there = there;
			nanosleep(&(struct timespec){ .tv_nsec = 8000000 }, NULL);
		}
		printf("     %s: %u of %u draws in the first submission, all after %u; longest record and submit %.1f ms\n",
			pass ? "reusable" : "one-time", first_there, count, frames, longest);
		REQUIRE(async || first_there == count, "async off, but a draw was left out");
		REQUIRE(!async || longest < AT_ONCE_MS, "recording took %.1f ms", longest);
	}

	/* 3. A draw may be the only one an image ever gets. The first submission has the first draws to a color image without
	 * depth, though their pipelines were just created, also after a pass that only cleared it; those of later command
	 * buffers, and those with depth, are left out. map[32]: pixel */
	for (unsigned step = 0; step < 4; step++) {
		static const char *const names[] = { "first draw to an image", "first draw after a clear", "later draw",
			"first draw with depth" };
		const bool once_only = step < 2;
		static VkFramebuffer dst_fb;
		static VkImage dst;
		static VkRenderPass dst_rp;
		with_depth = step == 3;
		if (step != 2) { /* 2: the image of 1 */
			VkImage depth;
			VkImageView views[2] = {
				image(1, VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT, &dst) };
			if (with_depth) views[1] = image(1, VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT, &depth);
			dst_rp = render_pass();
			CK(vkCreateFramebuffer(dev, &(VkFramebufferCreateInfo){ VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO,
				.renderPass = dst_rp, .attachmentCount = with_depth ? 2 : 1, .pAttachments = views, .width = 1, .height = 1,
				.layers = 1 }, NULL, &dst_fb));
		}
		VkPipeline q = VK_NULL_HANDLE;
		map[32] = 0;
		double took = 0;
		for (unsigned draws = step == 1 ? 0 : 1; draws < 2; draws++) {
			if (draws) q = graphics("frag", tex_layout, 20 + step, &ms);
			const double t = now_ms();
			CK(vkBeginCommandBuffer(once, &begin_once));
			vkCmdBeginRenderPass(once, &(VkRenderPassBeginInfo){ VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO, .renderPass = dst_rp,
				.framebuffer = dst_fb, .renderArea.extent = { 1, 1 }, .clearValueCount = 2, .pClearValues =
				(VkClearValue[2]){ { .color.float32 = { 0, 0, 0, 0 } }, { .depthStencil.depth = 1 } } },
				VK_SUBPASS_CONTENTS_INLINE);
			if (draws) {
				vkCmdBindPipeline(once, VK_PIPELINE_BIND_POINT_GRAPHICS, q);
				vkCmdBindDescriptorSets(once, VK_PIPELINE_BIND_POINT_GRAPHICS, tex_pl, 0, 1, &sets[0], 0, NULL);
				vkCmdSetViewport(once, 0, 1, &(VkViewport){ 0, 0, 1, 1, 0, 1 });
				vkCmdPushConstants(once, tex_pl, VK_SHADER_STAGE_ALL, 0, 4, &(float){ 0 });
				vkCmdDraw(once, 3, 1, 0, 0);
			}
			vkCmdEndRenderPass(once);
			barrier(once);
			vkCmdCopyImageToBuffer(once, dst, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, buf, 1, &(VkBufferImageCopy){
				.bufferOffset = 128, .imageSubresource = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1 }, .imageExtent = { 1, 1, 1 } });
			barrier(once);
			CK(vkEndCommandBuffer(once));
			submit(once);
			took = now_ms() - t;
			CK(vkQueueWaitIdle(queue));
		}
		printf("     %s: %s; record and submit %.1f ms\n", names[step], map[32] ? "there" : "left out", took);
		REQUIRE(map[32] || (async && !once_only), "%s: it was left out for good", names[step]);
		REQUIRE(!async || once_only || took < AT_ONCE_MS, "%s: recording took %.1f ms", names[step], took);
		vkDestroyPipeline(dev, q, NULL);
	}
	with_depth = false;
	/* 4. A dispatch without rendering is read back: right at once (into a buffer that cannot have arguments) */
	VkPipeline cs = compute(7, &ms);
	REQUIRE(!async || ms < AT_ONCE_MS, "vkCreateComputePipelines took %.1f ms", ms);
	CK(vkBeginCommandBuffer(once, &begin_once));
	vkCmdBindPipeline(once, VK_PIPELINE_BIND_POINT_COMPUTE, cs);
	vkCmdBindDescriptorSets(once, VK_PIPELINE_BIND_POINT_COMPUTE, buf_pl, 0, 1, &sets[3], 0, NULL);
	vkCmdPushConstants(once, buf_pl, VK_SHADER_STAGE_ALL, 0, 4, &(float){ 0 });
	vkCmdDispatch(once, 1, 1, 1);
	barrier(once);
	CK(vkEndCommandBuffer(once));
	submit(once);
	CK(vkQueueWaitIdle(queue));
	REQUIRE(map[0] == 42 && map[1] == 7, "dispatch wrote %u, %u", map[0], map[1]);

	/* 5. A draw that writes an indirect draw's arguments: the indirect draw must have them, or be left out with it. Same
	 * for a dispatch. The buffer has arguments of an earlier frame, which count
	 * the instances (or groups) double: nothing may run with those. */
	VkPipeline writers[2], producers[2];
	for (unsigned step = 0; step < 2; step++) {
		/* The driver leaves these out only between frames, and the wait above may have taken over a second */
		frame(once, rp, fb, p[0], sets[0]);
		/* Frames in order; a command buffer submitted before one that began earlier */
		if (step) {
			for (unsigned i = 0; i < 2; i++) {
				CK(vkBeginCommandBuffer(cmds[i], &begin_once));
				vkCmdBindPipeline(cmds[i], VK_PIPELINE_BIND_POINT_COMPUTE, cs);
				vkCmdBindDescriptorSets(cmds[i], VK_PIPELINE_BIND_POINT_COMPUTE, buf_pl, 0, 1, &sets[2], 0, NULL);
				vkCmdPushConstants(cmds[i], buf_pl, VK_SHADER_STAGE_ALL, 0, 4, &(float){ 0 });
				vkCmdDispatch(cmds[i], 1, 1, 1);
				CK(vkEndCommandBuffer(cmds[i]));
			}
			submit(cmds[1]);
			submit(cmds[0]);
			CK(vkQueueWaitIdle(queue));
		}
		const bool leaves_out = async && !step;
		VkPipeline writer = writers[step] = graphics("write", buf_layout, 30 + step, &ms);
		REQUIRE(!async || ms < AT_ONCE_MS, "creating the writer took %.1f ms", ms);
		unsigned frames = 0, without = 0;
		longest = 0;
		for (bool there = false; !there; frames++) {
			memset(map, 0, 64);
			map[0] = 3;
			map[1] = 2;
			map[32] = 0;
			const double t = now_ms();
			REQUIRE(frames < 5000, "no indirect draw in %u frames", frames);
			CK(vkBeginCommandBuffer(once, &begin_once));
			for (unsigned i = 0; i < 2; i++) {
				vkCmdBeginRenderPass(once, &(VkRenderPassBeginInfo){ VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO, .renderPass = rp,
					.framebuffer = fb, .renderArea.extent = { 1, 1 }, .clearValueCount = 1, .pClearValues =
					&(VkClearValue){ .color.float32 = { 0, 0, 0, 0 } } }, VK_SUBPASS_CONTENTS_INLINE);
				vkCmdBindPipeline(once, VK_PIPELINE_BIND_POINT_GRAPHICS, i ? p[0] : writer);
				vkCmdBindDescriptorSets(once, VK_PIPELINE_BIND_POINT_GRAPHICS, i ? tex_pl : buf_pl, 0, 1, &sets[!i], 0, NULL);
				vkCmdSetViewport(once, 0, 1, &(VkViewport){ 0, 0, 1, 1, 0, 1 });
				vkCmdPushConstants(once, i ? tex_pl : buf_pl, VK_SHADER_STAGE_ALL, 0, 4, &(float){ 0 });
				if (i) vkCmdDrawIndirect(once, buf, 0, 1, 16);
				else vkCmdDraw(once, 3, 1, 0, 0);
				vkCmdEndRenderPass(once);
				barrier(once);
			}
			vkCmdCopyImageToBuffer(once, target, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, buf, 1, &(VkBufferImageCopy){
				.bufferOffset = 128, .imageSubresource = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1 }, .imageExtent = { 1, 1, 1 } });
			barrier(once);
			CK(vkEndCommandBuffer(once));
			submit(once);
			ms = now_ms() - t;
			if (ms > longest) longest = ms;
			CK(vkQueueWaitIdle(queue));
			there = map[1] == 1;
			without += !there;
			REQUIRE(map[0] == 3 && (there || map[1] == 2) && there == !!map[32],
				"indirect arguments %u, %u, pixel %08x", map[0], map[1], map[32]);
			nanosleep(&(struct timespec){ .tv_nsec = 4000000 }, NULL);
		}
		printf("     indirect draw %u: left out of %u frames; longest record and submit %.1f ms\n", step, without, longest);
		REQUIRE(leaves_out || !without, "the writer was left out");
		REQUIRE(!leaves_out || longest < AT_ONCE_MS, "recording took %.1f ms", longest);

		VkPipeline producer = producers[step] = compute(8 + step, &ms);
		frames = without = 0;
		longest = 0;
		for (bool there = false; !there; frames++) {
			memset(map, 0, 512);
			map[0] = 1;
			map[1] = 2;
			map[2] = 1;
			const double t = now_ms();
			REQUIRE(frames < 5000, "no indirect dispatch in %u frames", frames);
			CK(vkBeginCommandBuffer(once, &begin_once));
			/* The frame's compute comes after rendering, or first in its command buffer */
			for (unsigned i = 0; i < 2; i++) {
				if (i == frames % 2) {
					vkCmdBeginRenderPass(once, &(VkRenderPassBeginInfo){ VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO, .renderPass = rp,
						.framebuffer = fb, .renderArea.extent = { 1, 1 }, .clearValueCount = 1, .pClearValues =
						&(VkClearValue){ .color.float32 = { 0, 0, 0, 0 } } }, VK_SUBPASS_CONTENTS_INLINE);
					vkCmdBindPipeline(once, VK_PIPELINE_BIND_POINT_GRAPHICS, p[0]);
					vkCmdBindDescriptorSets(once, VK_PIPELINE_BIND_POINT_GRAPHICS, tex_pl, 0, 1, &sets[0], 0, NULL);
					vkCmdSetViewport(once, 0, 1, &(VkViewport){ 0, 0, 1, 1, 0, 1 });
					vkCmdPushConstants(once, tex_pl, VK_SHADER_STAGE_ALL, 0, 4, &(float){ 0 });
					vkCmdDraw(once, 3, 1, 0, 0);
					vkCmdEndRenderPass(once);
					continue;
				}
				vkCmdPushConstants(once, buf_pl, VK_SHADER_STAGE_ALL, 0, 4, &(float){ 0 });
				vkCmdBindPipeline(once, VK_PIPELINE_BIND_POINT_COMPUTE, producer);
				vkCmdBindDescriptorSets(once, VK_PIPELINE_BIND_POINT_COMPUTE, buf_pl, 0, 1, &sets[1], 0, NULL);
				vkCmdDispatch(once, 1, 1, 1);
				barrier(once);
				vkCmdBindPipeline(once, VK_PIPELINE_BIND_POINT_COMPUTE, cs);
				vkCmdBindDescriptorSets(once, VK_PIPELINE_BIND_POINT_COMPUTE, buf_pl, 0, 1, &sets[2], 0, NULL);
				vkCmdDispatchIndirect(once, buf, 0);
				barrier(once);
			}
			CK(vkEndCommandBuffer(once));
			submit(once);
			ms = now_ms() - t;
			if (ms > longest) longest = ms;
			CK(vkQueueWaitIdle(queue));
			there = map[1] == 8 + step;
			without += !there;
			REQUIRE((there || map[1] == 2) && map[64] == (there ? 42 : 0), "dispatch arguments %u, %u, result %u", map[0], map[1], map[64]);
			nanosleep(&(struct timespec){ .tv_nsec = 4000000 }, NULL);
		}
		printf("     indirect dispatch %u: left out of %u frames; longest record and submit %.1f ms\n", step, without, longest);
		REQUIRE(leaves_out || !without, "the producer was left out");
		REQUIRE(!leaves_out || longest < AT_ONCE_MS, "recording took %.1f ms", longest);
	}

	/* 6. A set that can be updated after it is bound (DXVK's samplers) may get a sampler with a min/max reduction, which
	 * M1 and M2 emulate in a program of its own: that is the one to compile in advance. Once nothing compiles any more,
	 * the first frame has the draw. */
	{
		void (*activity)(uint32_t *, uint64_t *) = NULL;
		for (uint32_t i = 0; i < _dyld_image_count() && !activity; i++) {
			const char *base = strrchr(_dyld_get_image_name(i), '/');
			if (base && strstr(base, "libvulkan_kosmickrisp"))
				activity = dlsym(dlopen(_dyld_get_image_name(i), RTLD_NOLOAD | RTLD_LAZY), "steamac_kk_compile_activity");
		}
		REQUIRE(activity, "the driver's counters were not found");
		VkDescriptorSetLayout uab_layout;
		CK(vkCreateDescriptorSetLayout(dev, &(VkDescriptorSetLayoutCreateInfo){
			VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO, .pNext = &(VkDescriptorSetLayoutBindingFlagsCreateInfo){
				VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_BINDING_FLAGS_CREATE_INFO, .bindingCount = 1,
				.pBindingFlags = &(VkDescriptorBindingFlags){ VK_DESCRIPTOR_BINDING_UPDATE_AFTER_BIND_BIT } },
			.flags = VK_DESCRIPTOR_SET_LAYOUT_CREATE_UPDATE_AFTER_BIND_POOL_BIT,
			.bindingCount = 1, .pBindings = &(VkDescriptorSetLayoutBinding){
				0, VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, 4, VK_SHADER_STAGE_ALL } }, NULL, &uab_layout));
		VkPipelineLayout uab_pl = pipeline_layout(uab_layout);
		VkDescriptorPool uab_pool;
		CK(vkCreateDescriptorPool(dev, &(VkDescriptorPoolCreateInfo){ VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO,
			.flags = VK_DESCRIPTOR_POOL_CREATE_UPDATE_AFTER_BIND_BIT, .maxSets = 1, .poolSizeCount = 1, .pPoolSizes = sizes },
			NULL, &uab_pool));
		VkDescriptorSet uab_set;
		CK(vkAllocateDescriptorSets(dev, &(VkDescriptorSetAllocateInfo){ VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO,
			.descriptorPool = uab_pool, .descriptorSetCount = 1, .pSetLayouts = &uab_layout }, &uab_set));
		VkWriteDescriptorSet write = writes[0];
		write.dstSet = uab_set;
		vkUpdateDescriptorSets(dev, 1, &write, 0, NULL);
		VkPipeline q = graphics("frag", uab_layout, 9, &ms);
		uint32_t pending = 1;
		uint64_t done;
		for (const double start = now_ms(); pending; usleep(1000)) {
			activity(&pending, &done);
			REQUIRE(now_ms() - start < 60000, "%u programs still compile after 60 s", pending);
		}
		map[32] = 0;
		CK(vkBeginCommandBuffer(once, &begin_once));
		vkCmdBeginRenderPass(once, &(VkRenderPassBeginInfo){ VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO, .renderPass = rp,
			.framebuffer = fb, .renderArea.extent = { 1, 1 }, .clearValueCount = 1, .pClearValues =
			&(VkClearValue){ .color.float32 = { 0, 0, 0, 0 } } }, VK_SUBPASS_CONTENTS_INLINE);
		vkCmdBindPipeline(once, VK_PIPELINE_BIND_POINT_GRAPHICS, q);
		vkCmdBindDescriptorSets(once, VK_PIPELINE_BIND_POINT_GRAPHICS, uab_pl, 0, 1, &uab_set, 0, NULL);
		vkCmdSetViewport(once, 0, 1, &(VkViewport){ 0, 0, 1, 1, 0, 1 });
		vkCmdPushConstants(once, uab_pl, VK_SHADER_STAGE_ALL, 0, 4, &(float){ 0 });
		vkCmdDraw(once, 3, 1, 0, 0);
		vkCmdEndRenderPass(once);
		barrier(once);
		vkCmdCopyImageToBuffer(once, target, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, buf, 1, &(VkBufferImageCopy){
			.bufferOffset = 128, .imageSubresource = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1 }, .imageExtent = { 1, 1, 1 } });
		barrier(once);
		CK(vkEndCommandBuffer(once));
		submit(once);
		CK(vkQueueWaitIdle(queue));
		REQUIRE(map[32], "nothing compiles, but a draw with an update-after-bind set was left out: the other program was compiled");
		printf("     update-after-bind samplers: the program compiled in advance is the one drawn with\n");
		vkDestroyPipeline(dev, q, NULL);
		vkDestroyDescriptorPool(dev, uab_pool, NULL);
		vkDestroyPipelineLayout(dev, uab_pl, NULL);
		vkDestroyDescriptorSetLayout(dev, uab_layout, NULL);
	}

	/* 7. The application may destroy immutable samplers once nothing it does uses them; the pipelines are still compiling */
	{
		VkSamplerYcbcrConversion conversion;
		CK(vkCreateSamplerYcbcrConversion(dev, &(VkSamplerYcbcrConversionCreateInfo){
			VK_STRUCTURE_TYPE_SAMPLER_YCBCR_CONVERSION_CREATE_INFO, .format = VK_FORMAT_G8_B8R8_2PLANE_420_UNORM,
			.ycbcrModel = VK_SAMPLER_YCBCR_MODEL_CONVERSION_YCBCR_709, .ycbcrRange = VK_SAMPLER_YCBCR_RANGE_ITU_NARROW },
			&poison, &conversion));
		VkSampler immutable[4];
		for (unsigned k = 0; k < 4; k++)
			CK(vkCreateSampler(dev, &(VkSamplerCreateInfo){ VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO,
				.pNext = &(VkSamplerYcbcrConversionInfo){ VK_STRUCTURE_TYPE_SAMPLER_YCBCR_CONVERSION_INFO,
					.conversion = conversion },
				.addressModeU = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE, .addressModeV = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
				.addressModeW = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE }, &poison, &immutable[k]));
		VkDescriptorSetLayout layout;
		CK(vkCreateDescriptorSetLayout(dev, &(VkDescriptorSetLayoutCreateInfo){
			VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO, .bindingCount = 1,
			.pBindings = &(VkDescriptorSetLayoutBinding){ 0, VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, 4,
				VK_SHADER_STAGE_ALL, immutable } }, NULL, &layout));
		VkPipeline q[PIPELINES];
		for (uint32_t i = 0; i < PIPELINES; i++) q[i] = graphics("frag", layout, 28 + i, &ms);
		vkDestroyDescriptorSetLayout(dev, layout, NULL);
		for (unsigned k = 0; k < 4; k++) vkDestroySampler(dev, immutable[k], &poison);
		vkDestroySamplerYcbcrConversion(dev, conversion, &poison);
		if (async) sleep(2);
		for (uint32_t i = 0; i < PIPELINES; i++) vkDestroyPipeline(dev, q[i], NULL);
		printf("     immutable samplers destroyed while pipelines with them compile\n");
	}

	/* 8. Destroyed while they are created, by the application and with the device */
	for (uint32_t i = 0; i < 24; i++) {
		VkPipeline q = i % 6 == 5 ? compute(100 + i, &ms) : graphics("frag", tex_layout, 8 + i % 20, &ms);
		REQUIRE(!async || ms < AT_ONCE_MS, "creation %u took %.1f ms", i, ms);
		const double t = now_ms();
		vkDestroyPipeline(dev, q, NULL);
		ms = now_ms() - t;
		REQUIRE(!async || ms < AT_ONCE_MS, "vkDestroyPipeline took %.1f ms", ms);
	}
	for (uint32_t i = 0; i < PIPELINES; i++) vkDestroyPipeline(dev, p[i], NULL);
	vkDestroyPipeline(dev, cs, NULL);
	for (unsigned i = 0; i < 2; i++) vkDestroyPipeline(dev, writers[i], NULL);
	for (unsigned i = 0; i < 2; i++) vkDestroyPipeline(dev, producers[i], NULL);
	vkDestroyFramebuffer(dev, fb, NULL);
	vkDestroyRenderPass(dev, rp, NULL);
	vkDestroyDevice(dev, NULL);
	vkDestroyInstance(inst, NULL);
	printf("OK pipeline_async %s\n", argv[2]);
	return 0;
}
