/* KosmicKrisp's process-wide compile pool (KK 0109) on the real driver: every case reads back the hash
 * each specialized compute program writes (shaders/compile_pool.comp; distinct (N, SEED) are distinct
 * programs) and compares it with the CPU's.
 *   reusable     200 programs created, then dispatched from one reusable command buffer: dispatches wait,
 *                and a program still queued is compiled by the thread that needs it
 *   frame        60 programs dispatched after a render pass from one-time-submit command buffers, frame
 *                after frame: a dispatch may be left out while its program compiles (0107), but every
 *                program must land within 30 s (urgent programs are compiled first, 0109).
 *                A fill and update after those dispatches must land in the very first frame.
 *   clear        a transfer clear is not a frame: all subsequent compute work must land at once.
 *   indirect     a cold producer replaces an indirect count of one with two. A warm consumer
 *                must write both output slots in the same one-time-submit frame.
 *   draws        an indirect buffer bound as storage must not serialize read-only draws.
 *                A fragment shader that writes it must run even in the first frame. A reusable
 *                command buffer leaves draws out as well; submitted again, it must have them all.
 *   teardown     300 programs created and destroyed at once, then the device destroyed while they are
 *                queued or compiling: destruction must return and nothing may compile into it afterwards
 *   restart      a device created after the last one went (the pool stopped and starts again)
 *   two-devices  two devices of one process on two threads; one is destroyed with its programs queued
 *                while the other's compile and run
 *   background   a device that never submits (the shader pre-cache) compiles 120 programs: the launcher's
 *                counters of what the screen waits for (steamac_kk_compile_activity_on_screen) never see
 *                them, the process-wide ones (steamac_kk_compile_activity) see all of them
 *   precache     such a device destroyed right after creating 200 programs: all of them are compiled, and
 *                creating them kept no more than 32 waiting
 *   flood        (argument "flood", run with MESA_KK_COMPILE_QUEUE_MIB=1; STEAMAC-P4/MQ) such a device
 *                creates and destroys 2000 programs as fast as it can: creation waits for the pool, so at
 *                most about 1 MiB of programs is queued at once, and every program still compiles
 *   memory       two devices flood the same 1 MiB budget concurrently; queued and running bytes
 *                must fit together, and every program must compile
 *   giant        two programs that do not fit the budget together, then small ones on another device:
 *                creating them must not wait for the first giant's compile (one worker, 1 MiB budget)
 *   pressure     limit worker starts during a backlog, reopen slots at warning and normal,
 *                then cancel another backlog on device destruction and check the counters drain
 * Order is tested by host/kosmickrisp/test/compile_queue.c; run.sh runs this with the default thread count
 * and with MESA_KK_COMPILE_THREADS=1, and with the Mesa disk cache off so every program compiles.
 * Usage: compile_pool <compile_pool.spv> */
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <pthread.h>
#include <signal.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <vulkan/vulkan.h>

#define CK(x) do { VkResult r_ = (x); if (r_) { printf("FAIL %s = %d (line %d)\n", #x, r_, __LINE__); exit(1); } } while (0)

static VkInstance inst;
static VkPhysicalDevice pd;
static uint32_t *spv;
static size_t spv_size;
static int failures;
/* Per process: Metal keeps compiled programs across processes, and a program compiled by an earlier run
 * would come from its cache at once (no dispatch left out in the frame case) */
static uint32_t salt;

struct ctx {
	VkDevice dev;
	VkQueue queue;
	VkPipelineCache cache;
	uint32_t cache_hits;
	VkDescriptorSetLayout dsl;
	VkPipelineLayout layout;
	VkShaderModule module;
	VkBuffer buf;
	VkDeviceMemory mem;
	uint32_t *map;
	VkDescriptorPool dpool;
	VkDescriptorSet set;
	VkCommandPool cpool;
	VkImage image;
	VkDeviceMemory image_mem;
	VkImageView view;
};

static uint32_t
expected(uint32_t n, uint32_t seed)
{
	uint32_t acc = seed;
	for (uint32_t i = 0; i < n; i++) {
		acc = acc * 1664525u + 1013904223u;
		acc ^= (acc >> 13) + i;
	}
	return acc;
}

static uint32_t
memory_type(uint32_t bits, VkMemoryPropertyFlags want)
{
	VkPhysicalDeviceMemoryProperties mp;
	vkGetPhysicalDeviceMemoryProperties(pd, &mp);
	for (uint32_t t = 0; t < mp.memoryTypeCount; t++)
		if ((bits & (1u << t)) && (mp.memoryTypes[t].propertyFlags & want) == want)
			return t;
	printf("FAIL no memory type 0x%x\n", want);
	exit(1);
}

