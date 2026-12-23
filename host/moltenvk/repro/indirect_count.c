/*
 * Indexed indirect count draws fed by GPU culling, in Counter-Strike 2's frame shape (STEAMAC-G: its
 * PageFault command buffers all held vkCmdDrawIndexedIndirectCount batches of maxDrawCount 21 and stride
 * 20, which KosmicKrisp predicates with predicate_gt_draw_id before the render pass).
 *
 * Each frame: five render passes (four MSAA 2x with a resolve), six count batches each. shaders/
 * indirect_count/cull.comp writes the count and commands of a pass right before it, between render passes;
 * the commands of the last two passes are written by the frame's first command buffer and drawn by its
 * second, submitted together. Pass 0 starts with a direct draw, so its render encoder exists before the
 * first predicate; pass 3 starts its command buffer; pass 4 follows pass 3 without other work and has a
 * direct draw between its batches. Three frames are in flight.
 *
 * Commands below the count carry the frame tag and their draw index in firstInstance: ic.vert stores the tag
 * per draw slot and checks gl_DrawID. Commands past the count carry poison. After each frame's fence every
 * slot below its count must hold that frame's tag, none past it may, and no poison command may have run.
 * cull.comp reads the tag from a host-written buffer, so command buffers recorded once work in every frame.
 *
 *   indirect_count <spv dir> [frames] [reuse|secondary]
 *     reuse:     each ring slot's command buffers are recorded once and submitted again every third frame
 *                (KosmicKrisp re-records submitted command buffers from their enqueued commands)
 *     secondary: each render pass executes a secondary command buffer holding its draws
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <vulkan/vulkan.h>

#define CK(x) do { VkResult r_ = (x); if (r_) { printf("FAIL %s = %d (line %d)\n", #x, r_, __LINE__); exit(1); } } while (0)

#define MAX_DRAWS 21u
#define STRIDE 20u
#define PASSES 5u
#define BATCHES 6u
#define RING 3u
#define SIZE 64u
#define SLOTS (PASSES * BATCHES * MAX_DRAWS)

struct push { uint32_t ring, pass, batches, cmd_base, count_base, slot_base; };
struct stats { uint32_t poison, wrong_draw_id; };

static VkDevice dev;
static VkPhysicalDevice pd;

static VkShaderModule module(const char *dir, const char *name)
{
	char path[1024];
	snprintf(path, sizeof(path), "%s/%s", dir, name);
	FILE *f = fopen(path, "rb");
	if (!f) { printf("FAIL open %s\n", path); exit(1); }
	fseek(f, 0, SEEK_END);
	long n = ftell(f);
	fseek(f, 0, SEEK_SET);
	uint32_t *code = malloc(n);
	if (fread(code, 1, n, f) != (size_t)n) { printf("FAIL read %s\n", path); exit(1); }
	fclose(f);
	VkShaderModuleCreateInfo ci = { VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO, .codeSize = n, .pCode = code };
	VkShaderModule m;
	CK(vkCreateShaderModule(dev, &ci, NULL, &m));
	free(code);
	return m;
}

static uint32_t memory_type(uint32_t bits, VkMemoryPropertyFlags want)
{
	VkPhysicalDeviceMemoryProperties mp;
	vkGetPhysicalDeviceMemoryProperties(pd, &mp);
	for (uint32_t t = 0; t < mp.memoryTypeCount; t++)
		if ((bits & (1u << t)) && (mp.memoryTypes[t].propertyFlags & want) == want)
			return t;
	printf("FAIL no memory type for bits 0x%x flags 0x%x\n", bits, want);
	exit(1);
}

static VkBuffer buffer(VkDeviceSize size, VkBufferUsageFlags usage, VkMemoryPropertyFlags props, void **map)
{
	VkBufferCreateInfo bci = { VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, .size = size, .usage = usage };
	VkBuffer buf;
	CK(vkCreateBuffer(dev, &bci, NULL, &buf));
	VkMemoryRequirements mr;
	vkGetBufferMemoryRequirements(dev, buf, &mr);
	VkMemoryAllocateInfo mai = { VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .allocationSize = mr.size,
		.memoryTypeIndex = memory_type(mr.memoryTypeBits, props) };
	VkDeviceMemory mem;
	CK(vkAllocateMemory(dev, &mai, NULL, &mem));
	CK(vkBindBufferMemory(dev, buf, mem, 0));
	if (map) {
		CK(vkMapMemory(dev, mem, 0, VK_WHOLE_SIZE, 0, map));
		memset(*map, 0, size);
	}
	return buf;
}

static VkImageView image(VkSampleCountFlagBits samples, VkImage *img)
{
	VkImageCreateInfo ci = { VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, .imageType = VK_IMAGE_TYPE_2D,
		.format = VK_FORMAT_R8G8B8A8_UNORM, .extent = { SIZE, SIZE, 1 }, .mipLevels = 1, .arrayLayers = 1,
		.samples = samples, .tiling = VK_IMAGE_TILING_OPTIMAL, .usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT };
	CK(vkCreateImage(dev, &ci, NULL, img));
	VkMemoryRequirements mr;
	vkGetImageMemoryRequirements(dev, *img, &mr);
	VkMemoryAllocateInfo mai = { VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .allocationSize = mr.size,
		.memoryTypeIndex = memory_type(mr.memoryTypeBits, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT) };
	VkDeviceMemory mem;
	CK(vkAllocateMemory(dev, &mai, NULL, &mem));
	CK(vkBindImageMemory(dev, *img, mem, 0));
	VkImageViewCreateInfo vci = { VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO, .image = *img,
		.viewType = VK_IMAGE_VIEW_TYPE_2D, .format = ci.format,
		.subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 } };
	VkImageView view;
	CK(vkCreateImageView(dev, &vci, NULL, &view));
	return view;
}

static VkPipeline graphics(const char *dir, VkPipelineLayout layout, VkSampleCountFlagBits samples)
{
	VkPipelineShaderStageCreateInfo st[2] = {
		{ VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_VERTEX_BIT,
		  .module = module(dir, "ic.vert.spv"), .pName = "main" },
		{ VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_FRAGMENT_BIT,
		  .module = module(dir, "ic.frag.spv"), .pName = "main" },
	};
	VkPipelineVertexInputStateCreateInfo vi = { VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO };
	VkPipelineInputAssemblyStateCreateInfo ia = { VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO,
		.topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST };
	VkViewport vp = { 0, 0, SIZE, SIZE, 0, 1 };
	VkRect2D sc = { { 0, 0 }, { SIZE, SIZE } };
	VkPipelineViewportStateCreateInfo vps = { VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO,
		.viewportCount = 1, .pViewports = &vp, .scissorCount = 1, .pScissors = &sc };
	VkPipelineRasterizationStateCreateInfo rs = { VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO,
		.polygonMode = VK_POLYGON_MODE_FILL, .cullMode = VK_CULL_MODE_NONE, .lineWidth = 1 };
	VkPipelineMultisampleStateCreateInfo ms = { VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO,
		.rasterizationSamples = samples };
	VkPipelineColorBlendAttachmentState cba = { .colorWriteMask = 0xf };
	VkPipelineColorBlendStateCreateInfo cb = { VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO,
		.attachmentCount = 1, .pAttachments = &cba };
	VkFormat cf = VK_FORMAT_R8G8B8A8_UNORM;
	VkPipelineRenderingCreateInfo ri = { VK_STRUCTURE_TYPE_PIPELINE_RENDERING_CREATE_INFO,
		.colorAttachmentCount = 1, .pColorAttachmentFormats = &cf };
	VkGraphicsPipelineCreateInfo gci = { VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO, .pNext = &ri,
		.stageCount = 2, .pStages = st, .pVertexInputState = &vi, .pInputAssemblyState = &ia,
		.pViewportState = &vps, .pRasterizationState = &rs, .pMultisampleState = &ms, .pColorBlendState = &cb,
		.layout = layout };
	VkPipeline p;
	CK(vkCreateGraphicsPipelines(dev, VK_NULL_HANDLE, 1, &gci, NULL, &p));
	vkDestroyShaderModule(dev, st[0].module, NULL);
	vkDestroyShaderModule(dev, st[1].module, NULL);
	return p;
}

/* cull.comp's batch_count */
static uint32_t batch_count(uint32_t tag, uint32_t pass, uint32_t batch)
{
	uint32_t h = tag * 0x9e3779b1u ^ pass * 0x85ebca77u ^ batch * 0xc2b2ae3du;
	h ^= h >> 15;
	h *= 0x2c1b3c6du;
	h ^= h >> 12;
	return h % (MAX_DRAWS + 1u);
}

