/* KosmicKrisp 0164, 0166, 0183 and 0184.
 * loop_registers: a value carried from one iteration to the next keeps its place, also when it is first written
 *   inside the loop: 0166 declares MSL registers where they are used. Once more from a module that leaves the buffer
 *   out of its entry point's interface, which is invalid but common (0183).
 * msaa_helper: small triangles in a render pass without attachments, as Godot 4 bins its lights. Invocations wait for
 *   the ballot of their group in a loop that helpers skip; with 4 samples Metal left some out of their own ballot.
 * interlock: 1000 triangles over every pixel add to a buffer and an image without atomics, in order (rasterizer
 *   ordered views; 0184). Without the interlock every pixel is wrong. Per pixel with 4 samples does not work: Metal
 *   runs a fragment shader that writes memory once a sample then.
 * Usage: shader_lanes <spv dir> */
#include <stdint.h>
#include "shader_test.h"

enum { SIZE = 512, TRIANGLES = 48 * 48, LAYERS = 1000 };

static VkDescriptorSet set;
static VkPipelineLayout layout;
static uint32_t *data;
static VkImage image;
static VkBuffer image_copy;
static uint32_t *texels;

static VkPipelineShaderStageCreateInfo stage(const char *dir, const char *name, VkShaderStageFlagBits bit)
{
	char path[4096];
	snprintf(path, sizeof(path), "%s/%s.spv", dir, name);
	return (VkPipelineShaderStageCreateInfo){ VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = bit, .module = module(path), .pName = "main" };
}

static int loops(const char *dir, const char *shader)
{
	const uint32_t rounds = 9, steps = 4, start = 11;
	VkComputePipelineCreateInfo ci = { VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO, .stage = stage(dir, shader, VK_SHADER_STAGE_COMPUTE_BIT), .layout = layout };
	VkPipeline p;
	CK(vkCreateComputePipelines(dev, VK_NULL_HANDLE, 1, &ci, NULL, &p));
	memcpy(data, (uint32_t[6]){ rounds, steps, start }, 24);
	VkCommandBuffer cmd = begin();
	vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, p);
	vkCmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, layout, 0, 1, &set, 0, NULL);
	vkCmdDispatch(cmd, 1, 1, 1);
	submit(cmd);
	uint32_t a = start, b = start, c = start + 3, total = 0, sum = 0;
	for (uint32_t i = 0; i < rounds; i++) {
		a = a * 7 + i;
		if (i)
			b = b * 5 + i;
		total ^= b;
		for (uint32_t j = 0; j < steps; j++) {
			sum += c;
			c = c * 3 + i * steps + j;
		}
	}
	const int ok = data[3] == a && data[4] == total && data[5] == sum;
	printf("%s values carried by loops, %s: %u/%u/%u, expected %u/%u/%u\n", ok ? "OK" : "FAIL", shader, data[3], data[4], data[5], a, total, sum);
	return !ok;
}