static void
ctx_init(struct ctx *c, uint32_t slots, VkBufferUsageFlags usage)
{
	memset(c, 0, sizeof(*c));
	VkPhysicalDeviceVulkan13Features v13 = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES, .dynamicRendering = VK_TRUE };
	VkPhysicalDeviceFeatures2 f2 = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2, &v13 };
	f2.features.fragmentStoresAndAtomics = VK_TRUE;
	float prio = 1;
	VkDeviceQueueCreateInfo qci = { VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, .queueCount = 1, .pQueuePriorities = &prio };
	VkDeviceCreateInfo dci = { VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, &f2, .queueCreateInfoCount = 1, .pQueueCreateInfos = &qci };
	CK(vkCreateDevice(pd, &dci, NULL, &c->dev));
	vkGetDeviceQueue(c->dev, 0, 0, &c->queue);

	VkDescriptorSetLayoutBinding b = { 0, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1,
		VK_SHADER_STAGE_COMPUTE_BIT | VK_SHADER_STAGE_FRAGMENT_BIT, NULL };
	VkDescriptorSetLayoutCreateInfo dslci = { VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO, .bindingCount = 1, .pBindings = &b };
	CK(vkCreateDescriptorSetLayout(c->dev, &dslci, NULL, &c->dsl));
	VkPushConstantRange pcr = { VK_SHADER_STAGE_COMPUTE_BIT, 0, 4 };
	VkPipelineLayoutCreateInfo plci = { VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO, .setLayoutCount = 1, .pSetLayouts = &c->dsl,
		.pushConstantRangeCount = 1, .pPushConstantRanges = &pcr };
	CK(vkCreatePipelineLayout(c->dev, &plci, NULL, &c->layout));
	VkShaderModuleCreateInfo smci = { VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO, .codeSize = spv_size, .pCode = spv };
	CK(vkCreateShaderModule(c->dev, &smci, NULL, &c->module));

	VkBufferCreateInfo bci = { VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, .size = (slots + 2) * 4,
		.usage = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT | usage };
	CK(vkCreateBuffer(c->dev, &bci, NULL, &c->buf));
	VkMemoryRequirements mr;
	vkGetBufferMemoryRequirements(c->dev, c->buf, &mr);
	VkMemoryAllocateInfo mai = { VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .allocationSize = mr.size,
		.memoryTypeIndex = memory_type(mr.memoryTypeBits, VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT) };
	CK(vkAllocateMemory(c->dev, &mai, NULL, &c->mem));
	CK(vkBindBufferMemory(c->dev, c->buf, c->mem, 0));
	CK(vkMapMemory(c->dev, c->mem, 0, VK_WHOLE_SIZE, 0, (void **)&c->map));
	memset(c->map, 0, slots * 4);

	VkDescriptorPoolSize ps = { VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1 };
	VkDescriptorPoolCreateInfo dpci = { VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO, .maxSets = 1, .poolSizeCount = 1, .pPoolSizes = &ps };
	CK(vkCreateDescriptorPool(c->dev, &dpci, NULL, &c->dpool));
	VkDescriptorSetAllocateInfo dsai = { VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO, .descriptorPool = c->dpool,
		.descriptorSetCount = 1, .pSetLayouts = &c->dsl };
	CK(vkAllocateDescriptorSets(c->dev, &dsai, &c->set));
	VkDescriptorBufferInfo dbi = { c->buf, 0, VK_WHOLE_SIZE };
	VkWriteDescriptorSet w = { VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = c->set, .descriptorCount = 1,
		.descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, .pBufferInfo = &dbi };
	vkUpdateDescriptorSets(c->dev, 1, &w, 0, NULL);

	VkCommandPoolCreateInfo cpci = { VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO, .flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT };
	CK(vkCreateCommandPool(c->dev, &cpci, NULL, &c->cpool));

	/* The 4x4 target of the render pass that makes a command buffer a frame (0107) */
	VkImageCreateInfo ici = { VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, .imageType = VK_IMAGE_TYPE_2D, .format = VK_FORMAT_R8G8B8A8_UNORM,
		.extent = { 4, 4, 1 }, .mipLevels = 1, .arrayLayers = 1, .samples = VK_SAMPLE_COUNT_1_BIT,
		.usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT,
		.initialLayout = VK_IMAGE_LAYOUT_UNDEFINED };
	CK(vkCreateImage(c->dev, &ici, NULL, &c->image));
	vkGetImageMemoryRequirements(c->dev, c->image, &mr);
	VkMemoryAllocateInfo imai = { VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .allocationSize = mr.size,
		.memoryTypeIndex = memory_type(mr.memoryTypeBits, 0) };
	CK(vkAllocateMemory(c->dev, &imai, NULL, &c->image_mem));
	CK(vkBindImageMemory(c->dev, c->image, c->image_mem, 0));
	VkImageViewCreateInfo ivci = { VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO, .image = c->image, .viewType = VK_IMAGE_VIEW_TYPE_2D,
		.format = VK_FORMAT_R8G8B8A8_UNORM, .subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 } };
	CK(vkCreateImageView(c->dev, &ivci, NULL, &c->view));
}

static void
ctx_finish(struct ctx *c)
{
	vkDestroyImageView(c->dev, c->view, NULL);
	vkDestroyImage(c->dev, c->image, NULL);
	vkFreeMemory(c->dev, c->image_mem, NULL);
	vkDestroyCommandPool(c->dev, c->cpool, NULL);
	vkDestroyDescriptorPool(c->dev, c->dpool, NULL);
	vkDestroyBuffer(c->dev, c->buf, NULL);
	vkFreeMemory(c->dev, c->mem, NULL);
	vkDestroyShaderModule(c->dev, c->module, NULL);
	vkDestroyPipelineLayout(c->dev, c->layout, NULL);
	vkDestroyDescriptorSetLayout(c->dev, c->dsl, NULL);
	vkDestroyDevice(c->dev, NULL);
}

/* Program i of a case: N grows with i so the MSL sizes differ; SEED makes every one distinct, in every run */
static uint32_t prog_n(uint32_t base, uint32_t i) { return 1 + (i * 7) % 48; }
static uint32_t prog_seed(uint32_t base, uint32_t i) { return (base * 100003u + i) ^ salt; }

static VkPipeline
create_pipeline(struct ctx *c, uint32_t n, uint32_t seed)
{
	const uint32_t data[2] = { n, seed };
	const VkSpecializationMapEntry entries[2] = { { 0, 0, 4 }, { 1, 4, 4 } };
	VkSpecializationInfo si = { 2, entries, sizeof(data), data };
	VkComputePipelineCreateInfo cpci = { VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO,
		.stage = { VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_COMPUTE_BIT,
			.module = c->module, .pName = "main", .pSpecializationInfo = &si },
		.layout = c->layout };
	VkPipeline p;
	VkPipelineCreationFeedback fb = { 0 };
	VkPipelineCreationFeedbackCreateInfo feedback = { VK_STRUCTURE_TYPE_PIPELINE_CREATION_FEEDBACK_CREATE_INFO,
		.pPipelineCreationFeedback = &fb };
	if (c->cache) cpci.pNext = &feedback;
	CK(vkCreateComputePipelines(c->dev, c->cache, 1, &cpci, NULL, &p));
	if (fb.flags & VK_PIPELINE_CREATION_FEEDBACK_APPLICATION_PIPELINE_CACHE_HIT_BIT)
		c->cache_hits++;
	return p;
}

static void
record_dispatches(struct ctx *c, VkCommandBuffer cb, const VkPipeline *pipes, uint32_t count)
{
	vkCmdBindDescriptorSets(cb, VK_PIPELINE_BIND_POINT_COMPUTE, c->layout, 0, 1, &c->set, 0, NULL);
	for (uint32_t i = 0; i < count; i++) {
		vkCmdBindPipeline(cb, VK_PIPELINE_BIND_POINT_COMPUTE, pipes[i]);
		vkCmdPushConstants(cb, c->layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, 4, &i);
		vkCmdDispatch(cb, 1, 1, 1);
	}
}

static void
submit_wait(struct ctx *c, VkCommandBuffer cb)
{
	VkSubmitInfo si = { VK_STRUCTURE_TYPE_SUBMIT_INFO, .commandBufferCount = 1, .pCommandBuffers = &cb };
	CK(vkQueueSubmit(c->queue, 1, &si, VK_NULL_HANDLE));
	CK(vkQueueWaitIdle(c->queue));
}

static uint32_t
count_correct(struct ctx *c, uint32_t base, uint32_t count)
{
	uint32_t ok = 0;
	for (uint32_t i = 0; i < count; i++)
		ok += c->map[i] == expected(prog_n(base, i), prog_seed(base, i));
	return ok;
}

