/* Red Dead Redemption 2 on M1 and M2 (KosmicKrisp): a fragment shader that reads a texture at the
 * quotient of two components of a sample-rate input did not link in Metal ("Undefined symbols:
 * llvm.agx2.sample.itrproj.1xf"), and its draws were missing. Every shape is drawn with 4x MSAA and
 * compared with the same read at a coordinate Metal does not fuse; the last shape compares the position
 * of each sample with the standard one.
 * STEAMAC-13C: with device-generated commands enabled, pipelines support Metal's indirect command buffers,
 * and the offsets these inputs are read at crashed Metal's compiler, and so the VM.
 * Usage: projected_samples <spv dir> [generated-commands] */
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <vulkan/vulkan.h>

#define CK(x) do { VkResult r_ = (x); if (r_) { printf("FAIL %s: %d\n", #x, r_); exit(1); } } while (0)
enum { W = 64, H = 64, TEX = 64, LEVELS = 4, LAYERS = 2 };
static const char *const shapes[] = { "implicit", "lod", "bias", "gradient", "array", "gather", "interpolateAtSample", "other divisor", "sample position" };

static VkDevice dev;
static VkPhysicalDeviceMemoryProperties mem;

static VkDeviceMemory allocate(VkMemoryRequirements req, VkMemoryPropertyFlags flags)
{
	for (uint32_t i = 0; i < mem.memoryTypeCount; i++) {
		if (!(req.memoryTypeBits >> i & 1) || (mem.memoryTypes[i].propertyFlags & flags) != flags)
			continue;
		VkMemoryAllocateInfo ai = { VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .allocationSize = req.size, .memoryTypeIndex = i };
		VkDeviceMemory m;
		CK(vkAllocateMemory(dev, &ai, NULL, &m));
		return m;
	}
	printf("FAIL no memory type\n");
	exit(1);
}

static VkBuffer buffer(VkDeviceSize size, VkBufferUsageFlags usage, void **map)
{
	VkBufferCreateInfo ci = { VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, .size = size, .usage = usage };
	VkBuffer b;
	VkMemoryRequirements req;
	CK(vkCreateBuffer(dev, &ci, NULL, &b));
	vkGetBufferMemoryRequirements(dev, b, &req);
	VkDeviceMemory m = allocate(req, VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT);
	CK(vkBindBufferMemory(dev, b, m, 0));
	CK(vkMapMemory(dev, m, 0, VK_WHOLE_SIZE, 0, map));
	return b;
}

static VkImage image(uint32_t size, uint32_t levels, uint32_t layers, uint32_t samples, VkImageUsageFlags usage)
{
	VkImageCreateInfo ci = { VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, .imageType = VK_IMAGE_TYPE_2D,
		.format = VK_FORMAT_R8G8B8A8_UNORM, .extent = { size, size, 1 }, .mipLevels = levels, .arrayLayers = layers,
		.samples = samples, .usage = usage };
	VkImage i;
	VkMemoryRequirements req;
	CK(vkCreateImage(dev, &ci, NULL, &i));
	vkGetImageMemoryRequirements(dev, i, &req);
	CK(vkBindImageMemory(dev, i, allocate(req, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT), 0));
	return i;
}

static VkImageView view(VkImage i, VkImageViewType type, uint32_t levels, uint32_t layers)
{
	VkImageViewCreateInfo ci = { VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO, .image = i, .viewType = type,
		.format = VK_FORMAT_R8G8B8A8_UNORM, .subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, levels, 0, layers } };
	VkImageView v;
	CK(vkCreateImageView(dev, &ci, NULL, &v));
	return v;
}

static VkShaderModule module(const char *dir, const char *name)
{
	char path[4096];
	static uint32_t code[1 << 14];
	snprintf(path, sizeof(path), "%s/%s.spv", dir, name);
	FILE *f = fopen(path, "rb");
	if (!f) { printf("FAIL open %s\n", path); exit(1); }
	size_t size = fread(code, 1, sizeof(code), f);
	fclose(f);
	VkShaderModuleCreateInfo ci = { VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO, .codeSize = size, .pCode = code };
	VkShaderModule m;
	CK(vkCreateShaderModule(dev, &ci, NULL, &m));
	return m;
}