/* Draws into a render pass without attachments */
static void draw(const char *dir, const char *vert, const char *frag, VkSampleCountFlagBits samples, uint32_t size, uint32_t instances)
{
	VkRenderPassCreateInfo rci = { VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO, .subpassCount = 1, .pSubpasses = &(VkSubpassDescription){ 0 } };
	VkRenderPass rp;
	CK(vkCreateRenderPass(dev, &rci, NULL, &rp));
	VkFramebufferCreateInfo fci = { VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO, .renderPass = rp, .width = size, .height = size, .layers = 1 };
	VkFramebuffer fb;
	CK(vkCreateFramebuffer(dev, &fci, NULL, &fb));
	const VkPipelineShaderStageCreateInfo stages[2] = { stage(dir, vert, VK_SHADER_STAGE_VERTEX_BIT), stage(dir, frag, VK_SHADER_STAGE_FRAGMENT_BIT) };
	const VkRect2D area = { .extent = { size, size } };
	VkGraphicsPipelineCreateInfo ci = { VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO, .stageCount = 2, .pStages = stages,
		.pVertexInputState = &(VkPipelineVertexInputStateCreateInfo){ VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO },
		.pInputAssemblyState = &(VkPipelineInputAssemblyStateCreateInfo){ VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO, .topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST },
		.pViewportState = &(VkPipelineViewportStateCreateInfo){ VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO, .viewportCount = 1, .pViewports = &(VkViewport){ 0, 0, size, size, 0, 1 }, .scissorCount = 1, .pScissors = &area },
		.pRasterizationState = &(VkPipelineRasterizationStateCreateInfo){ VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO, .lineWidth = 1 },
		.pMultisampleState = &(VkPipelineMultisampleStateCreateInfo){ VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO, .rasterizationSamples = samples },
		.pColorBlendState = &(VkPipelineColorBlendStateCreateInfo){ VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO }, .layout = layout, .renderPass = rp };
	VkPipeline p;
	CK(vkCreateGraphicsPipelines(dev, VK_NULL_HANDLE, 1, &ci, NULL, &p));
	memset(data, 0, 128 * 32 * 4);
	VkCommandBuffer cmd = begin();
	const VkImageSubresourceRange whole = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 };
	VkImageMemoryBarrier ready = { VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER, .dstAccessMask = VK_ACCESS_MEMORY_READ_BIT | VK_ACCESS_MEMORY_WRITE_BIT,
		.newLayout = VK_IMAGE_LAYOUT_GENERAL, .image = image, .subresourceRange = whole };
	vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, 0, 0, NULL, 0, NULL, 1, &ready);
	vkCmdClearColorImage(cmd, image, VK_IMAGE_LAYOUT_GENERAL, &(VkClearColorValue){ .uint32 = { 0 } }, 1, &whole);
	VkMemoryBarrier all = { VK_STRUCTURE_TYPE_MEMORY_BARRIER, .srcAccessMask = VK_ACCESS_MEMORY_WRITE_BIT, .dstAccessMask = VK_ACCESS_MEMORY_READ_BIT | VK_ACCESS_MEMORY_WRITE_BIT };
	vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, 0, 1, &all, 0, NULL, 0, NULL);
	vkCmdBeginRenderPass(cmd, &(VkRenderPassBeginInfo){ VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO, .renderPass = rp, .framebuffer = fb, .renderArea = area }, VK_SUBPASS_CONTENTS_INLINE);
	vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, p);
	vkCmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, layout, 0, 1, &set, 0, NULL);
	vkCmdDraw(cmd, 3, instances, 0, 0);
	vkCmdEndRenderPass(cmd);
	vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, 0, 1, &all, 0, NULL, 0, NULL);
	vkCmdCopyImageToBuffer(cmd, image, VK_IMAGE_LAYOUT_GENERAL, image_copy, 1,
		&(VkBufferImageCopy){ .imageSubresource = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1 }, .imageExtent = { 128, 32, 1 } });
	submit(cmd);
}

static int helpers(const char *dir, VkSampleCountFlagBits samples)
{
	draw(dir, "msaa_helper.vert", "msaa_helper.frag", samples, SIZE, TRIANGLES);
	const int ok = data[0] >= SIZE * SIZE / 2 && !data[1] && !data[2];
	printf("%s ballots at %u samples: %u invocations, %u left out of their own, %u still waiting\n", ok ? "OK" : "FAIL", samples, data[0], data[1], data[2]);
	return !ok;
}

static int interlock(const char *dir, const char *frag, VkSampleCountFlagBits samples, uint32_t width)
{
	draw(dir, "interlock.vert", frag, samples, 32, LAYERS);
	uint32_t words = 0, images = 0;
	for (uint32_t y = 0; y < 32; y++) {
		for (uint32_t x = 0; x < width; x++) {
			words += data[y * 128 + x] != LAYERS;
			images += texels[y * 128 + x] != LAYERS;
		}
	}
	const int ok = !words && !images;
	printf("%s %s at %u samples: %u words and %u texels of %u wrong\n", ok ? "OK" : "FAIL", frag, samples, words, images, width * 32);
	return !ok;
}

