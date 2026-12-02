/* STEAMAC-E9 (1.9.17, M5, Counter-Strike 2): "Shader library compile failed: program_source:220:3:
 * error: expected '}'" on an MSL source of 7196 bytes that ends in the middle of an indent. Pipeline
 * cache initial data comes from the game's files: an entry whose MSL bytes were zeroed still parses,
 * and the source passed to Metal ends at the first zero byte.
 *
 *   sentry-e9-cache-msl <sentry_e9.comp.spv> control|damaged
 *
 * Creates a compute pipeline with a pipeline cache, takes the cache data, zeroes 4 bytes inside the
 * cached kernel's body (damaged: the source then ends inside the function, Metal's "expected '}'") or
 * leaves it (control), creates a new pipeline cache from it and a pipeline with that cache, and checks
 * that a dispatch writes 0x1234. run.sh checks the log: a damaged entry must be dropped
 * ("[mvk-cache] dropped") without a Metal compile of the cut-off source. */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <vulkan/vulkan.h>

#define CK(x) do { VkResult r_ = (x); if (r_ != VK_SUCCESS) { printf("FAIL %s = %d (line %d)\n", #x, r_, __LINE__); exit(1); } } while (0)
#define REQUIRE(x) do { if (!(x)) { printf("FAIL %s (line %d)\n", #x, __LINE__); exit(1); } } while (0)

static VkDevice dev;
static VkPhysicalDevice pd;

static void *read_file(const char *path, size_t *size)
{
	FILE *f = fopen(path, "rb");
	REQUIRE(f);
	fseek(f, 0, SEEK_END);
	*size = (size_t)ftell(f);
	fseek(f, 0, SEEK_SET);
	void *data = malloc(*size);
	REQUIRE(fread(data, 1, *size, f) == *size);
	fclose(f);
	return data;
}

static VkPipeline pipeline(VkShaderModule module, VkPipelineLayout layout, VkPipelineCache cache)
{
	VkComputePipelineCreateInfo ci = { VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO,
		.stage = { VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_COMPUTE_BIT,
			.module = module, .pName = "main" },
		.layout = layout };
	VkPipeline p;
	CK(vkCreateComputePipelines(dev, cache, 1, &ci, NULL, &p));
	return p;
}

static const uint8_t *find(const uint8_t *hay, size_t n, const char *needle)
{
	size_t k = strlen(needle);
	for (size_t i = 0; i + k <= n; i++)
		if (!memcmp(hay + i, needle, k)) return hay + i;
	return NULL;
}

