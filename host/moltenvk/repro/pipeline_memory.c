/*
 * Memory of many graphics pipelines that share a fragment shader (#226: Forza Horizon 6 held 10.4 GB of heap
 * with 12,300 programs; every pipeline of Counter-Strike 2's kept copies of the MSL of all its stages).
 *
 * Creates 64 pipelines with their own vertex shaders (a specialization constant) and one large fragment shader,
 * waits until the driver's threads are done with them and compares the heap in use with before: the fragment
 * shader's text must be there about once, not per pipeline. Then a pipeline drawn with must give the pixels of its
 * constants, and destroying them all must give the heap back.
 *
 *   pipeline_memory <spv dir> [report]   report: print the numbers without checking them
 */
#include <malloc/malloc.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <vulkan/vulkan.h>

#define CK(x) do { VkResult r_ = (x); if (r_) { printf("FAIL %s = %d (line %d)\n", #x, r_, __LINE__); exit(1); } } while (0)
#define PIPELINES 64u

static VkPhysicalDevice pd;
static VkDevice dev;

static VkShaderModule module(const char *dir, const char *name, size_t *size)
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
	*size = (size_t)n;
	return m;
}

/* The heap in use once it stops changing: the compile pool is done */
static double settled_mib(void)
{
	size_t last = 0;
	for (int same = 0, i = 0; same < 5 && i < 600; i++) {
		usleep(100000);
		malloc_statistics_t s;
		malloc_zone_statistics(NULL, &s);
		const size_t diff = s.size_in_use > last ? s.size_in_use - last : last - s.size_in_use;
		same = diff < 65536 ? same + 1 : 0;
		last = s.size_in_use;
	}
	return (double)last / (1 << 20);
}

static uint32_t memory_type(uint32_t bits, VkMemoryPropertyFlags want)
{
	VkPhysicalDeviceMemoryProperties mp;
	vkGetPhysicalDeviceMemoryProperties(pd, &mp);
	for (uint32_t t = 0; t < mp.memoryTypeCount; t++)
		if ((bits >> t & 1) && (mp.memoryTypes[t].propertyFlags & want) == want) return t;
	printf("FAIL no memory type\n");
	exit(1);
}

