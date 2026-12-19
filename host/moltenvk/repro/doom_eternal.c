/* #172: DOOM Eternal requests both features even if the driver reports them unavailable. */
#include <stdio.h>
#include <stdlib.h>
#include <vulkan/vulkan.h>

#define CK(x) do { VkResult r_ = (x); if (r_) { fprintf(stderr, "FAIL %s = %d (line %d)\n", #x, r_, __LINE__); exit(1); } } while (0)

static void check(const char *name, VkBool32 doom)
{
	VkApplicationInfo app = { VK_STRUCTURE_TYPE_APPLICATION_INFO, .pApplicationName = name, .apiVersion = VK_API_VERSION_1_2 };
	VkInstanceCreateInfo ici = { VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app };
	VkInstance inst;
	CK(vkCreateInstance(&ici, NULL, &inst));
	uint32_t count = 1;
	VkPhysicalDevice pd;
	if (vkEnumeratePhysicalDevices(inst, &count, &pd) < 0 || !count) {
		fprintf(stderr, "FAIL no Vulkan physical device\n");
		exit(1);
	}
	VkPhysicalDeviceFeatures2 f = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2 };
	VkPhysicalDeviceProperties p;
	vkGetPhysicalDeviceFeatures2(pd, &f);
	vkGetPhysicalDeviceProperties(pd, &p);
	if (f.features.wideLines != doom || (doom && !f.features.depthBounds) ||
	    p.limits.lineWidthRange[0] != 1 || p.limits.lineWidthRange[1] != 1) {
		fprintf(stderr, "FAIL %s: depthBounds=%u wideLines=%u range=[%g, %g]\n",
		        name ? name : "(unnamed)", f.features.depthBounds, f.features.wideLines,
		        p.limits.lineWidthRange[0], p.limits.lineWidthRange[1]);
		exit(1);
	}
	if (doom) {
		float priority = 1;
		VkDeviceQueueCreateInfo queue = { VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
			.queueCount = 1, .pQueuePriorities = &priority };
		f.features = (VkPhysicalDeviceFeatures){ .depthBounds = VK_TRUE, .wideLines = VK_TRUE };
		VkDeviceCreateInfo ci = { VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, &f,
			.queueCreateInfoCount = 1, .pQueueCreateInfos = &queue };
		VkDevice dev;
		CK(vkCreateDevice(pd, &ci, NULL, &dev));
		vkDestroyDevice(dev, NULL);
	}
	vkDestroyInstance(inst, NULL);
}

int main(void)
{
	check(NULL, VK_FALSE);
	check("DOOMEternal", VK_TRUE);
	check("DOOMEternalx64vk.exe", VK_FALSE);
	puts("OK DOOM Eternal device creation and per-instance feature reporting");
	return 0;
}
