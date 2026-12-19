/* Verify a Vulkan submission over Dozen under Proton. */
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <windows.h>
#include <vulkan/vulkan.h>

#define CHECK(call) do { \
    VkResult result = (call); \
    if (result != VK_SUCCESS) { \
        printf("%s failed (%d)\n", #call, result); \
        exit(1); \
    } \
} while (0)

enum buffer_mode { BASIC, POOLED, DEDICATED };

static int check_buffer(VkPhysicalDevice physical_device, VkDevice device, VkQueue queue,
                        uint32_t family, enum buffer_mode mode);

int main(void)
{
    if (!freopen("dozen-windowless.log", "w", stdout))
        return 1;
    setvbuf(stdout, NULL, _IONBF, 0);
    VkApplicationInfo app = {
        .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO,
        .pApplicationName = "Steamac Dozen probe",
        .apiVersion = VK_API_VERSION_1_2,
    };
    VkInstanceCreateInfo instance_info = {
        .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
        .pApplicationInfo = &app,
    };
    VkInstance instance;
    CHECK(vkCreateInstance(&instance_info, NULL, &instance));

    /* The private test prefix exposes one adapter. */
    uint32_t count = 1;
    VkPhysicalDevice physical_device;
    CHECK(vkEnumeratePhysicalDevices(instance, &count, &physical_device));
    if (count != 1) {
        printf("Expected one physical device, got %u\n", count);
        return 1;
    }
    VkPhysicalDeviceDriverProperties driver = {
        .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DRIVER_PROPERTIES,
    };
    VkPhysicalDeviceProperties2 properties = {
        .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2,
        .pNext = &driver,
    };
    vkGetPhysicalDeviceProperties2(physical_device, &properties);
    printf("Vulkan driver %s (%d), device %s\n",
           driver.driverName, driver.driverID, properties.properties.deviceName);
    if (driver.driverID != VK_DRIVER_ID_MESA_DOZEN)
        return 1;

    uint32_t family_count = 0;
    vkGetPhysicalDeviceQueueFamilyProperties(physical_device, &family_count, NULL);
    VkQueueFamilyProperties *families = calloc(family_count, sizeof(*families));
    if (!families)
        return 1;
    vkGetPhysicalDeviceQueueFamilyProperties(physical_device, &family_count, families);
    uint32_t family = 0;
    while (family < family_count && !(families[family].queueFlags & VK_QUEUE_GRAPHICS_BIT))
        family++;
    free(families);
    if (family == family_count) {
        puts("No graphics queue");
        return 1;
    }

    const float priority = 1.0f;
    VkDeviceQueueCreateInfo queue_info = {
        .sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
        .queueFamilyIndex = family,
        .queueCount = 1,
        .pQueuePriorities = &priority,
    };
    VkDeviceCreateInfo device_info = {
        .sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
        .queueCreateInfoCount = 1,
        .pQueueCreateInfos = &queue_info,
    };
    VkDevice device;
    CHECK(vkCreateDevice(physical_device, &device_info, NULL, &device));
    if (!GetModuleHandleA("steamac-gptk.dll"))
        return 1;
    puts("Vulkan device created");
    VkQueue queue;
    vkGetDeviceQueue(device, family, 0, &queue);

    int failed = check_buffer(physical_device, device, queue, family, BASIC);
    failed |= check_buffer(physical_device, device, queue, family, POOLED);
    failed |= check_buffer(physical_device, device, queue, family, DEDICATED);
    vkDestroyDevice(device, NULL);
    vkDestroyInstance(instance, NULL);
    return failed;
}