static void transition(VkCommandBuffer cb, VkImage i, VkImageLayout from, VkImageLayout to)
{
	VkImageMemoryBarrier b = { VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER, .srcAccessMask = VK_ACCESS_MEMORY_WRITE_BIT,
		.dstAccessMask = VK_ACCESS_MEMORY_READ_BIT | VK_ACCESS_MEMORY_WRITE_BIT, .oldLayout = from, .newLayout = to, .image = i,
		.subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, VK_REMAINING_MIP_LEVELS, 0, VK_REMAINING_ARRAY_LAYERS } };
	vkCmdPipelineBarrier(cb, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, 0, 0, NULL, 0, NULL, 1, &b);
}

int main(int argc, char **argv)
{
	const bool generated = argc == 3 && !strcmp(argv[2], "generated-commands");
	if (argc != 2 + generated) { fprintf(stderr, "usage: %s <spv dir> [generated-commands]\n", argv[0]); return 2; }
	setvbuf(stdout, NULL, _IONBF, 0);
	VkApplicationInfo app = { VK_STRUCTURE_TYPE_APPLICATION_INFO, .apiVersion = VK_API_VERSION_1_3 };
	VkInstanceCreateInfo ici = { VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app };
	VkInstance instance;
	CK(vkCreateInstance(&ici, NULL, &instance));
	VkPhysicalDevice pd;
	uint32_t one = 1;
	vkEnumeratePhysicalDevices(instance, &one, &pd);
	vkGetPhysicalDeviceMemoryProperties(pd, &mem);
	VkPhysicalDeviceDeviceGeneratedCommandsFeaturesEXT dgc = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DEVICE_GENERATED_COMMANDS_FEATURES_EXT, .deviceGeneratedCommands = VK_TRUE };
	VkPhysicalDeviceVulkan13Features f13 = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES, generated ? &dgc : NULL, .dynamicRendering = VK_TRUE };
	VkPhysicalDeviceFeatures2 f2 = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2, &f13, .features.sampleRateShading = VK_TRUE };
	VkDeviceQueueCreateInfo qi = { VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, .queueCount = 1, .pQueuePriorities = (float[]){ 1 } };
	VkDeviceCreateInfo dci = { VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, &f2, .queueCreateInfoCount = 1, .pQueueCreateInfos = &qi,
		.enabledExtensionCount = generated, .ppEnabledExtensionNames = (const char *[]){ VK_EXT_DEVICE_GENERATED_COMMANDS_EXTENSION_NAME } };
	CK(vkCreateDevice(pd, &dci, NULL, &dev));
	VkQueue queue;
	vkGetDeviceQueue(dev, 0, 0, &queue);

	void *upload_map, *read_map;
	VkBuffer upload = buffer(TEX * TEX * 4 * LAYERS * 2, VK_BUFFER_USAGE_TRANSFER_SRC_BIT, &upload_map);
	VkBuffer read = buffer(W * H * 4, VK_BUFFER_USAGE_TRANSFER_DST_BIT, &read_map);
	VkImage tex = image(TEX, LEVELS, LAYERS, VK_SAMPLE_COUNT_1_BIT, VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT);
	VkImage ms = image(W, 1, 1, VK_SAMPLE_COUNT_4_BIT, VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT);
	VkImage resolved = image(W, 1, 1, VK_SAMPLE_COUNT_1_BIT, VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT);
	VkImageView ms_view = view(ms, VK_IMAGE_VIEW_TYPE_2D, 1, 1), resolved_view = view(resolved, VK_IMAGE_VIEW_TYPE_2D, 1, 1);

	/* A smooth gradient, another one per level and layer */
	VkBufferImageCopy copies[LEVELS * LAYERS];
	uint8_t *p = upload_map;
	uint32_t ncopies = 0;
	for (uint32_t layer = 0; layer < LAYERS; layer++) {
		for (uint32_t level = 0; level < LEVELS; level++) {
			const uint32_t size = TEX >> level;
			copies[ncopies++] = (VkBufferImageCopy){ .bufferOffset = p - (uint8_t *)upload_map,
				.imageSubresource = { VK_IMAGE_ASPECT_COLOR_BIT, level, layer, 1 }, .imageExtent = { size, size, 1 } };
			for (uint32_t i = 0; i < size * size; i++, p += 4) {
				p[0] = 20 + (i % size) * 235 / (size - 1);
				p[1] = (i / size) * 255 / (size - 1);
				p[2] = 40 + 50 * level;
				p[3] = 100 + 100 * layer;
			}
		}
	}

	VkSamplerCreateInfo si = { VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO, .magFilter = VK_FILTER_LINEAR, .minFilter = VK_FILTER_LINEAR,
		.mipmapMode = VK_SAMPLER_MIPMAP_MODE_LINEAR, .maxLod = LEVELS };
	VkSampler sampler;
	CK(vkCreateSampler(dev, &si, NULL, &sampler));
	VkDescriptorSetLayoutBinding bindings[2];
	for (uint32_t i = 0; i < 2; i++)
		bindings[i] = (VkDescriptorSetLayoutBinding){ i, VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, 1, VK_SHADER_STAGE_FRAGMENT_BIT };
	VkDescriptorSetLayoutCreateInfo sli = { VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO, .bindingCount = 2, .pBindings = bindings };
	VkDescriptorSetLayout sl;
	CK(vkCreateDescriptorSetLayout(dev, &sli, NULL, &sl));
	VkPushConstantRange range = { VK_SHADER_STAGE_FRAGMENT_BIT, 0, 8 };
	VkPipelineLayoutCreateInfo pli = { VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO, .setLayoutCount = 1, .pSetLayouts = &sl,
		.pushConstantRangeCount = 1, .pPushConstantRanges = &range };
	VkPipelineLayout layout;
	CK(vkCreatePipelineLayout(dev, &pli, NULL, &layout));
	VkDescriptorPoolCreateInfo dpi = { VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO, .maxSets = 1, .poolSizeCount = 1,
		.pPoolSizes = &(VkDescriptorPoolSize){ VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, 2 } };
	VkDescriptorPool dp;
	CK(vkCreateDescriptorPool(dev, &dpi, NULL, &dp));
	VkDescriptorSetAllocateInfo sai = { VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO, .descriptorPool = dp, .descriptorSetCount = 1, .pSetLayouts = &sl };
	VkDescriptorSet set;
	CK(vkAllocateDescriptorSets(dev, &sai, &set));
	for (uint32_t i = 0; i < 2; i++) {
		VkDescriptorImageInfo ii = { sampler, view(tex, i ? VK_IMAGE_VIEW_TYPE_2D_ARRAY : VK_IMAGE_VIEW_TYPE_2D, LEVELS, i ? LAYERS : 1),
			VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL };
		VkWriteDescriptorSet write = { VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = set, .dstBinding = i, .descriptorCount = 1,
			.descriptorType = VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, .pImageInfo = &ii };
		vkUpdateDescriptorSets(dev, 1, &write, 0, NULL);
	}

	VkCommandPoolCreateInfo cpi = { VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO, .flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT };
	VkCommandPool pool;
	CK(vkCreateCommandPool(dev, &cpi, NULL, &pool));
	VkCommandBufferAllocateInfo cai = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, .commandPool = pool, .commandBufferCount = 1 };
	VkCommandBuffer cb;
	CK(vkAllocateCommandBuffers(dev, &cai, &cb));

	VkShaderModule vs = module(argv[1], "projected.vert");
	bool uploaded = false;
	uint32_t failed = 0;
	for (uint32_t shape = 0; shape < sizeof(shapes) / sizeof(shapes[0]); shape++) {
		static uint8_t pixels[2][W * H * 4];
		for (uint32_t reference = 0; reference < 2; reference++) {
			char name[64];
			snprintf(name, sizeof(name), "projected-%u-%u.frag", shape, reference);
			VkPipelineShaderStageCreateInfo stages[2] = {
				{ VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_VERTEX_BIT, .module = vs, .pName = "main" },
				{ VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_FRAGMENT_BIT, .module = module(argv[1], name), .pName = "main" } };
			VkPipelineVertexInputStateCreateInfo vi = { VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO };
			VkPipelineInputAssemblyStateCreateInfo ia = { VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO, .topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST };
			VkViewport viewport = { 0, 0, W, H, 0, 1 };
			VkRect2D area = { { 0, 0 }, { W, H } };
			VkPipelineViewportStateCreateInfo vp = { VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO, .viewportCount = 1, .pViewports = &viewport, .scissorCount = 1, .pScissors = &area };
			VkPipelineRasterizationStateCreateInfo rs = { VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO, .lineWidth = 1 };
			VkPipelineMultisampleStateCreateInfo mss = { VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO, .rasterizationSamples = VK_SAMPLE_COUNT_4_BIT };
			VkPipelineColorBlendAttachmentState blend = { .colorWriteMask = 15 };
			VkPipelineColorBlendStateCreateInfo cbs = { VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO, .attachmentCount = 1, .pAttachments = &blend };
			VkFormat format = VK_FORMAT_R8G8B8A8_UNORM;
			VkPipelineRenderingCreateInfo ri = { VK_STRUCTURE_TYPE_PIPELINE_RENDERING_CREATE_INFO, .colorAttachmentCount = 1, .pColorAttachmentFormats = &format };
			VkGraphicsPipelineCreateInfo gi = { VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO, &ri, .stageCount = 2, .pStages = stages, .pVertexInputState = &vi,
				.pInputAssemblyState = &ia, .pViewportState = &vp, .pRasterizationState = &rs, .pMultisampleState = &mss, .pColorBlendState = &cbs, .layout = layout };
			VkPipeline pipeline;
			CK(vkCreateGraphicsPipelines(dev, VK_NULL_HANDLE, 1, &gi, NULL, &pipeline));

			/* KosmicKrisp compiles in the background and leaves draws out until the program is there */
			for (uint32_t tries = 0; tries < 1000; tries++) {
				VkCommandBufferBeginInfo bi = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO };
				CK(vkBeginCommandBuffer(cb, &bi));
				if (!uploaded) {
					uploaded = true;
					transition(cb, tex, VK_IMAGE_LAYOUT_UNDEFINED, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL);
					vkCmdCopyBufferToImage(cb, upload, tex, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, ncopies, copies);
					transition(cb, tex, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL);
				}
				transition(cb, ms, VK_IMAGE_LAYOUT_UNDEFINED, VK_IMAGE_LAYOUT_GENERAL);
				transition(cb, resolved, VK_IMAGE_LAYOUT_UNDEFINED, VK_IMAGE_LAYOUT_GENERAL);
				VkRenderingAttachmentInfo att = { VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO, .imageView = ms_view, .imageLayout = VK_IMAGE_LAYOUT_GENERAL,
					.resolveMode = VK_RESOLVE_MODE_AVERAGE_BIT, .resolveImageView = resolved_view, .resolveImageLayout = VK_IMAGE_LAYOUT_GENERAL,
					.loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR, .storeOp = VK_ATTACHMENT_STORE_OP_STORE };
				VkRenderingInfo rendering = { VK_STRUCTURE_TYPE_RENDERING_INFO, .renderArea = area, .layerCount = 1, .colorAttachmentCount = 1, .pColorAttachments = &att };
				vkCmdBeginRendering(cb, &rendering);
				vkCmdBindPipeline(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, pipeline);
				vkCmdBindDescriptorSets(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, layout, 0, 1, &set, 0, NULL);
				vkCmdPushConstants(cb, layout, VK_SHADER_STAGE_FRAGMENT_BIT, 0, 8, (float[]){ 1.5f, 0.05f });
				vkCmdDraw(cb, 3, 1, 0, 0);
				vkCmdEndRendering(cb);
				transition(cb, resolved, VK_IMAGE_LAYOUT_GENERAL, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL);
				VkBufferImageCopy rc = { .imageSubresource = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1 }, .imageExtent = { W, H, 1 } };
				vkCmdCopyImageToBuffer(cb, resolved, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, read, 1, &rc);
				CK(vkEndCommandBuffer(cb));
				VkSubmitInfo submit = { VK_STRUCTURE_TYPE_SUBMIT_INFO, .commandBufferCount = 1, .pCommandBuffers = &cb };
				CK(vkQueueSubmit(queue, 1, &submit, VK_NULL_HANDLE));
				CK(vkQueueWaitIdle(queue));
				if (((uint8_t *)read_map)[3])
					break;
				usleep(10000);
			}
			memcpy(pixels[reference], read_map, sizeof(pixels[0]));
		}
		uint32_t blank = 0, wrong = 0, worst = 0;
		for (uint32_t i = 0; i < W * H * 4; i++) {
			const uint32_t d = abs(pixels[0][i] - pixels[1][i]);
			worst = d > worst ? d : worst;
			wrong += d > 1;
			blank += i % 4 == 3 && !pixels[1][i];
		}
		printf("%s projected %s%s: %u of %u components differ, by up to %u%s\n", wrong || blank ? "FAIL" : "OK  ", shapes[shape],
		       generated ? ", generated commands enabled" : "", wrong, W * H * 4, worst,
		       blank ? ", reference blank" : "");
		failed += wrong || blank;
	}
	return failed != 0;
}