static VkPipelineLayout layout;
static VkPipeline cull, draw1, draw2;
static VkBuffer args, counts, indices;
static VkImage img1, img2;
static VkImageView view1, view2;
static VkDescriptorSet set;
static int secondary;
static VkDeviceSize index_offset;

static struct push push_for(uint32_t ring, uint32_t pass, uint32_t batch)
{
	uint32_t slot = (ring * PASSES + pass) * BATCHES + batch;
	return (struct push){ ring, pass, BATCHES, slot * MAX_DRAWS, slot, slot * MAX_DRAWS };
}

static void barrier(VkCommandBuffer cmd)
{
	VkMemoryBarrier mb = { VK_STRUCTURE_TYPE_MEMORY_BARRIER, .srcAccessMask = VK_ACCESS_SHADER_WRITE_BIT,
		.dstAccessMask = VK_ACCESS_INDIRECT_COMMAND_READ_BIT };
	vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT, VK_PIPELINE_STAGE_DRAW_INDIRECT_BIT, 0,
		1, &mb, 0, NULL, 0, NULL);
}

static void cull_pass(VkCommandBuffer cmd, uint32_t ring, uint32_t pass)
{
	struct push pc = push_for(ring, pass, 0);
	vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, cull);
	vkCmdPushConstants(cmd, layout, VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pc), &pc);
	vkCmdDispatch(cmd, (BATCHES * MAX_DRAWS + 31) / 32, 1, 1);
}

