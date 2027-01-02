/* A descriptor pool that runs out of one descriptor type asks the host driver (guest/mesa 0013, #172): sets
 * past the pool sizes are usable and do not overlap the others, a refusal leaves the pool as it was, and
 * maxSets holds. After the first refusal the sizes are the limit: an application that goes on copes with it.
 *
 * Build for the guest and run it in SteamOS:
 *   clang --target=aarch64-linux-gnu --sysroot=$SYSROOT --gcc-toolchain=$SYSROOT/usr -fuse-ld=lld \
 *       -I <Vulkan headers> scripts/test/venus-descriptor-pool.c -ldl -o venus-descriptor-pool
 * with SYSROOT and clang from `guest/neptune/build.sh --print-toolchains`. */
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#define VK_NO_PROTOTYPES
#include <vulkan/vulkan.h>

/* layout(local_size_x = 1) in;
 * layout(push_constant) uniform P { uint v; };
 * layout(set = 0, binding = 0) buffer B { uint o; };
 * void main() { o = v; } */
static const uint32_t spirv[] = {
	0x07230203, 0x00010000, 0, 20, 0, 0x00020011, 1, 0x0003000e, 0, 1,
	0x0005000f, 5, 1, 0x6e69616d, 0,                 /* OpEntryPoint GLCompute %1 "main" */
	0x00060010, 1, 17, 1, 1, 1,                      /* LocalSize 1 1 1 */
	0x00050048, 6, 0, 35, 0, 0x00030047, 6, 2,       /* %6 Block */
	0x00050048, 8, 0, 35, 0, 0x00030047, 8, 3,       /* %8 BufferBlock */
	0x00040047, 10, 34, 0, 0x00040047, 10, 33, 0,    /* %10 set 0 binding 0 */
	0x00020013, 2, 0x00030021, 3, 2,                 /* void, fn */
	0x00040015, 4, 32, 0, 0x0004002b, 4, 5, 0,       /* uint, 0 */
	0x0003001e, 6, 4, 0x00040020, 7, 9, 6,           /* P, ptr PushConstant */
	0x0003001e, 8, 4, 0x00040020, 9, 2, 8,           /* B, ptr Uniform */
	0x0004003b, 9, 10, 2, 0x0004003b, 7, 11, 9,      /* variables */
	0x00040020, 12, 9, 4, 0x00040020, 13, 2, 4,
	0x00050036, 2, 1, 0, 3, 0x000200f8, 14,
	0x00050041, 12, 15, 11, 5, 0x0004003d, 4, 16, 15,
	0x00050041, 13, 17, 10, 5, 0x0003003e, 17, 16,
	0x000100fd, 0x00010038,
};