/* Reusable command buffer: every dispatch waits for (or itself compiles) its program */
static int
case_reusable(struct ctx *c, uint32_t base, uint32_t count)
{
	VkPipeline *pipes = calloc(count, sizeof(*pipes));
	for (uint32_t i = 0; i < count; i++)
		pipes[i] = create_pipeline(c, prog_n(base, i), prog_seed(base, i));
	if (c->cache) {
		vkDestroyPipelineCache(c->dev, c->cache, NULL);
		c->cache = VK_NULL_HANDLE;
	}
	memset(c->map, 0, count * 4);
	VkCommandBufferAllocateInfo cbai = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, .commandPool = c->cpool,
		.level = VK_COMMAND_BUFFER_LEVEL_PRIMARY, .commandBufferCount = 1 };
	VkCommandBuffer cb;
	CK(vkAllocateCommandBuffers(c->dev, &cbai, &cb));
	VkCommandBufferBeginInfo cbbi = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO };
	CK(vkBeginCommandBuffer(cb, &cbbi));
	record_dispatches(c, cb, pipes, count);
	CK(vkEndCommandBuffer(cb));
	submit_wait(c, cb);
	const uint32_t ok = count_correct(c, base, count);
	vkFreeCommandBuffers(c->dev, c->cpool, 1, &cb);
	for (uint32_t i = 0; i < count; i++)
		vkDestroyPipeline(c->dev, pipes[i], NULL);
	free(pipes);
	return ok == count ? 0 : (printf("     %u/%u correct\n", ok, count), 1);
}

static double
now_s(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return ts.tv_sec + ts.tv_nsec / 1e9;
}

/* One-time-submit frames: a render pass, then the dispatches (left out while their program compiles) */
static int
case_frame(struct ctx *c, uint32_t base, uint32_t count, int clear_only)
{
	VkPipeline *pipes = calloc(count, sizeof(*pipes));
	for (uint32_t i = 0; i < count; i++)
		pipes[i] = create_pipeline(c, prog_n(base, i), prog_seed(base, i));
	memset(c->map, 0, count * 4);
	VkCommandBufferAllocateInfo cbai = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, .commandPool = c->cpool,
		.level = VK_COMMAND_BUFFER_LEVEL_PRIMARY, .commandBufferCount = 1 };
	VkCommandBuffer cb;
	CK(vkAllocateCommandBuffers(c->dev, &cbai, &cb));
	const double deadline = now_s() + 30;
	unsigned frames = 0;
	uint32_t ok = 0, first = 0;
	const uint32_t fill = 0x12563478, update = 0xabcdef01;
	c->map[count] = c->map[count + 1] = 0;
	int failed = 0;
	do {
		CK(vkResetCommandBuffer(cb, 0));
		VkCommandBufferBeginInfo cbbi = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
			.flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT };
		CK(vkBeginCommandBuffer(cb, &cbbi));
		VkImageMemoryBarrier imb = { VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER, .dstAccessMask = VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT,
			.oldLayout = VK_IMAGE_LAYOUT_UNDEFINED, .newLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
			.srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED, .dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
			.image = c->image, .subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 } };
		if (clear_only) {
			imb.dstAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT;
			imb.newLayout = VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
			vkCmdPipelineBarrier(cb, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT, 0,
				0, NULL, 0, NULL, 1, &imb);
			VkClearColorValue zero = {0};
			vkCmdClearColorImage(cb, c->image, imb.newLayout, &zero, 1, &imb.subresourceRange);
		} else {
			vkCmdPipelineBarrier(cb, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT, 0,
				0, NULL, 0, NULL, 1, &imb);
			VkRenderingAttachmentInfo att = { VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO, .imageView = c->view,
				.imageLayout = imb.newLayout, .loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR, .storeOp = VK_ATTACHMENT_STORE_OP_STORE };
			VkRenderingInfo ri = { VK_STRUCTURE_TYPE_RENDERING_INFO, .renderArea = { { 0, 0 }, { 4, 4 } }, .layerCount = 1,
				.colorAttachmentCount = 1, .pColorAttachments = &att };
			vkCmdBeginRendering(cb, &ri);
			vkCmdEndRendering(cb);
		}
		record_dispatches(c, cb, pipes, count);
		if (!frames && !clear_only) {
			vkCmdFillBuffer(cb, c->buf, count * 4, 4, fill);
			vkCmdUpdateBuffer(cb, c->buf, (count + 1) * 4, 4, &update);
		}
		CK(vkEndCommandBuffer(cb));
		submit_wait(c, cb);
		frames++;
		/* A left-out dispatch leaves its slot as it was; a correct slot never goes wrong again */
		const uint32_t now_ok = count_correct(c, base, count);
		if (now_ok < ok) {
			printf("     slot went wrong again: %u then %u correct\n", ok, now_ok);
			return 1;
		}
		ok = now_ok;
		if (frames == 1) {
			first = ok;
			if (!clear_only && (c->map[count] != fill || c->map[count + 1] != update)) {
				printf("     first frame lost fill/update: %#x/%#x\n", c->map[count], c->map[count + 1]);
				failed = 1;
			}
		}
	} while (!clear_only && ok < count && now_s() < deadline);
	printf("     %s: %u frame(s), %u of %u dispatches ran in the first\n", clear_only ? "clear" : "frame", frames, first, count);
	vkFreeCommandBuffers(c->dev, c->cpool, 1, &cb);
	for (uint32_t i = 0; i < count; i++)
		vkDestroyPipeline(c->dev, pipes[i], NULL);
	free(pipes);
	return failed || ok != count;
}