static void direct(VkCommandBuffer cmd)
{
	vkCmdDraw(cmd, 3, 1, 0, 0x7f000000u);
}

static void pass_draws(VkCommandBuffer cmd, uint32_t ring, uint32_t pass)
{
	int msaa = pass != 2;
	vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, msaa ? draw2 : draw1);
	vkCmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, layout, 0, 1, &set, 0, NULL);
	vkCmdBindIndexBuffer(cmd, indices, index_offset, VK_INDEX_TYPE_UINT32);
	if (pass == 0)
		direct(cmd);
	for (uint32_t b = 0; b < BATCHES; b++) {
		if (pass == 4 && b == BATCHES / 2)
			direct(cmd);
		struct push pc = push_for(ring, pass, b);
		vkCmdPushConstants(cmd, layout, VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pc), &pc);
		vkCmdDrawIndexedIndirectCount(cmd, args, (VkDeviceSize)pc.cmd_base * STRIDE, counts,
			(VkDeviceSize)pc.count_base * 4, MAX_DRAWS, STRIDE);
	}
}

/* secondary: the pass's draws are in sec, recorded beforehand */
static void render_pass(VkCommandBuffer cmd, VkCommandBuffer sec, uint32_t ring, uint32_t pass)
{
	int msaa = pass != 2;
	VkRenderingAttachmentInfo att = { VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO,
		.imageView = msaa ? view2 : view1, .imageLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
		.loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR, .storeOp = VK_ATTACHMENT_STORE_OP_STORE };
	if (msaa) {
		att.resolveMode = VK_RESOLVE_MODE_AVERAGE_BIT;
		att.resolveImageView = view1;
		att.resolveImageLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
		att.storeOp = VK_ATTACHMENT_STORE_OP_DONT_CARE;
	}
	VkRenderingInfo ri = { VK_STRUCTURE_TYPE_RENDERING_INFO, .renderArea = { { 0, 0 }, { SIZE, SIZE } },
		.layerCount = 1, .colorAttachmentCount = 1, .pColorAttachments = &att };
	if (sec)
		ri.flags = VK_RENDERING_CONTENTS_SECONDARY_COMMAND_BUFFERS_BIT;
	vkCmdBeginRendering(cmd, &ri);
	if (sec)
		vkCmdExecuteCommands(cmd, 1, &sec);
	else
		pass_draws(cmd, ring, pass);
	vkCmdEndRendering(cmd);
}