static PFN_vkGetInstanceProcAddr get;
#define FN(i, n) PFN_##n n = (PFN_##n)get(i, #n)
#define MUST(x)                                                     \
	do {                                                        \
		VkResult r_ = (x);                                  \
		if (r_) {                                           \
			printf("FAIL %s: %d\n", #x, r_);            \
			return 1;                                   \
		}                                                   \
	} while (0)
#define CHECK(name, cond, ...)                                      \
	do {                                                        \
		int ok_ = !!(cond);                                 \
		printf("%s %s: ", ok_ ? "OK" : "FAIL", name);       \
		printf(__VA_ARGS__);                                \
		puts("");                                           \
		failed |= !ok_;                                     \
	} while (0)

enum { STORAGE = 4, UNIFORM = 4096, SETS = 64, TIMED = 2000 };

static double now_us(void)
{
	struct timespec t;
	clock_gettime(CLOCK_MONOTONIC, &t);
	return t.tv_sec * 1e6 + t.tv_nsec / 1e3;
}

static int pool_error(VkResult r)
{
	return r == VK_ERROR_OUT_OF_POOL_MEMORY || r == VK_ERROR_FRAGMENTED_POOL;
}

int main(void)
{
	void *lib = dlopen("libvulkan.so.1", RTLD_NOW);
	if (!lib || !(get = (PFN_vkGetInstanceProcAddr)dlsym(lib, "vkGetInstanceProcAddr")))
		return puts("FAIL no Vulkan loader"), 1;
	FN(NULL, vkCreateInstance);
	VkApplicationInfo app = { VK_STRUCTURE_TYPE_APPLICATION_INFO, .apiVersion = VK_API_VERSION_1_2 };
	VkInstanceCreateInfo ici = { VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app };
	VkInstance in;
	MUST(vkCreateInstance(&ici, NULL, &in));
	FN(in, vkEnumeratePhysicalDevices);
	FN(in, vkGetPhysicalDeviceProperties);
	FN(in, vkGetPhysicalDeviceMemoryProperties);
	FN(in, vkCreateDevice);
	FN(in, vkGetDeviceQueue);
	FN(in, vkCreateBuffer);
	FN(in, vkGetBufferMemoryRequirements);
	FN(in, vkAllocateMemory);
	FN(in, vkBindBufferMemory);
	FN(in, vkMapMemory);
	FN(in, vkCreateDescriptorSetLayout);
	FN(in, vkCreateDescriptorPool);
	FN(in, vkResetDescriptorPool);
	FN(in, vkDestroyDescriptorPool);
	FN(in, vkAllocateDescriptorSets);
	FN(in, vkFreeDescriptorSets);
	FN(in, vkUpdateDescriptorSets);
	FN(in, vkCreatePipelineLayout);
	FN(in, vkCreateShaderModule);
	FN(in, vkCreateComputePipelines);
	FN(in, vkCreateCommandPool);
	FN(in, vkAllocateCommandBuffers);
	FN(in, vkBeginCommandBuffer);
	FN(in, vkEndCommandBuffer);
	FN(in, vkCmdBindPipeline);
	FN(in, vkCmdBindDescriptorSets);
	FN(in, vkCmdPushConstants);
	FN(in, vkCmdDispatch);
	FN(in, vkQueueSubmit);
	FN(in, vkQueueWaitIdle);

	VkPhysicalDevice all[8], pd = NULL;
	uint32_t count = 8;
	vkEnumeratePhysicalDevices(in, &count, all);
	VkPhysicalDeviceProperties props;
	for (uint32_t i = 0; i < count && !pd; i++) {
		vkGetPhysicalDeviceProperties(all[i], &props);
		if (props.deviceType != VK_PHYSICAL_DEVICE_TYPE_CPU)
			pd = all[i];
	}
	if (!pd)
		return puts("FAIL no Venus device"), 1;
	puts(props.deviceName);
	VkDeviceQueueCreateInfo qi = { VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, .queueCount = 1, .pQueuePriorities = (float[]){ 1 } };
	VkDeviceCreateInfo di = { VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, .queueCreateInfoCount = 1, .pQueueCreateInfos = &qi };
	VkDevice d;
	MUST(vkCreateDevice(pd, &di, NULL, &d));
	VkQueue queue;
	vkGetDeviceQueue(d, 0, 0, &queue);

	enum { STEP = 256 };
	VkBufferCreateInfo bi = { VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, .size = STEP * SETS, .usage = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT };
	VkBuffer buffer;
	MUST(vkCreateBuffer(d, &bi, NULL, &buffer));
	VkMemoryRequirements mr;
	vkGetBufferMemoryRequirements(d, buffer, &mr);
	VkPhysicalDeviceMemoryProperties mp;
	vkGetPhysicalDeviceMemoryProperties(pd, &mp);
	const VkMemoryPropertyFlags want = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
	uint32_t type = 0;
	while (type < mp.memoryTypeCount && !((mr.memoryTypeBits >> type & 1) && (mp.memoryTypes[type].propertyFlags & want) == want))
		type++;
	VkMemoryAllocateInfo mi = { VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .allocationSize = mr.size, .memoryTypeIndex = type };
	VkDeviceMemory memory;
	MUST(vkAllocateMemory(d, &mi, NULL, &memory));
	MUST(vkBindBufferMemory(d, buffer, memory, 0));
	uint8_t *map;
	MUST(vkMapMemory(d, memory, 0, VK_WHOLE_SIZE, 0, (void **)&map));

	VkDescriptorSetLayout storage, uniform;
	VkDescriptorSetLayoutBinding b = { 0, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1, VK_SHADER_STAGE_COMPUTE_BIT };
	VkDescriptorSetLayoutCreateInfo li = { VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO, .bindingCount = 1, .pBindings = &b };
	MUST(vkCreateDescriptorSetLayout(d, &li, NULL, &storage));
	b.descriptorType = VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER;
	MUST(vkCreateDescriptorSetLayout(d, &li, NULL, &uniform));

	VkPushConstantRange pr = { VK_SHADER_STAGE_COMPUTE_BIT, 0, 4 };
	VkPipelineLayoutCreateInfo pli = { VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO, .setLayoutCount = 1, .pSetLayouts = &storage, .pushConstantRangeCount = 1, .pPushConstantRanges = &pr };
	VkPipelineLayout pl;
	MUST(vkCreatePipelineLayout(d, &pli, NULL, &pl));
	VkShaderModuleCreateInfo si = { VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO, .codeSize = sizeof(spirv), .pCode = spirv };
	VkShaderModule module;
	MUST(vkCreateShaderModule(d, &si, NULL, &module));
	VkComputePipelineCreateInfo cpi = { VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO, .stage = { VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_COMPUTE_BIT, .module = module, .pName = "main" }, .layout = pl };
	VkPipeline pipeline;
	MUST(vkCreateComputePipelines(d, NULL, 1, &cpi, NULL, &pipeline));
	VkCommandPoolCreateInfo cci = { VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO };
	VkCommandPool commands;
	MUST(vkCreateCommandPool(d, &cci, NULL, &commands));

	int failed = 0;
	VkDescriptorPoolSize sizes[] = { { VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, STORAGE }, { VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, UNIFORM } };
	VkDescriptorPoolCreateInfo pi = { VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO, .maxSets = SETS, .poolSizeCount = 2, .pPoolSizes = sizes };
	VkDescriptorPool pool;
	VkDescriptorSet sets[SETS + 1];
	VkDescriptorSetAllocateInfo ai = { VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO, .descriptorSetCount = 1, .pSetLayouts = &storage };

	/* Flag 0 and FREE_DESCRIPTOR_SET take different paths in Venus; after a reset the pool starts over. */
	for (int round = 0; round < 4; round++) {
		if (round % 2 == 0) {
			pi.flags = round ? VK_DESCRIPTOR_POOL_CREATE_FREE_DESCRIPTOR_SET_BIT : 0;
			MUST(vkCreateDescriptorPool(d, &pi, NULL, &pool));
			ai.descriptorPool = pool;
		} else {
			MUST(vkResetDescriptorPool(d, pool, 0));
		}
		VkDescriptorSetLayout both[] = { storage, storage, storage, uniform, storage, storage };
		VkResult r = VK_SUCCESS;
		uint32_t n = 0;
		/* Storage buffers run out in the middle of this one. */
		ai.descriptorSetCount = 6;
		ai.pSetLayouts = both;
		r = vkAllocateDescriptorSets(d, &ai, sets);
		int null = 0;
		for (int i = 0; i < 6; i++)
			null += !sets[i];
		char name[64];
		snprintf(name, sizeof(name), "%s pool%s, 5 storage buffers of %d", round < 2 ? "plain" : "freeable", round % 2 ? " after a reset" : "", STORAGE);
		CHECK(name, !r && !null, "result %d, %d null sets", r, null);
		if (r)
			continue;
		sets[3] = sets[5]; /* only storage sets from here on */
		n = 5;
		ai.descriptorSetCount = 1;
		ai.pSetLayouts = &storage;
		while (n < SETS - 1 && !(r = vkAllocateDescriptorSets(d, &ai, &sets[n])))
			n++;
		memset(map, 0xff, STEP * SETS);
		for (uint32_t i = 0; i < n; i++) {
			VkDescriptorBufferInfo info = { buffer, STEP * i, 4 };
			VkWriteDescriptorSet w = { VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = sets[i], .descriptorCount = 1, .descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, .pBufferInfo = &info };
			vkUpdateDescriptorSets(d, 1, &w, 0, NULL);
		}
		VkCommandBufferAllocateInfo cai = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, .commandPool = commands, .commandBufferCount = 1 };
		VkCommandBuffer c;
		MUST(vkAllocateCommandBuffers(d, &cai, &c));
		VkCommandBufferBeginInfo begin = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO };
		MUST(vkBeginCommandBuffer(c, &begin));
		vkCmdBindPipeline(c, VK_PIPELINE_BIND_POINT_COMPUTE, pipeline);
		for (uint32_t i = 0; i < n; i++) {
			vkCmdBindDescriptorSets(c, VK_PIPELINE_BIND_POINT_COMPUTE, pl, 0, 1, &sets[i], 0, NULL);
			vkCmdPushConstants(c, pl, VK_SHADER_STAGE_COMPUTE_BIT, 0, 4, &i);
			vkCmdDispatch(c, 1, 1, 1);
		}
		MUST(vkEndCommandBuffer(c));
		VkSubmitInfo submit = { VK_STRUCTURE_TYPE_SUBMIT_INFO, .commandBufferCount = 1, .pCommandBuffers = &c };
		MUST(vkQueueSubmit(queue, 1, &submit, NULL));
		MUST(vkQueueWaitIdle(queue));
		uint32_t wrong = 0;
		for (uint32_t i = 0; i < n; i++)
			wrong += *(uint32_t *)(map + STEP * i) != i;
		CHECK("  every set has its own memory", !wrong && n > STORAGE, "%u sets, %u wrong, last result %d", n, wrong, r);
		if (round == 3) {
			MUST(vkFreeDescriptorSets(d, pool, 2, sets));
			r = vkAllocateDescriptorSets(d, &ai, sets);
			CHECK("  a freed set can be allocated again", !r && sets[0], "result %d", r);
		}
		if (round % 2)
			vkDestroyDescriptorPool(d, pool, NULL);
	}

	/* The cost of asking. Freeable with one layout: one more path in Venus. */
	static VkDescriptorSet many[TIMED];
	pi.maxSets = TIMED * 2;
	for (int ask = 0; ask < 2; ask++) {
		sizes[0].descriptorCount = ask ? 1 : TIMED;
		pi.flags = ask ? VK_DESCRIPTOR_POOL_CREATE_FREE_DESCRIPTOR_SET_BIT : 0;
		sizes[1].descriptorCount = TIMED * 2;
		MUST(vkCreateDescriptorPool(d, &pi, NULL, &pool));
		ai.descriptorPool = pool;
		vkQueueWaitIdle(queue);
		double t = now_us();
		int n = 0;
		while (n < TIMED && !vkAllocateDescriptorSets(d, &ai, &many[n]))
			n++;
		CHECK(ask ? "past the sizes" : "within the sizes", n == TIMED, "%d sets, %.1f us each", n, (now_us() - t) / (n ? n : 1));
		vkDestroyDescriptorPool(d, pool, NULL);
	}

	/* No slack: the host refuses, and what the sizes do cover still works. */
	pi.flags = 0;
	sizes[1].descriptorCount = 2;
	pi.maxSets = 1 << 16;
	sizes[0].descriptorCount = 1 << 14;
	MUST(vkCreateDescriptorPool(d, &pi, NULL, &pool));
	ai.descriptorPool = pool;
	VkDescriptorSetLayoutBinding big = { 0, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1 << 18, VK_SHADER_STAGE_COMPUTE_BIT };
	VkDescriptorSetLayout huge;
	li.pBindings = &big;
	MUST(vkCreateDescriptorSetLayout(d, &li, NULL, &huge));
	VkDescriptorSetLayout mixed[] = { uniform, huge };
	ai.descriptorSetCount = 2;
	ai.pSetLayouts = mixed;
	sets[0] = sets[1] = (VkDescriptorSet)(uintptr_t)1;
	VkResult r = vkAllocateDescriptorSets(d, &ai, sets);
	CHECK("a set larger than the pool", pool_error(r) && !sets[0] && !sets[1], "result %d", r);
	VkDescriptorSetLayout two[] = { uniform, uniform };
	ai.pSetLayouts = two;
	r = vkAllocateDescriptorSets(d, &ai, sets);
	CHECK("  sets the sizes cover after it", !r && sets[0] && sets[1], "result %d", r);
	vkDestroyDescriptorPool(d, pool, NULL);

	/* maxSets is a limit drivers do enforce: it does not go to the host. */
	pi.maxSets = 2;
	MUST(vkCreateDescriptorPool(d, &pi, NULL, &pool));
	ai.descriptorPool = pool;
	r = vkAllocateDescriptorSets(d, &ai, sets);
	ai.descriptorSetCount = 1;
	VkResult r2 = vkAllocateDescriptorSets(d, &ai, sets);
	CHECK("maxSets", !r && pool_error(r2), "results %d, %d", r, r2);
	vkDestroyDescriptorPool(d, pool, NULL);

	/* DXVK fills each pool until it fails: no round trips for the rest of every pool. */
	ai.pSetLayouts = &storage;
	pi.maxSets = TIMED;
	sizes[0].descriptorCount = STORAGE;
	sizes[1].descriptorCount = TIMED;
	MUST(vkCreateDescriptorPool(d, &pi, NULL, &pool));
	ai.descriptorPool = pool;
	int n = 0;
	while (n < TIMED && !(r = vkAllocateDescriptorSets(d, &ai, &many[n])))
		n++;
	CHECK("after a refusal the sizes are the limit", n == STORAGE && pool_error(r), "%d sets, result %d", n, r);
	vkDestroyDescriptorPool(d, pool, NULL);
	return failed;
}
