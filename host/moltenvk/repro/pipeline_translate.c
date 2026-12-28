/*
 * Creation of graphics pipelines with large shaders. Counter-Strike 2 creates them on its render thread in the
 * middle of a match, up to 0.6 MB of MSL a stage: KosmicKrisp translated the VS, the FS and both again for its
 * min/max sampler emulation one after another on the ring thread, and frames took up to 2.6 s.
 *
 * Creates pipelines on one thread and prints how long each took, then on four threads at once. The first ones draw
 * with a plain sampler and with a MAX reduction one: both programs of a pipeline must sample as they should.
 *
 *   pipeline_translate <spv dir>
 */
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <vulkan/vulkan.h>

#define CK(x) do { VkResult r_ = (x); if (r_) { printf("FAIL %s = %d (line %d)\n", #x, r_, __LINE__); exit(1); } } while (0)
#define PIPELINES 8u

static VkPhysicalDevice pd;
static VkDevice dev;
static VkQueue queue;
static VkShaderModule vs, fs;
static VkPipelineLayout layout;

static double now_ms(void) { return (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e6; }

static VkShaderModule module(const char *dir, const char *name)
{
	char path[1024];
	snprintf(path, sizeof(path), "%s/%s", dir, name);
	FILE *f = fopen(path, "rb");
	if (!f) { printf("FAIL open %s\n", path); exit(1); }
	fseek(f, 0, SEEK_END);
	const long n = ftell(f);
	rewind(f);
	uint32_t *code = malloc((size_t)n);
	if (fread(code, 1, (size_t)n, f) != (size_t)n) { printf("FAIL read %s\n", path); exit(1); }
	fclose(f);
	VkShaderModule m;
	CK(vkCreateShaderModule(dev, &(VkShaderModuleCreateInfo){ VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO,
		.codeSize = (size_t)n, .pCode = code }, NULL, &m));
	free(code);
	return m;
}

static VkPipeline pipeline(float seed)
{
	VkSpecializationMapEntry entry = { 0, 0, 4 };
	VkSpecializationInfo spec = { 1, &entry, 4, &seed };
	VkPipelineShaderStageCreateInfo stages[2] = {
		{ VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_VERTEX_BIT, .module = vs,
		  .pName = "main", .pSpecializationInfo = &spec },
		{ VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_FRAGMENT_BIT, .module = fs,
		  .pName = "main", .pSpecializationInfo = &spec } };
	VkPipelineVertexInputStateCreateInfo vi = { VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO };
	VkPipelineInputAssemblyStateCreateInfo ia = { VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO,
		.topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST };
	VkViewport view = { 0, 0, 1, 1, 0, 1 };
	VkRect2D scissor = { { 0, 0 }, { 1, 1 } };
	VkPipelineViewportStateCreateInfo vp = { VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO,
		.viewportCount = 1, .pViewports = &view, .scissorCount = 1, .pScissors = &scissor };
	VkPipelineRasterizationStateCreateInfo rs = { VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO, .lineWidth = 1 };
	VkPipelineMultisampleStateCreateInfo ms = { VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO,
		.rasterizationSamples = VK_SAMPLE_COUNT_1_BIT };
	VkPipelineColorBlendAttachmentState att = { .colorWriteMask = 0xf };
	VkPipelineColorBlendStateCreateInfo cb = { VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO,
		.attachmentCount = 1, .pAttachments = &att };
	VkFormat format = VK_FORMAT_R8G8B8A8_UNORM;
	VkPipelineRenderingCreateInfo ri = { VK_STRUCTURE_TYPE_PIPELINE_RENDERING_CREATE_INFO, .colorAttachmentCount = 1,
		.pColorAttachmentFormats = &format };
	VkGraphicsPipelineCreateInfo ci = { VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO, .pNext = &ri, .stageCount = 2,
		.pStages = stages, .pVertexInputState = &vi, .pInputAssemblyState = &ia, .pViewportState = &vp,
		.pRasterizationState = &rs, .pMultisampleState = &ms, .pColorBlendState = &cb, .layout = layout };
	VkPipeline p;
	CK(vkCreateGraphicsPipelines(dev, VK_NULL_HANDLE, 1, &ci, NULL, &p));
	return p;
}

static void *create_some(void *arg)
{
	for (unsigned i = 0; i < 4; i++)
		vkDestroyPipeline(dev, pipeline(100.0f + (float)(uintptr_t)arg * 10.0f + (float)i), NULL);
	return NULL;
}

static uint32_t memory_type(uint32_t bits, VkMemoryPropertyFlags flags)
{
	VkPhysicalDeviceMemoryProperties mp;
	vkGetPhysicalDeviceMemoryProperties(pd, &mp);
	for (uint32_t i = 0; i < mp.memoryTypeCount; i++)
		if ((bits & (1u << i)) && (mp.memoryTypes[i].propertyFlags & flags) == flags) return i;
	printf("FAIL no memory type\n");
	exit(1);
}

static VkImageView image(uint32_t size, VkImageUsageFlags usage, VkImage *img)
{
	CK(vkCreateImage(dev, &(VkImageCreateInfo){ VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, .imageType = VK_IMAGE_TYPE_2D,
		.format = VK_FORMAT_R8G8B8A8_UNORM, .extent = { size, size, 1 }, .mipLevels = 1, .arrayLayers = 1,
		.samples = VK_SAMPLE_COUNT_1_BIT, .usage = usage }, NULL, img));
	VkMemoryRequirements mr;
	vkGetImageMemoryRequirements(dev, *img, &mr);
	VkDeviceMemory mem;
	CK(vkAllocateMemory(dev, &(VkMemoryAllocateInfo){ VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .allocationSize = mr.size,
		.memoryTypeIndex = memory_type(mr.memoryTypeBits, 0) }, NULL, &mem));
	CK(vkBindImageMemory(dev, *img, mem, 0));
	VkImageView v;
	CK(vkCreateImageView(dev, &(VkImageViewCreateInfo){ VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO, .image = *img,
		.viewType = VK_IMAGE_VIEW_TYPE_2D, .format = VK_FORMAT_R8G8B8A8_UNORM,
		.subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 } }, NULL, &v));
	return v;
}