/* Records ring slot r's frame: cmds[0] culls and draws passes 0-2 and culls 3-4, cmds[1] draws 3-4. */
static void record_frame(VkCommandBuffer cmds[2], VkCommandBuffer secs[PASSES], uint32_t r,
                         VkCommandBufferUsageFlags usage, int first)
{
	VkFormat cf = VK_FORMAT_R8G8B8A8_UNORM;
	for (uint32_t p = 0; secondary && p < PASSES; p++) {
		VkCommandBufferInheritanceRenderingInfo inh_ri = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_INHERITANCE_RENDERING_INFO,
			.colorAttachmentCount = 1, .pColorAttachmentFormats = &cf,
			.rasterizationSamples = p != 2 ? VK_SAMPLE_COUNT_2_BIT : VK_SAMPLE_COUNT_1_BIT };
		VkCommandBufferInheritanceInfo inh = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_INHERITANCE_INFO, &inh_ri };
		VkCommandBufferBeginInfo sbi = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
			.flags = usage | VK_COMMAND_BUFFER_USAGE_RENDER_PASS_CONTINUE_BIT, .pInheritanceInfo = &inh };
		CK(vkBeginCommandBuffer(secs[p], &sbi));
		pass_draws(secs[p], r, p);
		CK(vkEndCommandBuffer(secs[p]));
	}
#define SEC(p) (secondary ? secs[p] : VK_NULL_HANDLE)
	VkCommandBufferBeginInfo cbbi = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO, .flags = usage };
	VkCommandBuffer a = cmds[0], b = cmds[1];
	CK(vkBeginCommandBuffer(a, &cbbi));
	if (first) {
		VkImageMemoryBarrier ib[2];
		VkImage imgs[2] = { img1, img2 };
		for (int i = 0; i < 2; i++)
			ib[i] = (VkImageMemoryBarrier){ VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
				.dstAccessMask = VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT, .oldLayout = VK_IMAGE_LAYOUT_UNDEFINED,
				.newLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL, .srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
				.dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED, .image = imgs[i],
				.subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 } };
		vkCmdPipelineBarrier(a, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT, 0,
			0, NULL, 0, NULL, 2, ib);
	}
	vkCmdBindDescriptorSets(a, VK_PIPELINE_BIND_POINT_COMPUTE, layout, 0, 1, &set, 0, NULL);
	vkCmdBindDescriptorSets(a, VK_PIPELINE_BIND_POINT_GRAPHICS, layout, 0, 1, &set, 0, NULL);
	for (uint32_t p = 0; p < 3; p++) {
		cull_pass(a, r, p);
		barrier(a);
		render_pass(a, SEC(p), r, p);
	}
	cull_pass(a, r, 3);
	cull_pass(a, r, 4);
	barrier(a);
	CK(vkEndCommandBuffer(a));
	CK(vkBeginCommandBuffer(b, &cbbi));
	vkCmdBindDescriptorSets(b, VK_PIPELINE_BIND_POINT_GRAPHICS, layout, 0, 1, &set, 0, NULL);
	render_pass(b, SEC(3), r, 3);
	render_pass(b, SEC(4), r, 4);