static int
case_indirect(void)
{
	struct ctx c;
	ctx_init(&c, 5, VK_BUFFER_USAGE_INDIRECT_BUFFER_BIT);
	VkPipeline consumer = create_pipeline(&c, 0, 42);
	VkCommandBufferAllocateInfo ai = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
		.commandPool = c.cpool, .commandBufferCount = 1 };
	VkCommandBuffer cb;
	CK(vkAllocateCommandBuffers(c.dev, &ai, &cb));

	/* Warm the consumer alone so a missing producer is observable, without
	 * ever letting uninitialized counts reach the GPU. */
	VkCommandBufferBeginInfo bi = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO };
	CK(vkBeginCommandBuffer(cb, &bi));
	record_dispatches(&c, cb, &consumer, 1);
	CK(vkEndCommandBuffer(cb));
	submit_wait(&c, cb);
	c.map[0] = c.map[1] = c.map[2] = 1;
	c.map[3] = c.map[4] = 0;

	VkPipeline backlog[24];
	for (unsigned i = 0; i < 24; i++)
		backlog[i] = create_pipeline(&c, prog_n(8, i) + 48, prog_seed(8, i));
	bi.flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT;
	CK(vkResetCommandBuffer(cb, 0));
	CK(vkBeginCommandBuffer(cb, &bi));
	VkRenderingInfo ri = { VK_STRUCTURE_TYPE_RENDERING_INFO, .renderArea.extent = { 4, 4 }, .layerCount = 1 };
	vkCmdBeginRendering(cb, &ri);
	vkCmdEndRendering(cb);
	VkPipeline producer = create_pipeline(&c, 0, 2);
	record_dispatches(&c, cb, &producer, 1);
	VkMemoryBarrier mb = { VK_STRUCTURE_TYPE_MEMORY_BARRIER, .srcAccessMask = VK_ACCESS_SHADER_WRITE_BIT,
		.dstAccessMask = VK_ACCESS_INDIRECT_COMMAND_READ_BIT };
	vkCmdPipelineBarrier(cb, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT, VK_PIPELINE_STAGE_DRAW_INDIRECT_BIT,
		0, 1, &mb, 0, NULL, 0, NULL);
	vkCmdBindPipeline(cb, VK_PIPELINE_BIND_POINT_COMPUTE, consumer);
	uint32_t slot = 3;
	vkCmdPushConstants(cb, c.layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, 4, &slot);
	vkCmdDispatchIndirect(cb, c.buf, 0);
	CK(vkEndCommandBuffer(cb));
	submit_wait(&c, cb);

	int failed = c.map[0] != 2 || c.map[3] != 42 || c.map[4] != 42;
	if (failed)
		printf("     indirect groups=%u output=%u,%u (want 2 and 42,42)\n", c.map[0], c.map[3], c.map[4]);
	for (unsigned i = 0; i < 24; i++)
		vkDestroyPipeline(c.dev, backlog[i], NULL);
	vkDestroyPipeline(c.dev, producer, NULL);
	vkDestroyPipeline(c.dev, consumer, NULL);
	ctx_finish(&c);
	return failed;
}

/* One pixel per cold pipeline, the last one a producer. Salt each source
 * so that Metal's disk cache cannot turn the first frame into a warm one. */
static int
case_draws(void)
{
	static const uint32_t vert[] = {
#include "sentry_ah.vert.inc"
	};
	static const uint32_t reader[] = {
#include "compile_pool.frag.inc"
	};
	static const uint32_t writer[] = {
#include "compile_pool.writer.inc"
	};
	struct ctx c;
	ctx_init(&c, 18, VK_BUFFER_USAGE_INDIRECT_BUFFER_BIT);
	const uint32_t *code[] = { vert, reader, writer };
	const size_t size[] = { sizeof(vert), sizeof(reader), sizeof(writer) };
	VkShaderModule modules[3];
	for (unsigned i = 0; i < 3; i++) {
		VkShaderModuleCreateInfo sm = { VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO, .codeSize = size[i], .pCode = code[i] };
		CK(vkCreateShaderModule(c.dev, &sm, NULL, &modules[i]));
	}
	VkPipelineVertexInputStateCreateInfo vi = { VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO };
	VkPipelineInputAssemblyStateCreateInfo ia = { VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO,
		.topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST };
	VkViewport viewport = { 0, 0, 4, 4, 0, 1 };
	VkRect2D pixel = { .extent = { 1, 1 } };
	VkPipelineViewportStateCreateInfo vp = { VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO,
		.viewportCount = 1, .pViewports = &viewport, .scissorCount = 1, .pScissors = &pixel };
	VkPipelineRasterizationStateCreateInfo rs = { VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO,
		.polygonMode = VK_POLYGON_MODE_FILL, .cullMode = VK_CULL_MODE_NONE, .lineWidth = 1 };
	VkPipelineMultisampleStateCreateInfo ms = { VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO,
		.rasterizationSamples = VK_SAMPLE_COUNT_1_BIT };
	VkPipelineColorBlendAttachmentState blend = { .colorWriteMask = 0xf };
	VkPipelineColorBlendStateCreateInfo cb = { VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO,
		.attachmentCount = 1, .pAttachments = &blend };
	VkFormat format = VK_FORMAT_R8G8B8A8_UNORM;
	VkPipelineRenderingCreateInfo rendering = { VK_STRUCTURE_TYPE_PIPELINE_RENDERING_CREATE_INFO,
		.colorAttachmentCount = 1, .pColorAttachmentFormats = &format };
	uint32_t seed;
	VkSpecializationMapEntry entry = { 0, 0, sizeof(seed) };
	VkSpecializationInfo spec = { 1, &entry, sizeof(seed), &seed };
	VkPipelineShaderStageCreateInfo stages[] = {
		{ VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_VERTEX_BIT,
		  .module = modules[0], .pName = "main" },
		{ VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_FRAGMENT_BIT,
		  .pName = "main", .pSpecializationInfo = &spec },
	};
	VkGraphicsPipelineCreateInfo ci = { VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO, &rendering,
		.stageCount = 2, .pStages = stages, .pVertexInputState = &vi, .pInputAssemblyState = &ia,
		.pViewportState = &vp, .pRasterizationState = &rs, .pMultisampleState = &ms, .pColorBlendState = &cb,
		.layout = c.layout };
	VkCommandBufferAllocateInfo ai = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
		.commandPool = c.cpool, .commandBufferCount = 1 };
	VkCommandBuffer cmd;
	CK(vkAllocateCommandBuffers(c.dev, &ai, &cmd));
	VkPipeline pipes[16];
	int failed = 0;
	/* The first draws to an image wait (0154): draw to it once before */
	{
		seed = prog_seed(11, 16);
		stages[1].module = modules[1];
		VkPipeline first_draw;
		CK(vkCreateGraphicsPipelines(c.dev, VK_NULL_HANDLE, 1, &ci, NULL, &first_draw));
		VkCommandBufferBeginInfo bi = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
			.flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT };
		CK(vkBeginCommandBuffer(cmd, &bi));
		VkImageMemoryBarrier bar = { VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
			.dstAccessMask = VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT, .oldLayout = VK_IMAGE_LAYOUT_UNDEFINED,
			.newLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL, .image = c.image,
			.subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 } };
		vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT,
			0, 0, NULL, 0, NULL, 1, &bar);
		VkRenderingAttachmentInfo att = { VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO, .imageView = c.view,
			.imageLayout = bar.newLayout, .loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR, .storeOp = VK_ATTACHMENT_STORE_OP_STORE };
		VkRenderingInfo ri = { VK_STRUCTURE_TYPE_RENDERING_INFO, .renderArea.extent = { 4, 4 }, .layerCount = 1,
			.colorAttachmentCount = 1, .pColorAttachments = &att };
		vkCmdBeginRendering(cmd, &ri);
		vkCmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, c.layout, 0, 1, &c.set, 0, NULL);
		vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, first_draw);
		vkCmdDraw(cmd, 3, 1, 0, 0);
		vkCmdEndRendering(cmd);
		CK(vkEndCommandBuffer(cmd));
		submit_wait(&c, cmd);
		vkDestroyPipeline(c.dev, first_draw, NULL);
	}
	for (unsigned frame = 0; frame < 2; frame++) {
		c.map[0] = 0x00123456;
		c.map[1] = 1;
		VkCommandBufferBeginInfo bi = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
			.flags = frame ? 0 : VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT };
		CK(vkBeginCommandBuffer(cmd, &bi));
		VkImageMemoryBarrier bar = { VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
			.dstAccessMask = VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT, .oldLayout = VK_IMAGE_LAYOUT_UNDEFINED,
			.newLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL, .image = c.image,
			.subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 } };
		vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT,
			0, 0, NULL, 0, NULL, 1, &bar);
		VkRenderingAttachmentInfo att = { VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO, .imageView = c.view,
			.imageLayout = bar.newLayout, .loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR, .storeOp = VK_ATTACHMENT_STORE_OP_STORE };
		VkRenderingInfo ri = { VK_STRUCTURE_TYPE_RENDERING_INFO, .renderArea.extent = { 4, 4 }, .layerCount = 1,
			.colorAttachmentCount = 1, .pColorAttachments = &att };
		vkCmdBeginRendering(cmd, &ri);
		vkCmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, c.layout, 0, 1, &c.set, 0, NULL);
		for (unsigned i = 0; i < 16; i++) {
			if (!frame) {
				pixel.offset = (VkOffset2D){ i % 4, i / 4 };
				seed = prog_seed(11, i);
				stages[1].module = modules[i == 15 ? 2 : 1];
				CK(vkCreateGraphicsPipelines(c.dev, VK_NULL_HANDLE, 1, &ci, NULL, &pipes[i]));
			}
			vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, pipes[i]);
			vkCmdDraw(cmd, 3, 1, 0, 0);
		}
		vkCmdEndRendering(cmd);
		bar.srcAccessMask = bar.dstAccessMask;
		bar.dstAccessMask = VK_ACCESS_TRANSFER_READ_BIT;
		bar.oldLayout = bar.newLayout;
		bar.newLayout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;
		vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT,
			0, 0, NULL, 0, NULL, 1, &bar);
		VkBufferImageCopy copy = { .bufferOffset = 16, .imageSubresource = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1 },
			.imageExtent = { 4, 4, 1 } };
		vkCmdCopyImageToBuffer(cmd, c.image, bar.newLayout, c.buf, 1, &copy);
		CK(vkEndCommandBuffer(cmd));
		unsigned submissions = 0, skipped, first = 0;
		do {
			c.map[1] = 1;
			submit_wait(&c, cmd);
			skipped = 0;
			for (unsigned i = 0; i < 16; i++) {
				uint32_t got = c.map[4 + i], want = (0x00123456 ^ prog_seed(11, i)) | 0xff000000;
				if (i != 15 && !got)
					skipped++;
				else if (got != want)
					failed = 1;
			}
			failed |= c.map[1] != 2;
			if (!submissions)
				first = skipped;
			usleep(10000);
		} while (frame && skipped && ++submissions < 3000);
		printf("     frame %u: skipped %u/15 readers, producer wrote %u; %u left out after %u more submissions\n",
			frame, first, c.map[1], skipped, submissions);
		failed |= frame ? skipped != 0 : first == 0;
	}
	for (unsigned i = 0; i < 16; i++)
		vkDestroyPipeline(c.dev, pipes[i], NULL);
	for (unsigned i = 0; i < 3; i++)
		vkDestroyShaderModule(c.dev, modules[i], NULL);
	ctx_finish(&c);
	return failed;
}

