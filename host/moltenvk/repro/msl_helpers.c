/* STEAMAC-1Q: an OpKill-only block in a fragment helper must receive the implicit
 * helper-invocation state (also through nested callers). Check discarded pixels,
 * surviving colors, and storage writes after discard. STEAMAC-1R: a user helper
 * named log10 must not collide with metal::log10, or silently call the builtin.
 * STEAMAC-A9: rgb9e5(uint) must not collide with Metal's pixel-type template.
 * STEAMAC-VB: instruction results named after MSL types and C++ keywords.
 * STEAMAC-B1: user functions named and declared like Metal's own.
 * STEAMAC-11M/11N: an array taken out of a loaded struct, assigned to a temporary declared earlier.
 * Run: msl_helpers <spv dir> [log10|rgb9e5|names|array|functions|link-log].
 */
#include "shader_test.h"

#define W 4
static int fails;

static void draw(VkShaderModule vs, VkShaderModule fs, const char *what)
{
	VkAttachmentDescription att = { 0, VK_FORMAT_R8G8B8A8_UNORM, VK_SAMPLE_COUNT_1_BIT, VK_ATTACHMENT_LOAD_OP_CLEAR,
		VK_ATTACHMENT_STORE_OP_STORE, VK_ATTACHMENT_LOAD_OP_DONT_CARE, VK_ATTACHMENT_STORE_OP_DONT_CARE,
		VK_IMAGE_LAYOUT_UNDEFINED, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL };
	VkAttachmentReference ref = { 0, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL };
	VkSubpassDescription sub = { .pipelineBindPoint = VK_PIPELINE_BIND_POINT_GRAPHICS, .colorAttachmentCount = 1, .pColorAttachments = &ref };
	VkRenderPassCreateInfo rpci = { VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO, .attachmentCount = 1, .pAttachments = &att,
		.subpassCount = 1, .pSubpasses = &sub };
	VkRenderPass rp;
	CK(vkCreateRenderPass(dev, &rpci, NULL, &rp));
	VkImageCreateInfo imci = { VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, .imageType = VK_IMAGE_TYPE_2D, .format = VK_FORMAT_R8G8B8A8_UNORM,
		.extent = { W, W, 1 }, .mipLevels = 1, .arrayLayers = 1, .samples = VK_SAMPLE_COUNT_1_BIT, .tiling = VK_IMAGE_TILING_OPTIMAL,
		.usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT };
	VkImage img;
	CK(vkCreateImage(dev, &imci, NULL, &img));
	VkMemoryRequirements mr;
	vkGetImageMemoryRequirements(dev, img, &mr);
	VkMemoryAllocateInfo mai = { VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .allocationSize = mr.size,
		.memoryTypeIndex = mem_type(mr.memoryTypeBits, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT) };
	VkDeviceMemory imem;
	CK(vkAllocateMemory(dev, &mai, NULL, &imem));
	CK(vkBindImageMemory(dev, img, imem, 0));
	VkImageViewCreateInfo ivci = { VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO, .image = img, .viewType = VK_IMAGE_VIEW_TYPE_2D,
		.format = VK_FORMAT_R8G8B8A8_UNORM, .subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 } };
	VkImageView iv;
	CK(vkCreateImageView(dev, &ivci, NULL, &iv));
	VkFramebufferCreateInfo fbci = { VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO, .renderPass = rp, .attachmentCount = 1,
		.pAttachments = &iv, .width = W, .height = W, .layers = 1 };
	VkFramebuffer fb;
	CK(vkCreateFramebuffer(dev, &fbci, NULL, &fb));

	VkDescriptorSetLayoutBinding binding = { 0, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1, VK_SHADER_STAGE_FRAGMENT_BIT, NULL };
	VkDescriptorSetLayoutCreateInfo slci = { VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO, .bindingCount = 1, .pBindings = &binding };
	VkDescriptorSetLayout sl;
	CK(vkCreateDescriptorSetLayout(dev, &slci, NULL, &sl));
	VkPipelineLayoutCreateInfo plci = { VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO, .setLayoutCount = 1, .pSetLayouts = &sl };
	VkPipelineLayout layout;
	CK(vkCreatePipelineLayout(dev, &plci, NULL, &layout));
	VkPipelineShaderStageCreateInfo stages[2] = {
		{ VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_VERTEX_BIT, .module = vs, .pName = "main" },
		{ VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_FRAGMENT_BIT, .module = fs, .pName = "main" },
	};
	VkPipelineVertexInputStateCreateInfo vi = { VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO };
	VkPipelineInputAssemblyStateCreateInfo ia = { VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO,
		.topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST };
	VkViewport vp = { 0, 0, W, W, 0, 1 };
	VkRect2D sc = { { 0, 0 }, { W, W } };
	VkPipelineViewportStateCreateInfo vps = { VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO,
		.viewportCount = 1, .pViewports = &vp, .scissorCount = 1, .pScissors = &sc };
	VkPipelineRasterizationStateCreateInfo rs = { VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO,
		.polygonMode = VK_POLYGON_MODE_FILL, .cullMode = VK_CULL_MODE_NONE, .lineWidth = 1 };
	VkPipelineMultisampleStateCreateInfo ms = { VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO,
		.rasterizationSamples = VK_SAMPLE_COUNT_1_BIT };
	VkPipelineColorBlendAttachmentState cba = { .colorWriteMask = 0xf };
	VkPipelineColorBlendStateCreateInfo cb = { VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO,
		.attachmentCount = 1, .pAttachments = &cba };
	VkGraphicsPipelineCreateInfo gpci = { VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO, .stageCount = 2, .pStages = stages,
		.pVertexInputState = &vi, .pInputAssemblyState = &ia, .pViewportState = &vps, .pRasterizationState = &rs,
		.pMultisampleState = &ms, .pColorBlendState = &cb, .layout = layout, .renderPass = rp };
	VkPipeline p;
	VkResult r = vkCreateGraphicsPipelines(dev, VK_NULL_HANDLE, 1, &gpci, NULL, &p);
	if (!strcmp(what, "link-log")) {
		printf("%-4s missing vertex output fails graphics linking (VkResult %d)\n", r ? "OK" : "FAIL", r);
		fails += r == VK_SUCCESS;
		if (!r) vkDestroyPipeline(dev, p, NULL);
		vkDestroyPipelineLayout(dev, layout, NULL);
		vkDestroyDescriptorSetLayout(dev, sl, NULL);
		vkDestroyFramebuffer(dev, fb, NULL);
		vkDestroyImageView(dev, iv, NULL);
		vkDestroyImage(dev, img, NULL);
		vkFreeMemory(dev, imem, NULL);
		vkDestroyRenderPass(dev, rp, NULL);
		return;
	}
	printf("%-4s %s: fragment discard helper pipeline (VkResult %d)\n", r ? "FAIL" : "OK", what, r);
	if (r) { fails++; return; }

	uint8_t *px;
	VkBuffer outb = host_buffer(W * W * 4, VK_BUFFER_USAGE_TRANSFER_DST_BIT, (void **)&px);
	uint32_t *stores;
	VkBuffer sb = host_buffer(W * W * sizeof(*stores), VK_BUFFER_USAGE_STORAGE_BUFFER_BIT, (void **)&stores);
	memset(stores, 0, W * W * sizeof(*stores));
	VkDescriptorPoolSize ps = { VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1 };
	VkDescriptorPoolCreateInfo dpci = { VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO, .maxSets = 1, .poolSizeCount = 1, .pPoolSizes = &ps };
	VkDescriptorPool dp;
	CK(vkCreateDescriptorPool(dev, &dpci, NULL, &dp));
	VkDescriptorSetAllocateInfo dsai = { VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO, .descriptorPool = dp, .descriptorSetCount = 1, .pSetLayouts = &sl };
	VkDescriptorSet set;
	CK(vkAllocateDescriptorSets(dev, &dsai, &set));
	VkDescriptorBufferInfo bi = { sb, 0, VK_WHOLE_SIZE };
	VkWriteDescriptorSet write = { VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = set, .descriptorCount = 1,
		.descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, .pBufferInfo = &bi };
	vkUpdateDescriptorSets(dev, 1, &write, 0, NULL);
	VkCommandBuffer cmd = begin();
	VkClearValue clear = { .color = { .float32 = { 0, 0, 0, 0 } } };
	VkRenderPassBeginInfo rpbi = { VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO, .renderPass = rp, .framebuffer = fb,
		.renderArea = { { 0, 0 }, { W, W } }, .clearValueCount = 1, .pClearValues = &clear };
	vkCmdBeginRenderPass(cmd, &rpbi, VK_SUBPASS_CONTENTS_INLINE);
	vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, p);
	vkCmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, layout, 0, 1, &set, 0, NULL);
	vkCmdDraw(cmd, 3, 1, 0, 0);
	vkCmdEndRenderPass(cmd);
	VkBufferImageCopy copy = { .imageSubresource = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1 }, .imageExtent = { W, W, 1 } };
	vkCmdCopyImageToBuffer(cmd, img, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, outb, 1, &copy);
	submit(cmd);
	int bad = 0;
	for (int i = 0; i < W * W; i++) {
		int live = i % W >= W / 2;
		const uint8_t want[4] = { live ? 64 : 0, live ? 128 : 0, live ? 191 : 0, live ? 255 : 0 };
		for (int c = 0; c < 4; c++) {
			int d = (int)px[4 * i + c] - want[c];
			bad += d < -1 || d > 1;
		}
		bad += stores[i] != (live ? 123u : 0u);
	}
	printf("%-4s %s: left half discarded, right half (64 128 191 255); storage writes only in live pixels\n", bad ? "FAIL" : "OK", what);
	fails += bad != 0;
}