int main(int argc, char **argv)
{
	if (argc != 2) { fprintf(stderr, "usage: %s <spv dir>\n", argv[0]); return 2; }
	setvbuf(stdout, NULL, _IONBF, 0);
	VkInstance instance;
	CK(vkCreateInstance(&(VkInstanceCreateInfo){ VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
		.pApplicationInfo = &(VkApplicationInfo){ VK_STRUCTURE_TYPE_APPLICATION_INFO, .apiVersion = VK_API_VERSION_1_3 } }, NULL, &instance));
	uint32_t one = 1;
	vkEnumeratePhysicalDevices(instance, &one, &pd);
	VkPhysicalDeviceFragmentShaderInterlockFeaturesEXT fsi = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FRAGMENT_SHADER_INTERLOCK_FEATURES_EXT };
	VkPhysicalDeviceFeatures2 has = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2, &fsi };
	vkGetPhysicalDeviceFeatures2(pd, &has);
	if (!fsi.fragmentShaderPixelInterlock || !fsi.fragmentShaderSampleInterlock)
		return puts("FAIL no fragment shader interlock"), 1;
	VkDeviceQueueCreateInfo qi = { VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, .queueCount = 1, .pQueuePriorities = (float[]){ 1 } };
	CK(vkCreateDevice(pd, &(VkDeviceCreateInfo){ VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, &fsi, .queueCreateInfoCount = 1, .pQueueCreateInfos = &qi,
		.enabledExtensionCount = 1, .ppEnabledExtensionNames = (const char *[]){ VK_EXT_FRAGMENT_SHADER_INTERLOCK_EXTENSION_NAME },
		.pEnabledFeatures = &(VkPhysicalDeviceFeatures){ .fragmentStoresAndAtomics = VK_TRUE, .sampleRateShading = VK_TRUE } }, NULL, &dev));
	vkGetDeviceQueue(dev, 0, 0, &queue);
	CK(vkCreateCommandPool(dev, &(VkCommandPoolCreateInfo){ VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO }, NULL, &pool));

	const VkDescriptorSetLayoutBinding bindings[2] = { { 0, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1, VK_SHADER_STAGE_COMPUTE_BIT | VK_SHADER_STAGE_FRAGMENT_BIT },
		{ 1, VK_DESCRIPTOR_TYPE_STORAGE_IMAGE, 1, VK_SHADER_STAGE_FRAGMENT_BIT } };
	VkDescriptorSetLayout sl;
	CK(vkCreateDescriptorSetLayout(dev, &(VkDescriptorSetLayoutCreateInfo){ VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO, .bindingCount = 2, .pBindings = bindings }, NULL, &sl));
	CK(vkCreatePipelineLayout(dev, &(VkPipelineLayoutCreateInfo){ VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO, .setLayoutCount = 1, .pSetLayouts = &sl }, NULL, &layout));
	VkDescriptorPool dp;
	CK(vkCreateDescriptorPool(dev, &(VkDescriptorPoolCreateInfo){ VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO, .maxSets = 1, .poolSizeCount = 2,
		.pPoolSizes = (VkDescriptorPoolSize[]){ { VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1 }, { VK_DESCRIPTOR_TYPE_STORAGE_IMAGE, 1 } } }, NULL, &dp));
	CK(vkAllocateDescriptorSets(dev, &(VkDescriptorSetAllocateInfo){ VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO, .descriptorPool = dp, .descriptorSetCount = 1, .pSetLayouts = &sl }, &set));
	void *map;
	VkDescriptorBufferInfo bi = { host_buffer(128 * 32 * 4, VK_BUFFER_USAGE_STORAGE_BUFFER_BIT, &map), 0, VK_WHOLE_SIZE };
	data = map;
	vkUpdateDescriptorSets(dev, 1, &(VkWriteDescriptorSet){ VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = set, .descriptorCount = 1,
		.descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, .pBufferInfo = &bi }, 0, NULL);
	VkImageCreateInfo ii = { VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, .imageType = VK_IMAGE_TYPE_2D, .format = VK_FORMAT_R32_UINT, .extent = { 128, 32, 1 },
		.mipLevels = 1, .arrayLayers = 1, .samples = VK_SAMPLE_COUNT_1_BIT,
		.usage = VK_IMAGE_USAGE_STORAGE_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT };
	CK(vkCreateImage(dev, &ii, NULL, &image));
	VkMemoryRequirements mr;
	vkGetImageMemoryRequirements(dev, image, &mr);
	VkDeviceMemory mem;
	CK(vkAllocateMemory(dev, &(VkMemoryAllocateInfo){ VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .allocationSize = mr.size,
		.memoryTypeIndex = mem_type(mr.memoryTypeBits, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT) }, NULL, &mem));
	CK(vkBindImageMemory(dev, image, mem, 0));
	VkImageView view;
	CK(vkCreateImageView(dev, &(VkImageViewCreateInfo){ VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO, .image = image, .viewType = VK_IMAGE_VIEW_TYPE_2D,
		.format = VK_FORMAT_R32_UINT, .subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 } }, NULL, &view));
	vkUpdateDescriptorSets(dev, 1, &(VkWriteDescriptorSet){ VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = set, .dstBinding = 1, .descriptorCount = 1,
		.descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_IMAGE, .pImageInfo = &(VkDescriptorImageInfo){ .imageView = view, .imageLayout = VK_IMAGE_LAYOUT_GENERAL } }, 0, NULL);
	image_copy = host_buffer(128 * 32 * 4, VK_BUFFER_USAGE_TRANSFER_DST_BIT, &map);
	texels = map;
	return loops(argv[1], "loop_registers.comp") + loops(argv[1], "unlisted.comp") +
		helpers(argv[1], VK_SAMPLE_COUNT_1_BIT) + helpers(argv[1], VK_SAMPLE_COUNT_4_BIT) +
		interlock(argv[1], "interlock.frag", VK_SAMPLE_COUNT_1_BIT, 32) +
		interlock(argv[1], "interlock-sample.frag", VK_SAMPLE_COUNT_4_BIT, 128) != 0;
}