/* Programs created and destroyed at once, then the device destroyed while they are queued */
static void
churn_and_destroy(uint32_t base, uint32_t count)
{
	struct ctx c;
	ctx_init(&c, 4, 0);
	for (uint32_t i = 0; i < count; i++)
		vkDestroyPipeline(c.dev, create_pipeline(&c, prog_n(base, i) + 40, prog_seed(base, i)), NULL);
	ctx_finish(&c);
}

/* The launcher's counters, from the loaded driver (the loader opens it RTLD_LOCAL) */
typedef void (*activity_fn)(uint32_t *pending, uint64_t *done);
static activity_fn activity, activity_on_screen;
static void (*compile_pressure)(uint32_t level);
static void (*compile_memory)(uint64_t *out);

enum {
	QUEUED_BYTES, RUNNING_BYTES, RUNNING_COUNT, WORKER_LIMIT, BUDGET_BYTES, PEAK_BYTES, MEMORY_FIELDS,
};

static void
find_counters(void)
{
	for (uint32_t i = 0; i < _dyld_image_count(); i++) {
		/* By file name: this program's own path has "host-kosmickrisp" in it */
		const char *name = _dyld_get_image_name(i);
		const char *base = strrchr(name, '/');
		void *h = strstr(base ? base + 1 : name, "libvulkan_kosmickrisp") ? dlopen(name, RTLD_NOLOAD | RTLD_LAZY) : NULL;
		if (!h)
			continue;
		activity = (activity_fn)dlsym(h, "steamac_kk_compile_activity");
		activity_on_screen = (activity_fn)dlsym(h, "steamac_kk_compile_activity_on_screen");
		compile_pressure = dlsym(h, "steamac_kk_compile_pressure");
		compile_memory = dlsym(h, "steamac_kk_compile_memory");
		return;
	}
}

/* Programs of a device that never submits: compiled, counted process-wide, never on screen */
static int
case_background(uint32_t base, uint32_t count)
{
	if (!activity || !activity_on_screen) {
		printf("     background: the driver's counters were not found\n");
		return 1;
	}
	struct ctx c;
	ctx_init(&c, 4, 0);
	uint32_t pending, screen_pending;
	uint64_t done0, done, screen_done0, screen_done;
	activity(&pending, &done0);
	activity_on_screen(&screen_pending, &screen_done0);
	VkPipeline *pipes = malloc(count * sizeof(*pipes));
	for (uint32_t i = 0; i < count; i++)
		pipes[i] = create_pipeline(&c, prog_n(base, i) + 40, prog_seed(base, i));
	int failed = 0;
	uint32_t peak = 0;
	const double deadline = now_s() + 60;
	for (;;) {
		activity(&pending, &done);
		activity_on_screen(&screen_pending, &screen_done);
		peak = pending > peak ? pending : peak;
		if (screen_pending != 0 || screen_done != screen_done0) {
			printf("     background: on screen %u queued, %llu compiled\n", screen_pending,
			       (unsigned long long)(screen_done - screen_done0));
			failed = 1;
			break;
		}
		if (done - done0 >= count)
			break;
		if (now_s() > deadline) {
			printf("     background: %llu of %u compiled in 60 s\n", (unsigned long long)(done - done0), count);
			failed = 1;
			break;
		}
		usleep(2000);
	}
	if (!failed)
		printf("     background: %u programs compiled, up to %u queued at once, none counted on screen\n", count, peak);
	for (uint32_t i = 0; i < count; i++)
		vkDestroyPipeline(c.dev, pipes[i], NULL);
	free(pipes);
	ctx_finish(&c);
	return failed;
}

