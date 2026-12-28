/*
 * Heap of many command buffers. Counter-Strike 2 keeps about 4100, most of them reset: KosmicKrisp's list of a
 * recording's commands (for submitting it again) took 80 KiB in each, 320 MiB together.
 *
 *   heap    4096 command buffers, recorded with a few commands and reset, then recorded again: what each holds
 *   replay  a recording of 6000 vkCmdUpdateBuffer, whose list needs buffers of every size, submitted twice: the
 *           second submission (KosmicKrisp replays the list) must write every value again
 */
#include <malloc/malloc.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <vulkan/vulkan.h>

#define CK(x) do { VkResult r_ = (x); if (r_) { printf("FAIL %s = %d (line %d)\n", #x, r_, __LINE__); exit(1); } } while (0)
#define COUNT 4096u
#define UPDATES 6000u
#define WORDS 8u

static VkDevice dev;

static double heap_kib(void)
{
	malloc_statistics_t s;
	malloc_zone_statistics(NULL, &s);
	return (double)s.size_in_use / 1024;
}

static void record(VkCommandBuffer cmd, VkBuffer buffer)
{
	CK(vkBeginCommandBuffer(cmd, &(VkCommandBufferBeginInfo){ VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO }));
	for (uint32_t i = 0; i < 4; i++) vkCmdFillBuffer(cmd, buffer, i * 16, 16, i);
	CK(vkEndCommandBuffer(cmd));
}

int main(void)
{
	VkInstance instance;
	VkApplicationInfo app = { VK_STRUCTURE_TYPE_APPLICATION_INFO, .apiVersion = VK_API_VERSION_1_3 };
	CK(vkCreateInstance(&(VkInstanceCreateInfo){ VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app }, NULL, &instance));
	uint32_t n = 1;
	VkPhysicalDevice pd;
	if (vkEnumeratePhysicalDevices(instance, &n, &pd) < 0 || !n) { printf("FAIL no physical device\n"); return 1; }
	float priority = 1;
	VkDeviceQueueCreateInfo qi = { VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, .queueCount = 1, .pQueuePriorities = &priority };
	CK(vkCreateDevice(pd, &(VkDeviceCreateInfo){ VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, .queueCreateInfoCount = 1,
		.pQueueCreateInfos = &qi }, NULL, &dev));
	VkQueue queue;
	vkGetDeviceQueue(dev, 0, 0, &queue);
	const VkDeviceSize size = UPDATES * WORDS * 4;
	VkBuffer buffer;
	CK(vkCreateBuffer(dev, &(VkBufferCreateInfo){ VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, .size = size,
		.usage = VK_BUFFER_USAGE_TRANSFER_DST_BIT }, NULL, &buffer));
	VkMemoryRequirements mr;
	vkGetBufferMemoryRequirements(dev, buffer, &mr);
	VkPhysicalDeviceMemoryProperties mp;
	vkGetPhysicalDeviceMemoryProperties(pd, &mp);
	const VkMemoryPropertyFlags want = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
	uint32_t type = 0;
	while (type < mp.memoryTypeCount && !((mr.memoryTypeBits >> type & 1) && (mp.memoryTypes[type].propertyFlags & want) == want)) type++;
	if (type == mp.memoryTypeCount) { printf("FAIL no memory type\n"); return 1; }
	VkDeviceMemory memory;
	CK(vkAllocateMemory(dev, &(VkMemoryAllocateInfo){ VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .allocationSize = mr.size,
		.memoryTypeIndex = type }, NULL, &memory));
	CK(vkBindBufferMemory(dev, buffer, memory, 0));
	uint32_t *map;
	CK(vkMapMemory(dev, memory, 0, VK_WHOLE_SIZE, 0, (void **)&map));
	VkCommandPool pool;
	CK(vkCreateCommandPool(dev, &(VkCommandPoolCreateInfo){ VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
		.flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT }, NULL, &pool));
	int failures = 0;

	/* Recorded one after the other, so that few Metal allocators exist: this counts the driver's own memory */
	static VkCommandBuffer cmds[COUNT];
	VkCommandBufferAllocateInfo ai = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, .commandPool = pool,
		.commandBufferCount = 1 };
	CK(vkAllocateCommandBuffers(dev, &ai, cmds));
	record(cmds[0], buffer);
	CK(vkResetCommandBuffer(cmds[0], 0));
	const double before = heap_kib();
	ai.commandBufferCount = COUNT - 1;
	CK(vkAllocateCommandBuffers(dev, &ai, cmds + 1));
	for (uint32_t i = 1; i < COUNT; i++) {
		record(cmds[i], buffer);
		CK(vkResetCommandBuffer(cmds[i], 0));
	}
	const double each = (heap_kib() - before) / (COUNT - 1), limit = 32;
	printf("%s %u reset command buffers hold %.1f KiB of heap each (limit %.0f)\n", each < limit ? "OK  " : "FAIL", COUNT, each, limit);
	failures += each >= limit;

	VkCommandBuffer cmd = cmds[0];
	CK(vkBeginCommandBuffer(cmd, &(VkCommandBufferBeginInfo){ VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO }));
	for (uint32_t i = 0; i < UPDATES; i++) {
		uint32_t words[WORDS];
		for (uint32_t w = 0; w < WORDS; w++) words[w] = (i * WORDS + w) * 2654435761u;
		vkCmdUpdateBuffer(cmd, buffer, i * sizeof(words), sizeof(words), words);
	}
	CK(vkEndCommandBuffer(cmd));
	for (uint32_t pass = 0; pass < 2; pass++) {
		memset(map, 0, size);
		CK(vkQueueSubmit(queue, 1, &(VkSubmitInfo){ VK_STRUCTURE_TYPE_SUBMIT_INFO, .commandBufferCount = 1, .pCommandBuffers = &cmd },
			VK_NULL_HANDLE));
		CK(vkQueueWaitIdle(queue));
		uint32_t wrong = 0;
		for (uint32_t i = 0; i < UPDATES * WORDS; i++) wrong += map[i] != i * 2654435761u;
		printf("%s submission %u of a recording of %u updates: %u of %u words wrong\n", wrong ? "FAIL" : "OK  ", pass + 1, UPDATES,
			wrong, UPDATES * WORDS);
		failures += wrong != 0;
	}
	return failures != 0;
}
