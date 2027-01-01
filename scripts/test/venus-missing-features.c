/* An application that enables depthBounds and wideLines without asking gets a device (guest/mesa 0011, #172).
 * The features must still be reported as the device has them, and a device that enables another missing
 * feature must still fail.
 *
 * Build for the guest and run it in SteamOS:
 *   clang --target=aarch64-linux-gnu --sysroot=$SYSROOT --gcc-toolchain=$SYSROOT/usr -fuse-ld=lld \
 *       -I <Vulkan headers> scripts/test/venus-missing-features.c -ldl -o venus-missing-features
 * with SYSROOT and clang from `guest/neptune/build.sh --print-toolchains`. */
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#define VK_NO_PROTOTYPES
#include <vulkan/vulkan.h>

static PFN_vkGetInstanceProcAddr get;
#define FN(i, n) PFN_##n n = (PFN_##n)get(i, #n)

int main(void)
{
	void *lib = dlopen("libvulkan.so.1", RTLD_NOW);
	if (!lib || !(get = (PFN_vkGetInstanceProcAddr)dlsym(lib, "vkGetInstanceProcAddr"))) {
		puts("FAIL no Vulkan loader");
		return 1;
	}
	FN(NULL, vkCreateInstance);
	VkApplicationInfo app = { VK_STRUCTURE_TYPE_APPLICATION_INFO, .apiVersion = VK_API_VERSION_1_2 };
	VkInstanceCreateInfo ici = { VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app };
	VkInstance instance;
	if (vkCreateInstance(&ici, NULL, &instance))
		return puts("FAIL vkCreateInstance"), 1;
	FN(instance, vkEnumeratePhysicalDevices);
	FN(instance, vkGetPhysicalDeviceFeatures);
	FN(instance, vkGetPhysicalDeviceProperties);
	FN(instance, vkCreateDevice);
	FN(instance, vkDestroyDevice);
	VkPhysicalDevice all[8], pd = NULL;
	uint32_t count = 8;
	vkEnumeratePhysicalDevices(instance, &count, all);
	VkPhysicalDeviceProperties props;
	for (uint32_t i = 0; i < count && !pd; i++) {
		vkGetPhysicalDeviceProperties(all[i], &props);
		if (props.deviceType != VK_PHYSICAL_DEVICE_TYPE_CPU)
			pd = all[i];
	}
	if (!pd)
		return puts("FAIL no Venus device"), 1;
	VkPhysicalDeviceFeatures has;
	vkGetPhysicalDeviceFeatures(pd, &has);
	printf("%s: depthBounds %u, wideLines %u, pipelineStatisticsQuery %u\n", props.deviceName, has.depthBounds,
	       has.wideLines, has.pipelineStatisticsQuery);

	int failed = 0;
	for (int c = 0; c < 4; c++) {
		static const char *const names[] = { "pEnabledFeatures", "features2 first", "features2 last", "another missing feature" };
		VkDeviceQueueCreateInfo queue = { VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, .queueCount = 1, .pQueuePriorities = (float[]){ 1 } };
		VkPhysicalDeviceFeatures2 f2 = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2, .features = { .depthBounds = 1, .wideLines = 1 } };
		VkPhysicalDeviceVulkan12Features f12 = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES, .timelineSemaphore = 1 };
		VkPhysicalDeviceVulkan11Features f11 = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_1_FEATURES, .multiview = 1 };
		VkPhysicalDeviceFeatures plain = f2.features;
		VkDeviceCreateInfo ci = { VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, .queueCreateInfoCount = 1, .pQueueCreateInfos = &queue };
		if (c == 0) {
			ci.pEnabledFeatures = &plain;
		} else if (c == 2) {
			f11.pNext = &f12;
			f12.pNext = &f2;
			ci.pNext = &f11;
		} else {
			f2.pNext = &f12;
			f12.pNext = &f11;
			ci.pNext = &f2;
			f2.features.pipelineStatisticsQuery = c == 3;
		}
		const int want = c < 3 || has.pipelineStatisticsQuery;
		VkDevice device = NULL;
		VkResult r = vkCreateDevice(pd, &ci, NULL, &device);
		const int ok = (r == VK_SUCCESS) == want && f2.features.depthBounds && f2.features.wideLines;
		printf("%s %s: %d\n", ok ? "OK" : "FAIL", names[c], r);
		failed |= !ok;
		if (device)
			vkDestroyDevice(device, NULL);
	}
	return failed;
}