int main(int argc, char **argv)
{
	if (argc != 3 || (strcmp(argv[2], "control") && strcmp(argv[2], "damaged"))) {
		fprintf(stderr, "usage: %s <sentry_e9.comp.spv> control|damaged\n", argv[0]);
		return 2;
	}
	int damaged = !strcmp(argv[2], "damaged");
	setvbuf(stdout, NULL, _IONBF, 0);

	VkApplicationInfo app = { VK_STRUCTURE_TYPE_APPLICATION_INFO, .apiVersion = VK_API_VERSION_1_3 };
	VkInstanceCreateInfo ici = { VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app };
	VkInstance inst;
	CK(vkCreateInstance(&ici, NULL, &inst));
	uint32_t n = 1;
	REQUIRE(vkEnumeratePhysicalDevices(inst, &n, &pd) >= 0 && n);
	float prio = 1;
	VkDeviceQueueCreateInfo qci = { VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, .queueCount = 1, .pQueuePriorities = &prio };
	VkDeviceCreateInfo dci = { VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, .queueCreateInfoCount = 1, .pQueueCreateInfos = &qci };
	CK(vkCreateDevice(pd, &dci, NULL, &dev));
	VkQueue queue;
	vkGetDeviceQueue(dev, 0, 0, &queue);

	size_t spv_size;
	void *spv = read_file(argv[1], &spv_size);
	VkShaderModuleCreateInfo smci = { VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO, .codeSize = spv_size, .pCode = spv };
	VkShaderModule module;
	CK(vkCreateShaderModule(dev, &smci, NULL, &module));
	VkDescriptorSetLayoutBinding b = { 0, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1, VK_SHADER_STAGE_COMPUTE_BIT };
	VkDescriptorSetLayoutCreateInfo dslci = { VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO, .bindingCount = 1, .pBindings = &b };
	VkDescriptorSetLayout dsl;
	CK(vkCreateDescriptorSetLayout(dev, &dslci, NULL, &dsl));
	VkPipelineLayoutCreateInfo plci = { VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO, .setLayoutCount = 1, .pSetLayouts = &dsl };
	VkPipelineLayout layout;
	CK(vkCreatePipelineLayout(dev, &plci, NULL, &layout));

	/* A cache holding the pipeline's MSL, as a game saves it. */
	VkPipelineCacheCreateInfo pcci = { VK_STRUCTURE_TYPE_PIPELINE_CACHE_CREATE_INFO };
	VkPipelineCache first;
	CK(vkCreatePipelineCache(dev, &pcci, NULL, &first));
	vkDestroyPipeline(dev, pipeline(module, layout, first), NULL);
	size_t size = 0;
	CK(vkGetPipelineCacheData(dev, first, &size, NULL));
	uint8_t *data = malloc(size);
	CK(vkGetPipelineCacheData(dev, first, &size, data));
	vkDestroyPipelineCache(dev, first, NULL);
	const uint8_t *msl = find(data, size, "#include <metal_stdlib>");
	REQUIRE(msl);
	const uint8_t *kernel = find(msl, size - (size_t)(msl - data), "kernel void");
	const uint8_t *body = kernel ? find(kernel, size - (size_t)(kernel - data), "{\n") : NULL;
	REQUIRE(body && body + 6 <= data + size);
	if (damaged) memset((uint8_t *)body + 2, 0, 4);

	/* The game's next run: the cache from its file, then the pipeline. */
	pcci.initialDataSize = size;
	pcci.pInitialData = data;
	VkPipelineCache cache;
	CK(vkCreatePipelineCache(dev, &pcci, NULL, &cache));
	VkPipeline p = pipeline(module, layout, cache);

	VkBufferCreateInfo bci = { VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, .size = 256, .usage = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT };
	VkBuffer buf;
	CK(vkCreateBuffer(dev, &bci, NULL, &buf));
	VkMemoryRequirements mr;
	vkGetBufferMemoryRequirements(dev, buf, &mr);
	VkPhysicalDeviceMemoryProperties mp;
	vkGetPhysicalDeviceMemoryProperties(pd, &mp);
	uint32_t type = UINT32_MAX;
	VkMemoryPropertyFlags want = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
	for (uint32_t t = 0; t < mp.memoryTypeCount && type == UINT32_MAX; t++)
		if ((mr.memoryTypeBits & (1u << t)) && (mp.memoryTypes[t].propertyFlags & want) == want) type = t;
	REQUIRE(type != UINT32_MAX);
	VkMemoryAllocateInfo mai = { VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .allocationSize = mr.size, .memoryTypeIndex = type };
	VkDeviceMemory mem;
	CK(vkAllocateMemory(dev, &mai, NULL, &mem));
	CK(vkBindBufferMemory(dev, buf, mem, 0));
	uint32_t *out;
	CK(vkMapMemory(dev, mem, 0, VK_WHOLE_SIZE, 0, (void **)&out));
	out[0] = 0;

	VkDescriptorPoolSize ps = { VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1 };
	VkDescriptorPoolCreateInfo dpci = { VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO, .maxSets = 1, .poolSizeCount = 1, .pPoolSizes = &ps };
	VkDescriptorPool dp;
	CK(vkCreateDescriptorPool(dev, &dpci, NULL, &dp));
	VkDescriptorSetAllocateInfo dsai = { VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO, .descriptorPool = dp, .descriptorSetCount = 1, .pSetLayouts = &dsl };
	VkDescriptorSet set;
	CK(vkAllocateDescriptorSets(dev, &dsai, &set));
	VkDescriptorBufferInfo dbi = { buf, 0, VK_WHOLE_SIZE };
	VkWriteDescriptorSet w = { VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = set, .descriptorCount = 1,
		.descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, .pBufferInfo = &dbi };
	vkUpdateDescriptorSets(dev, 1, &w, 0, NULL);

	VkCommandPoolCreateInfo cpci = { VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO };
	VkCommandPool pool;
	CK(vkCreateCommandPool(dev, &cpci, NULL, &pool));
	VkCommandBufferAllocateInfo cbai = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, .commandPool = pool, .commandBufferCount = 1 };
	VkCommandBuffer cmd;
	CK(vkAllocateCommandBuffers(dev, &cbai, &cmd));
	VkCommandBufferBeginInfo cbbi = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO };
	CK(vkBeginCommandBuffer(cmd, &cbbi));
	vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, p);
	vkCmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, layout, 0, 1, &set, 0, NULL);
	vkCmdDispatch(cmd, 1, 1, 1);
	VkMemoryBarrier mb = { VK_STRUCTURE_TYPE_MEMORY_BARRIER, .srcAccessMask = VK_ACCESS_SHADER_WRITE_BIT, .dstAccessMask = VK_ACCESS_HOST_READ_BIT };
	vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT, VK_PIPELINE_STAGE_HOST_BIT, 0, 1, &mb, 0, NULL, 0, NULL);
	CK(vkEndCommandBuffer(cmd));
	VkSubmitInfo si = { VK_STRUCTURE_TYPE_SUBMIT_INFO, .commandBufferCount = 1, .pCommandBuffers = &cmd };
	CK(vkQueueSubmit(queue, 1, &si, VK_NULL_HANDLE));
	CK(vkQueueWaitIdle(queue));
	REQUIRE(out[0] == 0x1234);
	printf("OK sentry-e9-cache-msl %s: cache of %zu bytes loaded, pipeline created with it, dispatch wrote 0x%x\n",
		   argv[2], size, out[0]);
	return 0;
}
