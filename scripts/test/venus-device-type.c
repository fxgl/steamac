/* Run in the ARM64 guest with KosmicKrisp. Build with Vulkan headers and -ldl.
 * Run once without STEAMAC_VENUS_DISCRETE, then with 0, 1 and an invalid value.
 * Only the reported type should change. No application or engine name is set.
 */
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <vulkan/vulkan.h>

#define LOAD(fn) PFN_##fn fn = (PFN_##fn)dlsym(loader, #fn); if (!fn) return 1
#define CHECK(expr) do { if ((expr) != VK_SUCCESS) { fprintf(stderr, "failed: %s\n", #expr); return 1; } } while (0)

int main(void)
{
    void *loader = dlopen("libvulkan.so.1", RTLD_NOW);
    if (!loader) return 1;
    LOAD(vkCreateInstance);
    LOAD(vkEnumeratePhysicalDevices);
    LOAD(vkGetPhysicalDeviceProperties);
    LOAD(vkGetPhysicalDeviceProperties2);
    LOAD(vkGetPhysicalDeviceMemoryProperties);
    LOAD(vkGetPhysicalDeviceImageFormatProperties);
    LOAD(vkDestroyInstance);
    VkApplicationInfo app = { .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO, .apiVersion = VK_API_VERSION_1_2 };
    VkInstanceCreateInfo ci = { .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app };
    VkInstance instance;
    CHECK(vkCreateInstance(&ci, NULL, &instance));
    VkPhysicalDevice gpu;
    uint32_t count = 1;
    CHECK(vkEnumeratePhysicalDevices(instance, &count, &gpu));
    if (count != 1) return 1;

    VkPhysicalDeviceProperties legacy;
    vkGetPhysicalDeviceProperties(gpu, &legacy);
    VkPhysicalDeviceProperties2 props = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2 };
    vkGetPhysicalDeviceProperties2(gpu, &props);
    const char *opt = getenv("STEAMAC_VENUS_DISCRETE");
    VkPhysicalDeviceType expected = opt && !strcmp(opt, "1") ?
        VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU : VK_PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU;
    VkPhysicalDeviceMemoryProperties mem;
    vkGetPhysicalDeviceMemoryProperties(gpu, &mem);
    VkImageFormatProperties linear;
    CHECK(vkGetPhysicalDeviceImageFormatProperties(gpu, VK_FORMAT_R8G8B8A8_UNORM,
          VK_IMAGE_TYPE_2D, VK_IMAGE_TILING_LINEAR, VK_IMAGE_USAGE_SAMPLED_BIT, 0, &linear));
    vkDestroyInstance(instance, NULL);
    printf("type=%u/%u heaps=%u bytes=%llu linear mips=%u layers=%u\n",
           legacy.deviceType, props.properties.deviceType, mem.memoryHeapCount,
           (unsigned long long)mem.memoryHeaps[0].size, linear.maxMipLevels, linear.maxArrayLayers);
    return legacy.deviceType != expected || props.properties.deviceType != expected ||
           !mem.memoryHeapCount || linear.maxMipLevels != 1 || linear.maxArrayLayers != 1;
}