/* The pre-cache goes once it created a title's pipelines: they are compiled by then, or the title starts without them */
static int
case_precache(uint32_t base, uint32_t count)
{
	struct ctx c;
	uint32_t pending, peak = 0;
	uint64_t done0, done;
	activity(&pending, &done0);
	ctx_init(&c, 4, 0);
	for (uint32_t i = 0; i < count; i++) {
		vkDestroyPipeline(c.dev, create_pipeline(&c, prog_n(base, i) + 40, prog_seed(base, i)), NULL);
		activity(&pending, &done);
		peak = pending > peak ? pending : peak;
	}
	ctx_finish(&c);
	activity(&pending, &done);
	printf("     pre-cache: %llu of %u programs compiled when its device is destroyed, up to %u queued at once\n",
	       (unsigned long long)(done - done0), count, peak);
	return done - done0 != count || peak > 40;
}

/* STEAMAC-P4/MQ: the pre-cache's created-and-destroyed programs stayed queued without bound */
static int
case_flood(uint32_t base, uint32_t count)
{
	find_counters();
	if (!activity) {
		printf("     flood: the driver's counters were not found\n");
		return 1;
	}
	struct ctx c;
	ctx_init(&c, 4, 0);
	uint32_t pending, peak = 0;
	uint64_t done0, done;
	activity(&pending, &done0);
	for (uint32_t i = 0; i < count; i++) {
		vkDestroyPipeline(c.dev, create_pipeline(&c, prog_n(base, i) + 40, prog_seed(base, i)), NULL);
		activity(&pending, &done);
		peak = pending > peak ? pending : peak;
	}
	const double deadline = now_s() + 60;
	while (activity(&pending, &done), done - done0 < count && now_s() < deadline)
		usleep(2000);
	ctx_finish(&c);
	printf("     flood: %u programs created and destroyed, up to %u queued or compiling at once, %llu compiled\n",
	       count, peak, (unsigned long long)(done - done0));
	/* About 3 KiB each (MSL and the program) in a 1 MiB budget, plus one compiling per worker */
	return peak > count / 4 || done - done0 < count;
}

static int
expect_drained(uint64_t expected_done, uint32_t limit)
{
	uint64_t mem[MEMORY_FIELDS], done;
	uint32_t pending;
	const double deadline = now_s() + 30;
	do {
		compile_memory(mem);
		activity(&pending, &done);
		if (!mem[QUEUED_BYTES] && !mem[RUNNING_BYTES] && !mem[RUNNING_COUNT] && !pending)
			break;
		usleep(1000);
	} while (now_s() < deadline);

	if (mem[WORKER_LIMIT] != limit || mem[QUEUED_BYTES] || mem[RUNNING_BYTES] ||
	    mem[RUNNING_COUNT] || pending || done < expected_done) {
		printf("     drain: queued=%llu bytes, running=%llu bytes (%llu jobs), "
		       "limit=%llu (want %u), pending=%u, compiled=%llu (want at least %llu)\n",
		       mem[QUEUED_BYTES], mem[RUNNING_BYTES], mem[RUNNING_COUNT], mem[WORKER_LIMIT],
		       limit, pending, done, expected_done);
		return 1;
	}
	return 0;
}

struct memory_producer {
	struct ctx ctx;
	uint32_t base;
	bool saw_queued_and_running;
	bool bad_running;
};

enum { memory_jobs = 340, memory_budget = 1 << 20 };
static pthread_mutex_t producer_start = PTHREAD_MUTEX_INITIALIZER;

static void *
thread_memory_producer(void *data)
{
	struct memory_producer *p = data;
	pthread_mutex_lock(&producer_start);
	pthread_mutex_unlock(&producer_start);
	for (uint32_t i = 0; i < memory_jobs; i++) {
		vkDestroyPipeline(p->ctx.dev,
		                  create_pipeline(&p->ctx, prog_n(p->base, i) + 40, prog_seed(p->base, i)), NULL);
		uint64_t mem[MEMORY_FIELDS];
		compile_memory(mem);
		p->saw_queued_and_running |= mem[QUEUED_BYTES] && mem[RUNNING_BYTES] && mem[RUNNING_COUNT] == 1;
		p->bad_running |= mem[RUNNING_COUNT] > 1 || (mem[RUNNING_BYTES] != 0) != (mem[RUNNING_COUNT] != 0);
	}
	return NULL;
}

static int
case_memory(void)
{
	struct memory_producer p[2] = {{ .base = 11 }, { .base = 12 }};
	pthread_t threads[2];
	uint32_t pending;
	uint64_t done0, mem[MEMORY_FIELDS];
	activity(&pending, &done0);
	compile_pressure(2);
	pthread_mutex_lock(&producer_start);
	for (unsigned i = 0; i < 2; i++) {
		ctx_init(&p[i].ctx, 4, 0);
		/* On screen: one that is not creates no more than 32 programs ahead */
		CK(vkQueueSubmit(p[i].ctx.queue, 1, &(VkSubmitInfo){ VK_STRUCTURE_TYPE_SUBMIT_INFO }, VK_NULL_HANDLE));
		if (pthread_create(&threads[i], NULL, thread_memory_producer, &p[i])) {
			printf("FAIL creating compile producer thread\n");
			exit(1);
		}
	}
	pthread_mutex_unlock(&producer_start);
	for (unsigned i = 0; i < 2; i++)
		pthread_join(threads[i], NULL);

	int failed = expect_drained(done0 + 2 * memory_jobs, 1);
	compile_memory(mem);
	printf("     two devices: %u jobs, peak tracked %llu/%u bytes\n",
	       2 * memory_jobs, mem[PEAK_BYTES], memory_budget);
	failed |= p[0].bad_running || p[1].bad_running ||
	          !(p[0].saw_queued_and_running || p[1].saw_queued_and_running) ||
	          mem[BUDGET_BYTES] != memory_budget || mem[PEAK_BYTES] > memory_budget ||
	          mem[PEAK_BYTES] < memory_budget / 2;
	for (unsigned i = 0; i < 2; i++)
		ctx_finish(&p[i].ctx);
	return failed | expect_drained(done0 + 2 * memory_jobs, 0);
}

static void
create_backlog(struct ctx *c, uint32_t base, uint32_t count)
{
	for (uint32_t i = 0; i < count; i++)
		vkDestroyPipeline(c->dev, create_pipeline(c, prog_n(base, i) + 40, prog_seed(base, i)), NULL);
}