static void dispatch(VkShaderModule mod, const char *name, const float *want, size_t count)
{
	VkDescriptorSetLayoutBinding binding = { 0, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1, VK_SHADER_STAGE_COMPUTE_BIT, NULL };
	VkDescriptorSetLayoutCreateInfo slci = { VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO, .bindingCount = 1, .pBindings = &binding };
	VkDescriptorSetLayout sl;
	CK(vkCreateDescriptorSetLayout(dev, &slci, NULL, &sl));
	VkPipelineLayoutCreateInfo plci = { VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO, .setLayoutCount = 1, .pSetLayouts = &sl };
	VkPipelineLayout layout;
	CK(vkCreatePipelineLayout(dev, &plci, NULL, &layout));
	VkComputePipelineCreateInfo ci = { VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO,
		.stage = { VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_COMPUTE_BIT,
			.module = mod, .pName = "main" }, .layout = layout };
	VkPipeline p;
	VkResult r = vkCreateComputePipelines(dev, VK_NULL_HANDLE, 1, &ci, NULL, &p);
	printf("%-4s %s: compute pipeline with a user-defined helper (VkResult %d)\n", r ? "FAIL" : "OK", name, r);
	if (r) { fails++; return; }
	float *values;
	VkBuffer buf = host_buffer(count * sizeof(*values), VK_BUFFER_USAGE_STORAGE_BUFFER_BIT, (void **)&values);
	memset(values, 0, count * sizeof(*values));
	VkDescriptorPoolSize ps = { VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1 };
	VkDescriptorPoolCreateInfo dpci = { VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO, .maxSets = 1, .poolSizeCount = 1, .pPoolSizes = &ps };
	VkDescriptorPool dp;
	CK(vkCreateDescriptorPool(dev, &dpci, NULL, &dp));
	VkDescriptorSetAllocateInfo dsai = { VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO, .descriptorPool = dp, .descriptorSetCount = 1, .pSetLayouts = &sl };
	VkDescriptorSet set;
	CK(vkAllocateDescriptorSets(dev, &dsai, &set));
	VkDescriptorBufferInfo bi = { buf, 0, VK_WHOLE_SIZE };
	VkWriteDescriptorSet write = { VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = set, .descriptorCount = 1,
		.descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, .pBufferInfo = &bi };
	vkUpdateDescriptorSets(dev, 1, &write, 0, NULL);
	VkCommandBuffer cmd = begin();
	vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, p);
	vkCmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, layout, 0, 1, &set, 0, NULL);
	vkCmdDispatch(cmd, 1, 1, 1);
	submit(cmd);
	int bad = 0;
	for (size_t i = 0; i < count; i++)
		bad += !(values[i] >= want[i] - 0.0001f && values[i] <= want[i] + 0.0001f);
	printf("%-4s %s: all %zu output values match the user helper\n", bad ? "FAIL" : "OK", name, count);
	fails += bad != 0;
}