static int check_buffer(VkPhysicalDevice physical_device, VkDevice device, VkQueue queue,
                        uint32_t family, enum buffer_mode mode)
{
    const uint32_t expected = 0x13579bdf;
    enum { FILL_BYTES = (8u << 20) + 12, WORDS = 512, BYTES = WORDS * sizeof(uint32_t) };
    const int persistent = mode != BASIC;
    VkBufferCreateInfo buffer_info = {
        .sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
        .size = persistent ? 2 * BYTES : FILL_BYTES,
        .usage = VK_BUFFER_USAGE_TRANSFER_DST_BIT | (persistent ? VK_BUFFER_USAGE_TRANSFER_SRC_BIT : 0),
    };
    VkBuffer buffer;
    CHECK(vkCreateBuffer(device, &buffer_info, NULL, &buffer));
    VkMemoryRequirements requirements;
    VkPhysicalDeviceMemoryProperties memory_properties;
    vkGetBufferMemoryRequirements(device, buffer, &requirements);
    vkGetPhysicalDeviceMemoryProperties(physical_device, &memory_properties);
    const VkMemoryPropertyFlags required =
        VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
    uint32_t type = 0;
    while (type < memory_properties.memoryTypeCount) {
        if ((requirements.memoryTypeBits & (UINT32_C(1) << type)) &&
            (memory_properties.memoryTypes[type].propertyFlags & required) == required)
            break;
        type++;
    }
    if (type == memory_properties.memoryTypeCount) {
        vkDestroyBuffer(device, buffer, NULL);
        puts("No host-visible coherent buffer memory");
        return 1;
    }
    VkMemoryAllocateInfo allocation = {
        .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
        .allocationSize = requirements.size,
        .memoryTypeIndex = type,
    };
    VkMemoryDedicatedAllocateInfo dedicated = {
        .sType = VK_STRUCTURE_TYPE_MEMORY_DEDICATED_ALLOCATE_INFO,
        .buffer = buffer,
    };
    VkDeviceSize offset = 0;
    if (mode == POOLED) {
        /* Match DXVK's 32-bit host-visible pools, with a nonzero binding offset. */
        offset = requirements.alignment;
        allocation.allocationSize = 16u << 20;
        if (offset > allocation.allocationSize || requirements.size > allocation.allocationSize - offset) {
            vkDestroyBuffer(device, buffer, NULL);
            puts("Buffer does not fit in the test pool");
            return 1;
        }
    } else if (mode == DEDICATED) {
        allocation.pNext = &dedicated;
    }
    VkDeviceMemory memory;
    CHECK(vkAllocateMemory(device, &allocation, NULL, &memory));
    CHECK(vkBindBufferMemory(device, buffer, memory, offset));

    VkCommandPoolCreateInfo pool_info = {
        .sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
        .queueFamilyIndex = family,
    };
    VkCommandPool pool;
    CHECK(vkCreateCommandPool(device, &pool_info, NULL, &pool));
    VkCommandBufferAllocateInfo command_info = {
        .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
        .commandPool = pool,
        .level = VK_COMMAND_BUFFER_LEVEL_PRIMARY,
        .commandBufferCount = 1,
    };
    VkCommandBuffer command;
    CHECK(vkAllocateCommandBuffers(device, &command_info, &command));
    VkCommandBufferBeginInfo begin = {
        .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
    };
    CHECK(vkBeginCommandBuffer(command, &begin));
    if (persistent) {
        VkBufferCopy copy = { .srcOffset = 0, .dstOffset = BYTES, .size = BYTES };
        vkCmdCopyBuffer(command, buffer, buffer, 1, &copy);
    } else {
        /* A short prefix, two complete upload chunks and a partial tail. */
        vkCmdFillBuffer(command, buffer, 0, sizeof(expected), ~expected);
        vkCmdFillBuffer(command, buffer, sizeof(expected), VK_WHOLE_SIZE, expected);
    }
    VkMemoryBarrier barrier = {
        .sType = VK_STRUCTURE_TYPE_MEMORY_BARRIER,
        .srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT,
        .dstAccessMask = VK_ACCESS_HOST_READ_BIT,
    };
    vkCmdPipelineBarrier(command, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_HOST_BIT,
                         0, 1, &barrier, 0, NULL, 0, NULL);
    CHECK(vkEndCommandBuffer(command));
    VkSubmitInfo submit = {
        .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO,
        .commandBufferCount = 1,
        .pCommandBuffers = &command,
    };
    void *mapped;
    int failed = 0;
    if (persistent) {
        CHECK(vkMapMemory(device, memory, offset, buffer_info.size, 0, &mapped));
        uint32_t *words = mapped;
        for (unsigned frame = 1; frame <= 8 && !failed; ++frame) {
            for (unsigned i = 0; i < WORDS; ++i) {
                words[i] = (frame << 16) | i;
                words[i + WORDS] = 0;
            }
            CHECK(vkQueueSubmit(queue, 1, &submit, VK_NULL_HANDLE));
            CHECK(vkQueueWaitIdle(queue));
            for (unsigned i = 0; i < WORDS; ++i) {
                uint32_t want = (frame << 16) | i;
                if (words[i + WORDS] != want) {
                    printf("Frame %u word %u got %#" PRIx32 ", expected %#" PRIx32 "\n",
                           frame, i, words[i + WORDS], want);
                    failed = 1;
                    break;
                }
            }
        }
        printf("Persistent %s copy %s\n", mode == POOLED ? "pooled" : "dedicated",
               failed ? "FAILED" : "passed");
    } else {
        CHECK(vkQueueSubmit(queue, 1, &submit, VK_NULL_HANDLE));
        CHECK(vkQueueWaitIdle(queue));
        CHECK(vkMapMemory(device, memory, 0, VK_WHOLE_SIZE, 0, &mapped));
        const uint32_t *words = mapped;
        for (unsigned i = 0; i < FILL_BYTES / sizeof(*words); ++i) {
            if (words[i] != (i ? expected : ~expected)) {
                printf("Fill mismatch at word %u, got %#" PRIx32 "\n", i, words[i]);
                failed = 1;
                break;
            }
        }
        if (!failed)
            puts("Dozen Vulkan GPU readback passed");
    }
    vkUnmapMemory(device, memory);
    vkDestroyCommandPool(device, pool, NULL);
    vkDestroyBuffer(device, buffer, NULL);
    vkFreeMemory(device, memory, NULL);
    return failed;
}