int main(int argc, char **argv)
{
	if (argc < 2) { fprintf(stderr, "usage: %s <spv dir> [report]\n", argv[0]); return 2; }
	const int report = argc > 2;
	VkInstance instance;
	VkApplicationInfo app = { VK_STRUCTURE_TYPE_APPLICATION_INFO, .apiVersion = VK_API_VERSION_1_3 };
	CK(vkCreateInstance(&(VkInstanceCreateInfo){ VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app }, NULL, &instance));
	uint32_t n = 1;
	if (vkEnumeratePhysicalDevices(instance, &n, &pd) < 0 || !n) { printf("FAIL no physical device\n"); return 1; }
	float priority = 1;
	VkDeviceQueueCreateInfo qi = { VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, .queueCount = 1, .pQueuePriorities = &priority };
	VkPhysicalDeviceDynamicRenderingFeatures rendering = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DYNAMIC_RENDERING_FEATURES,
		.dynamicRendering = VK_TRUE };
	CK(vkCreateDevice(pd, &(VkDeviceCreateInfo){ VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, .pNext = &rendering,
		.queueCreateInfoCount = 1, .pQueueCreateInfos = &qi }, NULL, &dev));
	VkQueue queue;
	vkGetDeviceQueue(dev, 0, 0, &queue);

	size_t vs_size, fs_size;
	VkShaderModule vs = module(argv[1], "pipeline_memory.vert.spv", &vs_size);
	VkShaderModule fs = module(argv[1], "pipeline_memory.frag.spv", &fs_size);
	VkPipelineLayout layout;
	CK(vkCreatePipelineLayout(dev, &(VkPipelineLayoutCreateInfo){ VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO }, NULL, &layout));

	VkPipeline pipelines[PIPELINES + 1];
	double before = 0;
	/* The first one brings what the driver and Metal allocate once */
	for (uint32_t i = 0; i <= PIPELINES; i++) {
		if (i == 1) before = settled_mib();
		VkSpecializationMapEntry entry = { 0, 0, 4 };
		VkSpecializationInfo spec = { 1, &entry, 4, &i };
		VkPipelineShaderStageCreateInfo stages[2] = {
			{ VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_VERTEX_BIT, .module = vs, .pName = "main",
				.pSpecializationInfo = &spec },
			{ VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_FRAGMENT_BIT, .module = fs, .pName = "main" },
		};
		VkPipelineVertexInputStateCreateInfo vi = { VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO };
		VkPipelineInputAssemblyStateCreateInfo ia = { VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO,
			.topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST };
		VkViewport viewport = { 0, 0, 4, 4, 0, 1 };
		VkRect2D scissor = { { 0, 0 }, { 4, 4 } };
		VkPipelineViewportStateCreateInfo vp = { VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO, .viewportCount = 1,
			.pViewports = &viewport, .scissorCount = 1, .pScissors = &scissor };
		VkPipelineRasterizationStateCreateInfo rs = { VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO, .lineWidth = 1 };
		VkPipelineMultisampleStateCreateInfo ms = { VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO,
			.rasterizationSamples = VK_SAMPLE_COUNT_1_BIT };
		VkPipelineColorBlendAttachmentState blend = { .colorWriteMask = 0xf };
		VkPipelineColorBlendStateCreateInfo cb = { VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO, .attachmentCount = 1,
			.pAttachments = &blend };
		VkFormat format = VK_FORMAT_R32G32B32A32_SFLOAT;
		VkPipelineRenderingCreateInfo ri = { VK_STRUCTURE_TYPE_PIPELINE_RENDERING_CREATE_INFO, .colorAttachmentCount = 1,
			.pColorAttachmentFormats = &format };
		VkGraphicsPipelineCreateInfo ci = { VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO, .pNext = &ri, .stageCount = 2,
			.pStages = stages, .pVertexInputState = &vi, .pInputAssemblyState = &ia, .pViewportState = &vp, .pRasterizationState = &rs,
			.pMultisampleState = &ms, .pColorBlendState = &cb, .layout = layout };
		CK(vkCreateGraphicsPipelines(dev, VK_NULL_HANDLE, 1, &ci, NULL, &pipelines[i]));
	}
	const double created = settled_mib();

	/* Two of them draw: their own vertex shader's value through the shared fragment shader */
	VkImage image;
	CK(vkCreateImage(dev, &(VkImageCreateInfo){ VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, .imageType = VK_IMAGE_TYPE_2D,
		.format = VK_FORMAT_R32G32B32A32_SFLOAT, .extent = { 4, 4, 1 }, .mipLevels = 1, .arrayLayers = 1, .samples = 1,
		.usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT }, NULL, &image));
	VkMemoryRequirements mr;
	vkGetImageMemoryRequirements(dev, image, &mr);
	VkDeviceMemory image_memory, buffer_memory;
	CK(vkAllocateMemory(dev, &(VkMemoryAllocateInfo){ VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .allocationSize = mr.size,
		.memoryTypeIndex = memory_type(mr.memoryTypeBits, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT) }, NULL, &image_memory));
	CK(vkBindImageMemory(dev, image, image_memory, 0));
	VkImageView view;
	CK(vkCreateImageView(dev, &(VkImageViewCreateInfo){ VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO, .image = image,
		.viewType = VK_IMAGE_VIEW_TYPE_2D, .format = VK_FORMAT_R32G32B32A32_SFLOAT,
		.subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 } }, NULL, &view));
	VkBuffer buffer;
	CK(vkCreateBuffer(dev, &(VkBufferCreateInfo){ VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, .size = 512,
		.usage = VK_BUFFER_USAGE_TRANSFER_DST_BIT }, NULL, &buffer));
	vkGetBufferMemoryRequirements(dev, buffer, &mr);
	CK(vkAllocateMemory(dev, &(VkMemoryAllocateInfo){ VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .allocationSize = mr.size,
		.memoryTypeIndex = memory_type(mr.memoryTypeBits, VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT) },
		NULL, &buffer_memory));
	CK(vkBindBufferMemory(dev, buffer, buffer_memory, 0));
	float *pixels;
	CK(vkMapMemory(dev, buffer_memory, 0, VK_WHOLE_SIZE, 0, (void **)&pixels));
	VkCommandPool pool;
	CK(vkCreateCommandPool(dev, &(VkCommandPoolCreateInfo){ VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO }, NULL, &pool));
	int failures = 0;
	float value[2];
	for (uint32_t k = 0; k < 2; k++) {
		VkCommandBuffer cmd;
		CK(vkAllocateCommandBuffers(dev, &(VkCommandBufferAllocateInfo){ VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
			.commandPool = pool, .commandBufferCount = 1 }, &cmd));
		CK(vkBeginCommandBuffer(cmd, &(VkCommandBufferBeginInfo){ VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO }));
		VkImageMemoryBarrier b = { VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER, .dstAccessMask = VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT,
			.newLayout = VK_IMAGE_LAYOUT_GENERAL, .image = image, .subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 } };
		vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, 0, 0, NULL, 0, NULL, 1, &b);
		VkRenderingAttachmentInfo at = { VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO, .imageView = view,
			.imageLayout = VK_IMAGE_LAYOUT_GENERAL, .loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR, .storeOp = VK_ATTACHMENT_STORE_OP_STORE };
		vkCmdBeginRendering(cmd, &(VkRenderingInfo){ VK_STRUCTURE_TYPE_RENDERING_INFO, .renderArea = { { 0, 0 }, { 4, 4 } },
			.layerCount = 1, .colorAttachmentCount = 1, .pColorAttachments = &at });
		vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, pipelines[k ? PIPELINES : 1]);
		vkCmdDraw(cmd, 3, 1, 0, 0);
		vkCmdEndRendering(cmd);
		b.srcAccessMask = VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT;
		b.dstAccessMask = VK_ACCESS_TRANSFER_READ_BIT;
		b.oldLayout = VK_IMAGE_LAYOUT_GENERAL;
		vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, 0, 0, NULL, 0, NULL, 1, &b);
		VkBufferImageCopy copy = { .imageSubresource = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1 }, .imageExtent = { 4, 4, 1 } };
		vkCmdCopyImageToBuffer(cmd, image, VK_IMAGE_LAYOUT_GENERAL, buffer, 1, &copy);
		CK(vkEndCommandBuffer(cmd));
		CK(vkQueueSubmit(queue, 1, &(VkSubmitInfo){ VK_STRUCTURE_TYPE_SUBMIT_INFO, .commandBufferCount = 1, .pCommandBuffers = &cmd },
			VK_NULL_HANDLE));
		CK(vkQueueWaitIdle(queue));
		value[k] = pixels[3];
	}
	/* Alpha passes the vertex shader's constant through */
	const int drawn = value[0] == 1.0f && value[1] == (float)PIPELINES;
	printf("%s pipelines draw with their own vertex shaders: %g and %g\n", drawn ? "OK  " : "FAIL", value[0], value[1]);
	failures += !drawn;

	for (uint32_t i = 0; i <= PIPELINES; i++) vkDestroyPipeline(dev, pipelines[i], NULL);
	const double destroyed = settled_mib();

	const double grown = created - before, limit = 16;
	const int ok = report || (grown < limit && destroyed - before < limit);
	printf("%s %u pipelines with one fragment shader (%zu KiB of SPIR-V): heap +%.1f MiB, +%.1f MiB once destroyed (limit %.0f)\n",
		ok ? "OK  " : "FAIL", PIPELINES, fs_size / 1024, grown, destroyed - before, limit);
	return failures || !ok;
}