static void barrier(VkCommandBuffer cmd, VkImage img, VkImageLayout from, VkImageLayout to)
{
	VkImageMemoryBarrier b = { VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER, .srcAccessMask = VK_ACCESS_MEMORY_WRITE_BIT,
		.dstAccessMask = VK_ACCESS_MEMORY_READ_BIT | VK_ACCESS_MEMORY_WRITE_BIT, .oldLayout = from, .newLayout = to,
		.srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED, .dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED, .image = img,
		.subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 } };
	vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, 0, 0, NULL, 0, NULL, 1, &b);
}

int main(int argc, char **argv)
{
	if (argc != 2) return 2;
	setbuf(stdout, NULL);
	VkInstance inst;
	CK(vkCreateInstance(&(VkInstanceCreateInfo){ VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo =
		&(VkApplicationInfo){ VK_STRUCTURE_TYPE_APPLICATION_INFO, .apiVersion = VK_API_VERSION_1_3 } }, NULL, &inst));
	uint32_t n = 1;
	CK(vkEnumeratePhysicalDevices(inst, &n, &pd));
	float prio = 1;
	VkPhysicalDeviceVulkan13Features f13 = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES, .dynamicRendering = VK_TRUE };
	VkPhysicalDeviceVulkan12Features f12 = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES, .pNext = &f13,
		.samplerFilterMinmax = VK_TRUE };
	CK(vkCreateDevice(pd, &(VkDeviceCreateInfo){ VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, .pNext = &f12,
		.queueCreateInfoCount = 1, .pQueueCreateInfos = &(VkDeviceQueueCreateInfo){
			VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, .queueCount = 1, .pQueuePriorities = &prio } }, NULL, &dev));
	vkGetDeviceQueue(dev, 0, 0, &queue);
	vs = module(argv[1], "vert.spv");
	fs = module(argv[1], "frag.spv");
	VkDescriptorSetLayout dsl;
	CK(vkCreateDescriptorSetLayout(dev, &(VkDescriptorSetLayoutCreateInfo){
		VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO, .bindingCount = 1, .pBindings = &(VkDescriptorSetLayoutBinding){
			0, VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, 4, VK_SHADER_STAGE_FRAGMENT_BIT } }, NULL, &dsl));
	VkPushConstantRange range = { VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT, 0, 4 };
	CK(vkCreatePipelineLayout(dev, &(VkPipelineLayoutCreateInfo){ VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO,
		.setLayoutCount = 1, .pSetLayouts = &dsl, .pushConstantRangeCount = 1, .pPushConstantRanges = &range }, NULL, &layout));

	VkPipeline p[PIPELINES];
	double sum = 0, longest = 0;
	for (uint32_t i = 0; i < PIPELINES; i++) {
		const double t = now_ms();
		p[i] = pipeline((float)i);
		const double ms = now_ms() - t;
		sum += ms;
		if (ms > longest) longest = ms;
	}
	printf("pipeline_translate: %u pipelines, %.1f ms each, longest %.1f ms\n", PIPELINES, sum / PIPELINES, longest);

	/* A 2x2 texture sampled in the middle: the average of its texels, or their maximum */
	VkImage tex, target;
	VkImageView tex_view = image(2, VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT, &tex);
	VkImageView view = image(1, VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT, &target);
	VkBuffer buf;
	CK(vkCreateBuffer(dev, &(VkBufferCreateInfo){ VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, .size = 256,
		.usage = VK_BUFFER_USAGE_TRANSFER_SRC_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT }, NULL, &buf));
	VkMemoryRequirements mr;
	vkGetBufferMemoryRequirements(dev, buf, &mr);
	VkDeviceMemory mem;
	CK(vkAllocateMemory(dev, &(VkMemoryAllocateInfo){ VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .allocationSize = mr.size,
		.memoryTypeIndex = memory_type(mr.memoryTypeBits, VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT) },
		NULL, &mem));
	CK(vkBindBufferMemory(dev, buf, mem, 0));
	uint32_t *map;
	CK(vkMapMemory(dev, mem, 0, VK_WHOLE_SIZE, 0, (void **)&map));
	map[0] = 0xff000000u; map[1] = 0xff000050u; map[2] = 0xff0000a0u; map[3] = 0xff0000f0u;
	VkDescriptorPool dp;
	CK(vkCreateDescriptorPool(dev, &(VkDescriptorPoolCreateInfo){ VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO, .maxSets = 2,
		.poolSizeCount = 1, .pPoolSizes = &(VkDescriptorPoolSize){ VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, 8 } }, NULL, &dp));
	VkCommandPool pool;
	CK(vkCreateCommandPool(dev, &(VkCommandPoolCreateInfo){ VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
		.flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT }, NULL, &pool));
	VkCommandBuffer cmd;
	CK(vkAllocateCommandBuffers(dev, &(VkCommandBufferAllocateInfo){ VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
		.commandPool = pool, .commandBufferCount = 1 }, &cmd));
	for (uint32_t i = 0; i < 4; i++) {
		const VkBool32 max = i % 2;
		VkSamplerReductionModeCreateInfo mode = { VK_STRUCTURE_TYPE_SAMPLER_REDUCTION_MODE_CREATE_INFO,
			.reductionMode = VK_SAMPLER_REDUCTION_MODE_MAX };
		VkSampler sampler;
		CK(vkCreateSampler(dev, &(VkSamplerCreateInfo){ VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO, .pNext = max ? &mode : NULL,
			.magFilter = VK_FILTER_LINEAR, .minFilter = VK_FILTER_LINEAR }, NULL, &sampler));
		VkDescriptorSet set;
		if (i < 2) {
			CK(vkAllocateDescriptorSets(dev, &(VkDescriptorSetAllocateInfo){ VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO,
				.descriptorPool = dp, .descriptorSetCount = 1, .pSetLayouts = &dsl }, &set));
		} else {
			CK(vkResetDescriptorPool(dev, dp, 0));
			CK(vkAllocateDescriptorSets(dev, &(VkDescriptorSetAllocateInfo){ VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO,
				.descriptorPool = dp, .descriptorSetCount = 1, .pSetLayouts = &dsl }, &set));
		}
		VkDescriptorImageInfo ii[4];
		for (unsigned k = 0; k < 4; k++)
			ii[k] = (VkDescriptorImageInfo){ sampler, tex_view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL };
		vkUpdateDescriptorSets(dev, 1, &(VkWriteDescriptorSet){ VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = set,
			.descriptorCount = 4, .descriptorType = VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, .pImageInfo = ii }, 0, NULL);
		/* Without ONE_TIME_SUBMIT and until the pixel is there: a draw is left out while its program compiles */
		uint32_t got = 0;
		const uint32_t want = max ? 0xf0 : 0x78;
		for (int tries = 0; tries < 600; tries++) {
			map[32] = 0;
			CK(vkBeginCommandBuffer(cmd, &(VkCommandBufferBeginInfo){ VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO }));
			barrier(cmd, tex, VK_IMAGE_LAYOUT_UNDEFINED, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL);
			vkCmdCopyBufferToImage(cmd, buf, tex, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, &(VkBufferImageCopy){
				.imageSubresource = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1 }, .imageExtent = { 2, 2, 1 } });
			barrier(cmd, tex, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL);
			barrier(cmd, target, VK_IMAGE_LAYOUT_UNDEFINED, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL);
			VkRenderingAttachmentInfo att = { VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO, .imageView = view,
				.imageLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL, .loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR };
			vkCmdBeginRendering(cmd, &(VkRenderingInfo){ VK_STRUCTURE_TYPE_RENDERING_INFO, .renderArea.extent = { 1, 1 },
				.layerCount = 1, .colorAttachmentCount = 1, .pColorAttachments = &att });
			vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, p[i / 2]);
			vkCmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, layout, 0, 1, &set, 0, NULL);
			const float zero = 0;
			vkCmdPushConstants(cmd, layout, range.stageFlags, 0, 4, &zero);
			vkCmdDraw(cmd, 3, 1, 0, 0);
			vkCmdEndRendering(cmd);
			barrier(cmd, target, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL);
			vkCmdCopyImageToBuffer(cmd, target, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, buf, 1, &(VkBufferImageCopy){
				.bufferOffset = 128, .imageSubresource = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1 }, .imageExtent = { 1, 1, 1 } });
			CK(vkEndCommandBuffer(cmd));
			CK(vkQueueSubmit(queue, 1, &(VkSubmitInfo){ VK_STRUCTURE_TYPE_SUBMIT_INFO, .commandBufferCount = 1,
				.pCommandBuffers = &cmd }, VK_NULL_HANDLE));
			CK(vkQueueWaitIdle(queue));
			got = map[32];
			if (got) break;
			nanosleep(&(struct timespec){ .tv_nsec = 50000000 }, NULL);
		}
		const int diff = (int)(got & 0xff) - (int)want;
		if (!(got >> 24) || diff < -1 || diff > 1) {
			printf("FAIL pipeline %u %s sampler: %08x, want red %02x\n", i / 2, max ? "MAX" : "plain", got, want);
			return 1;
		}
		vkDestroySampler(dev, sampler, NULL);
	}

	const double t = now_ms();
	pthread_t thread[4];
	for (uintptr_t i = 0; i < 4; i++) pthread_create(&thread[i], NULL, create_some, (void *)i);
	for (unsigned i = 0; i < 4; i++) pthread_join(thread[i], NULL);
	printf("OK pipeline_translate: both programs sample right; 16 more on 4 threads in %.0f ms\n", now_ms() - t);
	for (uint32_t i = 0; i < PIPELINES; i++) vkDestroyPipeline(dev, p[i], NULL);
	vkDeviceWaitIdle(dev);
	vkDestroyDevice(dev, NULL);
	vkDestroyInstance(inst, NULL);
	return 0;
}