/* A ring thread that waits in vkCreate*Pipelines stops the guest's whole GPU queue. */
static int
case_giant(void)
{
	enum { small_jobs = 20 };
	struct ctx a, b;
	static const uint32_t code[] = {
#include "compile_pool_giant.comp.inc"
	};
	ctx_init(&a, 4, 0);
	ctx_init(&b, 4, 0);
	VkShaderModuleCreateInfo sm = { VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO, .codeSize = sizeof(code), .pCode = code };
	vkDestroyShaderModule(a.dev, a.module, NULL);
	CK(vkCreateShaderModule(a.dev, &sm, NULL, &a.module));
	uint32_t pending;
	uint64_t done0, done[2], mem[MEMORY_FIELDS];
	activity(&pending, &done0);
	const double start = now_s();
	for (uint32_t i = 0; i < 2; i++)
		vkDestroyPipeline(a.dev, create_pipeline(&a, i, prog_seed(14, i)), NULL);
	const double giants = now_s();
	activity(&pending, &done[0]);
	compile_memory(mem);
	const uint64_t held = mem[QUEUED_BYTES] + mem[RUNNING_BYTES];
	create_backlog(&b, 15, small_jobs);
	const double small = now_s();
	activity(&pending, &done[1]);
	int failed = expect_drained(done0 + 2 + small_jobs, 1);
	printf("     giants: %llu KiB held, created in %.0f ms with %llu compiled; "
	       "%u small in %.0f ms with %llu compiled; all compiled after %.0f ms\n",
	       held >> 10, (giants - start) * 1e3, done[0] - done0, small_jobs, (small - giants) * 1e3,
	       done[1] - done0, (now_s() - start) * 1e3);
	failed |= held <= mem[BUDGET_BYTES] || done[0] != done0 || done[1] != done0;
	ctx_finish(&a);
	ctx_finish(&b);
	return failed;
}

static int
wait_for_workers(uint32_t limit, bool reducing)
{
	const double deadline = now_s() + 5;
	uint64_t mem[MEMORY_FIELDS], done, until = 0;
	uint32_t pending;
	do {
		compile_memory(mem);
		if (mem[WORKER_LIMIT] != limit || !mem[QUEUED_BYTES] ||
		    (mem[RUNNING_COUNT] > limit && (!reducing || until)))
			break;
		activity(&pending, &done);
		if (!until && mem[RUNNING_COUNT] == limit && mem[RUNNING_BYTES])
			until = done + 4;
		if (until && done >= until)
			return 0;
		usleep(200);
	} while (now_s() < deadline);
	printf("     worker limit=%llu, running=%llu, backlog=%llu (wanted progress with %u workers)\n",
	       mem[WORKER_LIMIT], mem[RUNNING_COUNT], mem[QUEUED_BYTES], limit);
	return 1;
}

static int
case_pressure(uint32_t threads)
{
	enum { jobs = 120 };
	struct ctx c, keep_alive;
	uint32_t pending;
	uint64_t done0, done;
	uint64_t mem[MEMORY_FIELDS + 2] = { [0] = 123, [MEMORY_FIELDS + 1] = 456 };
	compile_pressure(2);
	ctx_init(&c, 4, 0);
	compile_memory(mem + 1);
	int failed = mem[0] != 123 || mem[MEMORY_FIELDS + 1] != 456 ||
	             mem[1 + WORKER_LIMIT] != 1 || mem[1 + BUDGET_BYTES] != 0;

	activity(&pending, &done0);
	create_backlog(&c, 13, jobs);
	failed |= wait_for_workers(1, false);
	compile_pressure(1);
	failed |= wait_for_workers(threads > 2 ? 2 : threads, false);
	compile_pressure(0);
	failed |= wait_for_workers(threads, false);
	compile_pressure(2);
	failed |= wait_for_workers(1, true);
	failed |= case_reusable(&c, 15, 4);
	failed |= expect_drained(done0 + jobs + 4, 1);

	ctx_init(&keep_alive, 4, 0);
	activity(&pending, &done0);
	create_backlog(&c, 14, jobs);
	ctx_finish(&c);
	activity(&pending, &done);
	if (done - done0 >= jobs) {
		printf("     cancellation: all %d programs compiled before device destruction\n", jobs);
		failed = 1;
	}
	failed |= expect_drained(done, 1);
	compile_pressure(0);
	failed |= case_reusable(&keep_alive, 16, 4);
	failed |= expect_drained(done + 4, threads);
	ctx_finish(&keep_alive);
	return failed | expect_drained(done + 4, 0);
}

static void *
thread_reusable(void *arg)
{
	struct ctx c;
	ctx_init(&c, 120, 0);
	*(int *)arg = case_reusable(&c, 7, 120);
	ctx_finish(&c);
	return NULL;
}

static void
report(const char *name, int failed)
{
	printf("%s compile pool: %s\n", failed ? "FAIL" : "OK  ", name);
	failures += failed != 0;
}

/* #107: merge two caches with disjoint programs. A second merge must not
 * duplicate the inline payload or turn a disk key back into a full entry. */
