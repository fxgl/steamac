/*
 * Destroying a resource after the memory it was bound to (Detroit: Become Human took the VM down with
 * "mutex lock failed: Invalid argument", STEAMAC-10Y/AZ).
 *   alias:   two aliasable images share an allocation dedicated to the first; the memory is freed, then both go.
 *   owner:   the dedicated image goes first; the alias is still viewed, then destroyed after the memory.
 *   refused: a buffer and an image are bound to memory dedicated to another image, which fails; the memory is
 *            freed, then they go.
 */
#include <stdio.h>
#include <stdlib.h>
#include <vulkan/vulkan.h>

#define CK(x) do { VkResult r_ = (x); if (r_) { printf("FAIL %s = %d (line %d)\n", #x, r_, __LINE__); exit(1); } } while (0)

static VkDevice dev;

static VkImage image(VkImageCreateFlags flags)
{
	VkImageCreateInfo ci = { VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, .flags = flags, .imageType = VK_IMAGE_TYPE_2D,
		.format = VK_FORMAT_R8G8B8A8_UNORM, .extent = { 256, 256, 1 }, .mipLevels = 1, .arrayLayers = 1,
		.samples = VK_SAMPLE_COUNT_1_BIT, .tiling = VK_IMAGE_TILING_OPTIMAL,
		.usage = VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT };
	VkImage img;
	CK(vkCreateImage(dev, &ci, NULL, &img));
	return img;
}

static VkDeviceMemory dedicated(VkImage img)
{
	VkMemoryRequirements mr;
	vkGetImageMemoryRequirements(dev, img, &mr);
	VkMemoryDedicatedAllocateInfo di = { VK_STRUCTURE_TYPE_MEMORY_DEDICATED_ALLOCATE_INFO, .image = img };
	VkMemoryAllocateInfo ai = { VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, &di, mr.size, (uint32_t)__builtin_ctz(mr.memoryTypeBits) };
	VkDeviceMemory mem;
	CK(vkAllocateMemory(dev, &ai, NULL, &mem));
	return mem;
}

static void view(VkImage img)
{
	VkImageViewCreateInfo ci = { VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO, .image = img, .viewType = VK_IMAGE_VIEW_TYPE_2D,
		.format = VK_FORMAT_R8G8B8A8_UNORM, .subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 } };
	VkImageView v;
	CK(vkCreateImageView(dev, &ci, NULL, &v));
	vkDestroyImageView(dev, v, NULL);
}

int main(void)
{
	VkApplicationInfo app = { VK_STRUCTURE_TYPE_APPLICATION_INFO, .apiVersion = VK_API_VERSION_1_3 };
	VkInstanceCreateInfo ici = { VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app };
	VkInstance inst;
	VkPhysicalDevice pd;
	uint32_t n = 1;
	CK(vkCreateInstance(&ici, NULL, &inst));
	if (vkEnumeratePhysicalDevices(inst, &n, &pd) < 0 || !n) { printf("FAIL no physical device\n"); return 1; }
	float prio = 1;
	VkDeviceQueueCreateInfo qci = { VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, .queueCount = 1, .pQueuePriorities = &prio };
	VkDeviceCreateInfo dci = { VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, .queueCreateInfoCount = 1, .pQueueCreateInfos = &qci };
	CK(vkCreateDevice(pd, &dci, NULL, &dev));

	for (int i = 0; i < 20; i++) {
		VkImage a = image(VK_IMAGE_CREATE_ALIAS_BIT), b = image(VK_IMAGE_CREATE_ALIAS_BIT);
		VkDeviceMemory mem = dedicated(a);
		CK(vkBindImageMemory(dev, a, mem, 0));
		CK(vkBindImageMemory(dev, b, mem, 0));
		if (i & 1) {
			vkDestroyImage(dev, a, NULL);
			view(b);
			vkFreeMemory(dev, mem, NULL);
		} else {
			view(b);
			vkFreeMemory(dev, mem, NULL);
			vkDestroyImage(dev, a, NULL);
		}
		vkDestroyImage(dev, b, NULL);

		VkImage own = image(0), other = image(0);
		VkBufferCreateInfo bci = { VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, .size = 4096, .usage = VK_BUFFER_USAGE_TRANSFER_DST_BIT };
		VkBuffer buf;
		CK(vkCreateBuffer(dev, &bci, NULL, &buf));
		mem = dedicated(own);
		CK(vkBindImageMemory(dev, own, mem, 0));
		if (vkBindImageMemory(dev, other, mem, 0) == VK_SUCCESS || vkBindBufferMemory(dev, buf, mem, 0) == VK_SUCCESS) {
			printf("FAIL dedicated memory accepted another resource\n");
			return 1;
		}
		vkFreeMemory(dev, mem, NULL);
		vkDestroyImage(dev, other, NULL);
		vkDestroyBuffer(dev, buf, NULL);
		vkDestroyImage(dev, own, NULL);
	}
	vkDestroyDevice(dev, NULL);
	vkDestroyInstance(inst, NULL);
	printf("dedicated_alias OK\n");
	return 0;
}