int main(int argc, char **argv)
{
	if (argc < 2 || argc > 3 || (argc == 3 && strcmp(argv[2], "log10") && strcmp(argv[2], "rgb9e5") && strcmp(argv[2], "names") && strcmp(argv[2], "array") && strcmp(argv[2], "functions") && strcmp(argv[2], "link-log"))) {
		fprintf(stderr, "usage: %s <spv dir> [log10|rgb9e5|names|array|functions|link-log]\n", argv[0]); return 2;
	}
	VkApplicationInfo app = { VK_STRUCTURE_TYPE_APPLICATION_INFO, .apiVersion = VK_API_VERSION_1_3 };
	VkInstanceCreateInfo ici = { VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app };
	VkInstance inst;
	CK(vkCreateInstance(&ici, NULL, &inst));
	uint32_t n = 1;
	if (vkEnumeratePhysicalDevices(inst, &n, &pd) < 0 || !n) { printf("FAIL no physical device\n"); return 1; }
	float prio = 1;
	VkDeviceQueueCreateInfo qci = { VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, .queueCount = 1, .pQueuePriorities = &prio };
	VkPhysicalDeviceFeatures features = { .fragmentStoresAndAtomics = VK_TRUE };
	VkDeviceCreateInfo dci = { VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, .pEnabledFeatures = &features, .queueCreateInfoCount = 1, .pQueueCreateInfos = &qci };
	CK(vkCreateDevice(pd, &dci, NULL, &dev));
	vkGetDeviceQueue(dev, 0, 0, &queue);
	VkCommandPoolCreateInfo cpci = { VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO };
	CK(vkCreateCommandPool(dev, &cpci, NULL, &pool));

	char path[1024];
	snprintf(path, sizeof(path), "%s/msl_helpers.vert.spv", argv[1]);
	VkShaderModule vs = module(path);
	const char *shaders[] = { "helper_discard.frag", "nested_helper_discard.frag" };
	for (unsigned i = 0; argc == 2 && i < sizeof(shaders) / sizeof(shaders[0]); i++) {
		snprintf(path, sizeof(path), "%s/%s.spv", argv[1], shaders[i]);
		draw(vs, module(path), shaders[i]);
	}
	if (argc == 3 && !strcmp(argv[2], "link-log")) {
		snprintf(path, sizeof(path), "%s/link_missing.frag.spv", argv[1]);
		VkShaderModule fs = module(path);
		draw(vs, fs, "link-log");
		vkDestroyShaderModule(dev, fs, NULL);
	} else {
		const float log10_values[] = { 1.125f, 2.125f, -0.875f };
		const float rgb9e5_values[] = { 0, 0, 0, 1, 1, 2, 3, 1, 65408, 65408, 65408, 1 };
		if (argc == 2 || !strcmp(argv[2], "log10")) {
			snprintf(path, sizeof(path), "%s/log10_helper.comp.spv", argv[1]);
			VkShaderModule cs = module(path);
			dispatch(cs, "log10_helper", log10_values, sizeof(log10_values) / sizeof(*log10_values));
			vkDestroyShaderModule(dev, cs, NULL);
		}
		if (argc == 2 || !strcmp(argv[2], "rgb9e5")) {
			snprintf(path, sizeof(path), "%s/rgb9e5_helper.comp.spv", argv[1]);
			VkShaderModule cs = module(path);
			dispatch(cs, "rgb9e5_helper", rgb9e5_values, sizeof(rgb9e5_values) / sizeof(*rgb9e5_values));
			vkDestroyShaderModule(dev, cs, NULL);
		}
		if (argc == 2 || !strcmp(argv[2], "names")) {
			const float names_values[] = { 2, 6, 12 };
			snprintf(path, sizeof(path), "%s/keyword_names.comp.spv", argv[1]);
			VkShaderModule cs = module(path);
			dispatch(cs, "keyword_names", names_values, sizeof(names_values) / sizeof(*names_values));
			vkDestroyShaderModule(dev, cs, NULL);
		}
		if (argc == 2 || !strcmp(argv[2], "functions")) {
			const float function_values[] = { 3, 5, 8, 42 };
			snprintf(path, sizeof(path), "%s/metal_function_names.comp.spv", argv[1]);
			VkShaderModule cs = module(path);
			dispatch(cs, "metal_function_names", function_values, sizeof(function_values) / sizeof(*function_values));
			vkDestroyShaderModule(dev, cs, NULL);
		}
		if (argc == 2 || !strcmp(argv[2], "array")) {
			const float array_values[] = { 1, 2, 3, 4 };
			snprintf(path, sizeof(path), "%s/array_from_struct.comp.spv", argv[1]);
			VkShaderModule cs = module(path);
			dispatch(cs, "array_from_struct", array_values, sizeof(array_values) / sizeof(*array_values));
			vkDestroyShaderModule(dev, cs, NULL);
		}
	}
	CK(vkDeviceWaitIdle(dev));
	vkDestroyDevice(dev, NULL);
	vkDestroyInstance(inst, NULL);
	return fails ? 1 : 0;
}