#undef SEC
	VkMemoryBarrier mb = { VK_STRUCTURE_TYPE_MEMORY_BARRIER, .srcAccessMask = VK_ACCESS_SHADER_WRITE_BIT,
		.dstAccessMask = VK_ACCESS_HOST_READ_BIT };
	vkCmdPipelineBarrier(b, VK_PIPELINE_STAGE_VERTEX_SHADER_BIT, VK_PIPELINE_STAGE_HOST_BIT, 0, 1, &mb, 0, NULL,
		0, NULL);
	CK(vkEndCommandBuffer(b));
}

int main(int argc, char **argv)
{
	if (argc < 2 || argc > 4) { fprintf(stderr, "usage: %s <spv dir> [frames] [reuse|secondary|past-indices]\n", argv[0]); return 2; }
	uint32_t frames = argc >= 3 ? (uint32_t)strtoul(argv[2], NULL, 0) : 3000;
	const char *mode = argc == 4 ? argv[3] : "one-time";
	int reuse = !strcmp(mode, "reuse");
	secondary = !strcmp(mode, "secondary");
	/* Two of the three indices are left: KosmicKrisp's command queue error diagnostics count such draws */
	index_offset = !strcmp(mode, "past-indices") ? 8 : 0;
	if (argc == 4 && !reuse && !secondary && !index_offset) { fprintf(stderr, "unknown mode %s\n", mode); return 2; }
	VkApplicationInfo app = { VK_STRUCTURE_TYPE_APPLICATION_INFO, .apiVersion = VK_API_VERSION_1_3 };
	VkInstanceCreateInfo ici = { VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app };
	VkInstance inst;
	CK(vkCreateInstance(&ici, NULL, &inst));
	uint32_t n = 1;
	if (vkEnumeratePhysicalDevices(inst, &n, &pd) < 0 || !n) { printf("FAIL no physical device\n"); return 1; }
	VkPhysicalDeviceVulkan11Features have11 = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_1_FEATURES };
	VkPhysicalDeviceVulkan12Features have12 = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES, &have11 };
	VkPhysicalDeviceFeatures2 have = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2, &have12 };
	vkGetPhysicalDeviceFeatures2(pd, &have);
	if (!have12.drawIndirectCount || !have11.shaderDrawParameters || !have.features.vertexPipelineStoresAndAtomics) {
		printf("SKIP indirect_count: drawIndirectCount %u shaderDrawParameters %u vertexPipelineStoresAndAtomics %u\n",
		       have12.drawIndirectCount, have11.shaderDrawParameters, have.features.vertexPipelineStoresAndAtomics);
		return 0;
	}
	VkPhysicalDeviceVulkan13Features v13 = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES,
		.dynamicRendering = VK_TRUE };
	VkPhysicalDeviceVulkan12Features v12 = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES, &v13,
		.drawIndirectCount = VK_TRUE };
	VkPhysicalDeviceVulkan11Features v11 = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_1_FEATURES, &v12,
		.shaderDrawParameters = VK_TRUE };
	VkPhysicalDeviceFeatures2 f2 = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2, &v11,
		.features = { .vertexPipelineStoresAndAtomics = VK_TRUE } };
	float prio = 1;
	VkDeviceQueueCreateInfo qci = { VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, .queueCount = 1, .pQueuePriorities = &prio };
	VkDeviceCreateInfo dci = { VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, &f2, .queueCreateInfoCount = 1, .pQueueCreateInfos = &qci };
	CK(vkCreateDevice(pd, &dci, NULL, &dev));
	VkQueue queue;
	vkGetDeviceQueue(dev, 0, 0, &queue);

	uint32_t *seen, *index_data, *tag_data;
	struct stats *stats;
	const VkMemoryPropertyFlags host = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
	args = buffer((VkDeviceSize)RING * SLOTS * STRIDE, VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_INDIRECT_BUFFER_BIT,
		VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT, NULL);
	counts = buffer((VkDeviceSize)RING * PASSES * BATCHES * 4, VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_INDIRECT_BUFFER_BIT,
		VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT, NULL);
	VkBuffer seen_buf = buffer((VkDeviceSize)RING * SLOTS * 4, VK_BUFFER_USAGE_STORAGE_BUFFER_BIT, host, (void **)&seen);
	VkBuffer stats_buf = buffer(sizeof(*stats), VK_BUFFER_USAGE_STORAGE_BUFFER_BIT, host, (void **)&stats);
	VkBuffer tags_buf = buffer(RING * 4, VK_BUFFER_USAGE_STORAGE_BUFFER_BIT, host, (void **)&tag_data);
	indices = buffer(16, VK_BUFFER_USAGE_INDEX_BUFFER_BIT, host, (void **)&index_data);
	index_data[0] = 0;
	index_data[1] = 1;
	index_data[2] = 2;

	VkDescriptorSetLayoutBinding bindings[5];
	for (uint32_t i = 0; i < 5; i++)
		bindings[i] = (VkDescriptorSetLayoutBinding){ i, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1,
			VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_COMPUTE_BIT };
	VkDescriptorSetLayoutCreateInfo slci = { VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
		.bindingCount = 5, .pBindings = bindings };
	VkDescriptorSetLayout set_layout;
	CK(vkCreateDescriptorSetLayout(dev, &slci, NULL, &set_layout));
	VkPushConstantRange range = { VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(struct push) };
	VkPipelineLayoutCreateInfo plci = { VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO, .setLayoutCount = 1,
		.pSetLayouts = &set_layout, .pushConstantRangeCount = 1, .pPushConstantRanges = &range };
	CK(vkCreatePipelineLayout(dev, &plci, NULL, &layout));
	VkDescriptorPoolSize ps = { VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 5 };
	VkDescriptorPoolCreateInfo dpci = { VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO, .maxSets = 1,
		.poolSizeCount = 1, .pPoolSizes = &ps };
	VkDescriptorPool dpool;
	CK(vkCreateDescriptorPool(dev, &dpci, NULL, &dpool));
	VkDescriptorSetAllocateInfo dsai = { VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO, .descriptorPool = dpool,
		.descriptorSetCount = 1, .pSetLayouts = &set_layout };
	CK(vkAllocateDescriptorSets(dev, &dsai, &set));
	VkDescriptorBufferInfo bi[5] = { { seen_buf, 0, VK_WHOLE_SIZE }, { stats_buf, 0, VK_WHOLE_SIZE },
		{ args, 0, VK_WHOLE_SIZE }, { counts, 0, VK_WHOLE_SIZE }, { tags_buf, 0, VK_WHOLE_SIZE } };
	VkWriteDescriptorSet wr[5];
	for (uint32_t i = 0; i < 5; i++)
		wr[i] = (VkWriteDescriptorSet){ VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = set, .dstBinding = i,
			.descriptorCount = 1, .descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, .pBufferInfo = &bi[i] };
	vkUpdateDescriptorSets(dev, 5, wr, 0, NULL);

	VkComputePipelineCreateInfo cci = { VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO,
		.stage = { VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_COMPUTE_BIT,
			.module = module(argv[1], "cull.comp.spv"), .pName = "main" },
		.layout = layout };
	CK(vkCreateComputePipelines(dev, VK_NULL_HANDLE, 1, &cci, NULL, &cull));
	vkDestroyShaderModule(dev, cci.stage.module, NULL);
	draw1 = graphics(argv[1], layout, VK_SAMPLE_COUNT_1_BIT);
	draw2 = graphics(argv[1], layout, VK_SAMPLE_COUNT_2_BIT);
	view1 = image(VK_SAMPLE_COUNT_1_BIT, &img1);
	view2 = image(VK_SAMPLE_COUNT_2_BIT, &img2);

	VkCommandPool pools[RING];
	VkCommandBuffer cmds[RING][2], secs[RING][PASSES];
	VkFence fences[RING];
	uint32_t tags[RING] = { 0 };
	for (uint32_t r = 0; r < RING; r++) {
		VkCommandPoolCreateInfo cpci = { VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO };
		CK(vkCreateCommandPool(dev, &cpci, NULL, &pools[r]));
		VkCommandBufferAllocateInfo cai = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, .commandPool = pools[r],
			.commandBufferCount = 2 };
		CK(vkAllocateCommandBuffers(dev, &cai, cmds[r]));
		cai.level = VK_COMMAND_BUFFER_LEVEL_SECONDARY;
		cai.commandBufferCount = PASSES;
		CK(vkAllocateCommandBuffers(dev, &cai, secs[r]));
		VkFenceCreateInfo fci = { VK_STRUCTURE_TYPE_FENCE_CREATE_INFO, .flags = VK_FENCE_CREATE_SIGNALED_BIT };
		CK(vkCreateFence(dev, &fci, NULL, &fences[r]));
	}

	uint64_t drawn = 0, wrong = 0, extra = 0;
	uint32_t reported = 0;
	for (uint32_t f = 0; f <= frames; f++) {
		uint32_t r = f % RING;
		VkResult wait = vkWaitForFences(dev, 1, &fences[r], VK_TRUE, 10ull * 1000 * 1000 * 1000);
		if (wait) {
			printf("FAIL indirect_count: frame %u fence wait = %d after %u frames\n", tags[r], wait, f);
			return 1;
		}
		/* Check the frame that last used this ring slot. */
		for (uint32_t p = 0; tags[r] && p < PASSES; p++)
			for (uint32_t b = 0; b < BATCHES; b++) {
				uint32_t count = batch_count(tags[r], p, b);
				const uint32_t *s = &seen[push_for(r, p, b).slot_base];
				for (uint32_t i = 0; i < MAX_DRAWS; i++) {
					int ok = i < count ? s[i] == tags[r] : s[i] != tags[r];
					drawn += i < count;
					if (ok)
						continue;
					if (i < count)
						wrong++;
					else
						extra++;
					if (reported++ < 8)
						printf("     frame %u pass %u batch %u draw %u (count %u) ran frame %u's command\n",
						       tags[r], p, b, i, count, s[i]);
				}
			}
		if (f == frames)
			break;
		tags[r] = f + 1;
		tag_data[r] = tags[r];
		CK(vkResetFences(dev, 1, &fences[r]));
		if (!reuse || f < RING) {
			CK(vkResetCommandPool(dev, pools[r], 0));
			record_frame(cmds[r], secs[r], r, reuse ? 0 : VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT, f == 0);
		}
		VkSubmitInfo si = { VK_STRUCTURE_TYPE_SUBMIT_INFO, .commandBufferCount = 2, .pCommandBuffers = cmds[r] };
		CK(vkQueueSubmit(queue, 1, &si, fences[r]));
	}
	int ok = !wrong && !extra && !stats->poison && !stats->wrong_draw_id;
	printf("%-4s indirect_count %s: %u frames, %llu counted draws; %llu missing or stale, %llu past the count, "
	       "%u poison commands run, %u wrong gl_DrawID\n", ok ? "OK" : "FAIL", mode, frames,
	       (unsigned long long)drawn, (unsigned long long)wrong, (unsigned long long)extra, stats->poison,
	       stats->wrong_draw_id);
	vkDeviceWaitIdle(dev);
	vkDestroyDevice(dev, NULL);
	vkDestroyInstance(inst, NULL);
	return ok ? 0 : 1;
}