static int
cache_case(struct ctx *c, const char *path, const char *mode)
{
	enum { programs = 32, budget = 16 * 1024 };
	VkPipelineCacheCreateInfo ci = { VK_STRUCTURE_TYPE_PIPELINE_CACHE_CREATE_INFO };
	if (!strcmp(mode, "save") || !strcmp(mode, "standalone")) {
		VkPipelineCache dst;
		CK(vkCreatePipelineCache(c->dev, &ci, NULL, &dst));
		size_t empty;
		CK(vkGetPipelineCacheData(c->dev, dst, &empty, NULL));
		for (unsigned base = 1; base <= 2; base++) {
			CK(vkCreatePipelineCache(c->dev, &ci, NULL, &c->cache));
			for (unsigned i = 0; i < programs; i++)
				vkDestroyPipeline(c->dev, create_pipeline(c, prog_n(base, i), prog_seed(base, i)), NULL);
			CK(vkMergePipelineCaches(c->dev, dst, 1, &c->cache));
			CK(vkMergePipelineCaches(c->dev, dst, 1, &c->cache));
			vkDestroyPipelineCache(c->dev, c->cache, NULL);
			c->cache = VK_NULL_HANDLE;
		}

		size_t size;
		CK(vkGetPipelineCacheData(c->dev, dst, &size, NULL));
		/* Two records per program (NIR, shader); allow for keys and alignment. */
		printf("     %s: %zu bytes for %d programs\n", mode, size, 2 * programs);
		if (!strcmp(mode, "save") ? (size <= budget / 2 || size > budget + 4 * programs * 64)
		                          : size < budget * 2)
			return printf("FAIL unexpected cache size\n");
		void *buf = malloc(size);
		size_t short_size = empty + 7;
		if (vkGetPipelineCacheData(c->dev, dst, &short_size, buf) != VK_INCOMPLETE || short_size != empty)
			return printf("FAIL partial header: %zu, expected %zu\n", short_size, empty);
		short_size = size / 2;
		if (vkGetPipelineCacheData(c->dev, dst, &short_size, buf) != VK_INCOMPLETE || short_size <= empty)
			return printf("FAIL partial cache: %zu\n", short_size);
		ci.initialDataSize = short_size;
		ci.pInitialData = buf;
		VkPipelineCache prefix;
		CK(vkCreatePipelineCache(c->dev, &ci, NULL, &prefix));
		vkDestroyPipelineCache(c->dev, prefix, NULL);
		size_t written = size;
		CK(vkGetPipelineCacheData(c->dev, dst, &written, buf));
		if (written != size) return printf("FAIL wrote %zu of %zu bytes\n", written, size);
		/* As in nir_cache.c: Mesa stores the record count just after the Vulkan header.
		 * Compare counts, not byte sizes: rehashing can change which record is last
		 * and thus how much trailing alignment padding is omitted. */
		uint32_t records;
		memcpy(&records, (char *)buf + sizeof(VkPipelineCacheHeaderVersionOne), sizeof(records));
		if (records != 4 * programs) return printf("FAIL merged %u records, expected %d\n", records, 4 * programs);
		vkDestroyPipelineCache(c->dev, dst, NULL);
		FILE *file = fopen(path, "wb");
		if (!file || fwrite(buf, 1, size, file) != size || fclose(file)) return printf("FAIL write cache\n");
		free(buf);
		return 0;
	}

	FILE *file = fopen(path, "rb");
	if (!file || fseek(file, 0, SEEK_END)) return printf("FAIL open cache\n");
	ci.initialDataSize = ftell(file);
	rewind(file);
	void *buf = malloc(ci.initialDataSize);
	if (fread(buf, 1, ci.initialDataSize, file) != ci.initialDataSize) return printf("FAIL read cache\n");
	fclose(file);
	ci.pInitialData = buf;
	for (unsigned base = 1; base <= 2; base++) {
		CK(vkCreatePipelineCache(c->dev, &ci, NULL, &c->cache));
		/* Dispatch after destroying the cache, even when every program was restored from disk. */
		if (case_reusable(c, base, programs)) return 1;
	}
	free(buf);
	printf("     %s: %u/%d application cache hits\n", mode, c->cache_hits, 2 * programs);
	return !strcmp(mode, "cold") ? c->cache_hits >= programs : c->cache_hits != 2 * programs;
}

static void
on_alarm(int sig)
{
	(void)sig;
	static const char msg[] = "FAIL compile pool: hung (120 s)\n";
	write(1, msg, sizeof(msg) - 1);
	_exit(1);
}

int
main(int argc, char **argv)
{
	if (argc < 2 || argc > 4 ||
	    (argc == 3 && strcmp(argv[2], "draws") && strcmp(argv[2], "flood") && strcmp(argv[2], "memory") && strcmp(argv[2], "giant") && strcmp(argv[2], "pressure"))) {
		fprintf(stderr, "usage: %s <compile_pool.spv> [draws | flood | memory | giant | pressure | cache_file save|standalone|warm|cold]\n",
		        argv[0]);
		return 2;
	}
	signal(SIGALRM, on_alarm);
	alarm(120);
	setvbuf(stdout, NULL, _IONBF, 0);
	salt = (uint32_t)time(NULL) * 2654435761u ^ (uint32_t)getpid() << 16;

	FILE *f = fopen(argv[1], "rb");
	if (!f) { printf("FAIL open %s\n", argv[1]); return 1; }
	fseek(f, 0, SEEK_END);
	spv_size = ftell(f);
	fseek(f, 0, SEEK_SET);
	spv = malloc(spv_size);
	if (fread(spv, 1, spv_size, f) != spv_size) { printf("FAIL read %s\n", argv[1]); return 1; }
	fclose(f);

	VkApplicationInfo app = { VK_STRUCTURE_TYPE_APPLICATION_INFO, .apiVersion = VK_API_VERSION_1_3 };
	VkInstanceCreateInfo ici = { VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app };
	CK(vkCreateInstance(&ici, NULL, &inst));
	uint32_t n = 1;
	if (vkEnumeratePhysicalDevices(inst, &n, &pd) < 0 || !n) { printf("FAIL no physical device\n"); return 1; }
	const char *threads = getenv("MESA_KK_COMPILE_THREADS");
	printf("     compile pool threads: %s\n", threads ? threads : "default");
	if (argc == 3) {
		if (!strcmp(argv[2], "draws")) {
			report("indirect storage waits for writers but not readers", case_draws());
		} else if (!strcmp(argv[2], "flood")) {
			report("a flood of destroyed programs waits for the pool", case_flood(10, 2000));
		} else {
			find_counters();
			if (!activity || !compile_pressure || !compile_memory)
				report("the driver's pressure and memory hooks were found", 1);
			else if (!strcmp(argv[2], "memory"))
				report("two concurrent devices share queued and running memory", case_memory());
			else if (!strcmp(argv[2], "giant"))
				report("creating programs does not wait for a giant one", case_giant());
			else if (threads && atoi(threads) > 0)
				report("pressure limits, recovery and cancellation", case_pressure(atoi(threads)));
			else
				report("pressure case requires MESA_KK_COMPILE_THREADS", 1);
		}
		vkDestroyInstance(inst, NULL);
		return failures != 0;
	}

	struct ctx c;
	ctx_init(&c, 200, 0);
	if (argc == 4) {
		salt = 0; /* Replay identical programs across processes. */
		report("pipeline cache", cache_case(&c, argv[2], argv[3]));
		ctx_finish(&c);
		vkDestroyInstance(inst, NULL);
		return failures != 0;
	}
	report("reusable command buffer, 200 programs", case_reusable(&c, 1, 200));
	report("one-time-submit frames, fill/update and 60 programs land", case_frame(&c, 2, 60, 0));
	report("compute after a transfer clear, no skipped dispatches", case_frame(&c, 9, 12, 1));
	ctx_finish(&c);
	report("cold producer updates indirect group count before dispatch", case_indirect());

	churn_and_destroy(3, 300);
	report("device destroyed with 300 destroyed programs queued", 0);

	/* The pool stopped with the last device: a new one starts it again */
	ctx_init(&c, 40, 0);
	report("pool restarted for a new device", case_reusable(&c, 4, 40));

	/* Two devices: one compiles and runs on a thread while the other is torn down with its queue */
	int thread_failed = -1;
	pthread_t t;
	pthread_create(&t, NULL, thread_reusable, &thread_failed);
	churn_and_destroy(5, 300);
	pthread_join(t, NULL);
	report("two devices, one destroyed while the other compiles", thread_failed);
	report("first device still works after the others", case_reusable(&c, 6, 40));
	ctx_finish(&c);

	/* Alone in the process (the pool restarts for it): nothing else compiles meanwhile */
	find_counters();
	report("a device that never submits is not on screen", case_background(8, 120));
	report("a device that never submits leaves nothing uncompiled", case_precache(17, 200));

	vkDestroyInstance(inst, NULL);
	return failures != 0;
}
