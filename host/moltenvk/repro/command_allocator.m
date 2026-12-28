/* STEAMAC-AK/AP/AN/AX: compare real Metal 4 allocator heaps (not included
 * in MTLDevice.currentAllocatedSize) with the launcher's sampled peak.
 * Check bounded storage over completed render/compute recordings and readback
 * across implicit/explicit/pool resets, replay and abandoned recordings.
 * STEAMAC-N2/N3 (REPRO_ALLOCATOR_RACE): a commit's storage returned on the
 * feedback thread while a sibling grew storage in the same allocator broke
 * IOGPU's accounting; releasing the allocator aborted in
 * -[IOGPUMetalDeviceShmemPool dealloc].
 * CS2 (REPRO_ALLOCATOR_KEPT): completed command buffers that are not reset,
 * and secondary ones, must not keep an allocator each. Nor must the pools of
 * a loading burst that nothing records with any more (REPRO_ALLOCATOR_UNUSED).
 */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <objc/runtime.h>
#import <mach-o/dyld.h>
#include <vulkan/vulkan.h>
#include <inttypes.h>
#include <dlfcn.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <unistd.h>
#include <stdlib.h>
#include <string.h>

#define CK(x) do { VkResult r_ = (x); if (r_ != VK_SUCCESS) { fprintf(stderr, "FAIL %s = %d at %d\n", #x, r_, __LINE__); exit(1); } } while (0)
#define REQUIRE(x, text) do { if (!(x)) { fprintf(stderr, "FAIL %s\n", text); exit(1); } } while (0)
/* Strong test references would keep the very heaps we want to see freed. */
static NSHashTable *allocators;
static IMP original_new, original_reset, original_return, original_begin, original_end;
static atomic_bool hold_returns;
static atomic_uint feedback_returns_in_flight, overlapping_returns;
/* Metal command buffers between begin and end, and their allocators */
static pthread_mutex_t encoding_lock = PTHREAD_MUTEX_INITIALIZER;
static struct { id cmd, allocator; } encoding[64];
static unsigned encoding_count;
static uint64_t resets;
static VkDevice dev;
static VkQueue queue;
static VkBuffer buffer;
static VkImage image;
static VkImageView view;
static uint32_t *mapped;

static id track_new(id self, SEL selector)
{
    id allocator = ((id (*)(id, SEL))original_new)(self, selector);
    @synchronized(allocators) { if (allocator) [allocators addObject:allocator]; }
    return allocator;
}
static void track_reset(id self, SEL selector)
{
    @synchronized(allocators) { if ([allocators containsObject:self]) resets++; }
    ((void (*)(id, SEL))original_reset)(self, selector);
}
static void track_begin(id self, SEL selector, id allocator)
{
    pthread_mutex_lock(&encoding_lock);
    REQUIRE(encoding_count < 64, "too many Metal command buffers encoding");
    encoding[encoding_count].cmd = self;
    encoding[encoding_count++].allocator = allocator;
    pthread_mutex_unlock(&encoding_lock);
    ((void (*)(id, SEL, id))original_begin)(self, selector, allocator);
}
static void track_end(id self, SEL selector)
{
    ((void (*)(id, SEL))original_end)(self, selector);
    pthread_mutex_lock(&encoding_lock);
    for (unsigned i = 0; i < encoding_count; i++) {
        if (encoding[i].cmd == self) {
            encoding[i] = encoding[--encoding_count];
            break;
        }
    }
    pthread_mutex_unlock(&encoding_lock);
}
static bool allocator_encoding(id allocator)
{
    bool found = false;
    pthread_mutex_lock(&encoding_lock);
    for (unsigned i = 0; i < encoding_count && !found; i++)
        found = encoding[i].allocator == allocator;
    pthread_mutex_unlock(&encoding_lock);
    return found;
}
/* IOGPU's return of a completed commit's storage on Metal's feedback thread.
 * Beginning a reused Metal command buffer returns its old storage on the
 * encoding (main) thread: never hold that one. */
static void hold_return(id self, SEL selector, void *storage, uint32_t generation)
{
    const bool feedback = !pthread_main_np();
    if (feedback) {
        atomic_fetch_add(&feedback_returns_in_flight, 1);
        while (atomic_load(&hold_returns)) usleep(50);
        if (allocator_encoding(self)) atomic_fetch_add(&overlapping_returns, 1);
    }
    ((void (*)(id, SEL, void *, uint32_t))original_return)(self, selector, storage, generation);
    if (feedback) atomic_fetch_sub(&feedback_returns_in_flight, 1);
}
static uint64_t reset_count(void)
{
    @synchronized(allocators) { return resets; }
}
static uint64_t allocated_bytes(void)
{
    uint64_t bytes = 0;
    @autoreleasepool {
        @synchronized(allocators) {
            for (id<MTL4CommandAllocator> allocator in allocators) bytes += allocator.allocatedSize;
        }
    }
    return bytes;
}
static uint64_t largest_allocator_bytes(void)
{
    uint64_t largest = 0;
    @autoreleasepool {
        @synchronized(allocators) {
            for (id<MTL4CommandAllocator> allocator in allocators) largest = MAX(largest, allocator.allocatedSize);
        }
    }
    return largest;
}
static void print_interposers(void)
{
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        const char *p = _dyld_get_image_name(i);
        if (p && (strstr(p, "/libMTLHud.dylib") || strstr(p, "/libMetalMetricsInterpose.dylib")))
            fprintf(stderr, "command_allocator: loaded %s\n", p);
    }
}
static uint32_t memory_type(VkPhysicalDevice pd, uint32_t bits, VkMemoryPropertyFlags flags)
{
    VkPhysicalDeviceMemoryProperties mp;
    vkGetPhysicalDeviceMemoryProperties(pd, &mp);
    for (uint32_t i = 0; i < mp.memoryTypeCount; i++)
        if ((bits & (1u << i)) && (mp.memoryTypes[i].propertyFlags & flags) == flags) return i;
    REQUIRE(false, "no memory type"); return 0;
}
/* One render pass (a Metal render encoder) clearing the image */
static void clear_pass(VkCommandBuffer cmd)
{
    VkImageMemoryBarrier b = { VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
        .srcAccessMask = VK_ACCESS_MEMORY_WRITE_BIT, .dstAccessMask = VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT,
        .oldLayout = VK_IMAGE_LAYOUT_UNDEFINED, .newLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
        .srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED, .dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
        .image = image, .subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 } };
    vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT,
        0, 0, NULL, 0, NULL, 1, &b);
    VkRenderingAttachmentInfo att = { VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO, .imageView = view,
        .imageLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL, .loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR,
        .storeOp = VK_ATTACHMENT_STORE_OP_STORE, .clearValue.color.float32 = { 0, 0.5f, 1, 1 } };
    VkRenderingInfo ri = { VK_STRUCTURE_TYPE_RENDERING_INFO, .renderArea = { { 0, 0 }, { 16, 16 } },
        .layerCount = 1, .colorAttachmentCount = 1, .pColorAttachments = &att };
    vkCmdBeginRendering(cmd, &ri); vkCmdEndRendering(cmd);
}
static void record(VkCommandBuffer cmd, VkCommandBufferUsageFlags flags, uint32_t slot, uint32_t value)
{
    VkCommandBufferBeginInfo bi = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO, .flags = flags };
    CK(vkBeginCommandBuffer(cmd, &bi));
    const unsigned pairs = getenv("REPRO_ALLOCATOR_PAIRS") ? (unsigned)strtoul(getenv("REPRO_ALLOCATOR_PAIRS"), NULL, 10) : 64;
    REQUIRE(pairs > 0 && pairs <= 4096, "REPRO_ALLOCATOR_PAIRS must be 1..4096");
    for (unsigned i = 0; i < pairs; i++) {
        clear_pass(cmd);
        vkCmdFillBuffer(cmd, buffer, slot * sizeof(uint32_t), sizeof(uint32_t), value);
    }
    VkMemoryBarrier host = { VK_STRUCTURE_TYPE_MEMORY_BARRIER, .srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT,
        .dstAccessMask = VK_ACCESS_HOST_READ_BIT };
    vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_HOST_BIT, 0, 1, &host, 0, NULL, 0, NULL);
    CK(vkEndCommandBuffer(cmd));
}
static void submit(VkCommandBuffer cmd, uint32_t slot, uint32_t value, bool submit2)
{
    if (submit2) {
        VkCommandBufferSubmitInfo cb = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_SUBMIT_INFO, .commandBuffer = cmd };
        VkSubmitInfo2 si = { VK_STRUCTURE_TYPE_SUBMIT_INFO_2, .commandBufferInfoCount = 1, .pCommandBufferInfos = &cb };
        CK(vkQueueSubmit2(queue, 1, &si, VK_NULL_HANDLE));
    } else {
        VkSubmitInfo si = { VK_STRUCTURE_TYPE_SUBMIT_INFO, .commandBufferCount = 1, .pCommandBuffers = &cmd };
        CK(vkQueueSubmit(queue, 1, &si, VK_NULL_HANDLE));
    }
    CK(vkQueueWaitIdle(queue));
    REQUIRE(mapped[slot] == value, "command-buffer contents changed after a sibling reset/replay");
}
/* Two loading bursts on separate pools. Keep them unsubmitted so that
 * Metal's asynchronous completion handlers cannot own the last reference. */
static void idle_pools(void)
{
    VkCommandPoolCreateInfo pci = { VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
        .flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT };
    VkCommandPool pool[2];
    VkCommandBuffer cmd[2][32];
    VkCommandBufferAllocateInfo ai = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
        .level = VK_COMMAND_BUFFER_LEVEL_PRIMARY, .commandBufferCount = 32 };
    uint64_t base = allocated_bytes();
    for (unsigned p = 0; p < 2; p++) {
        CK(vkCreateCommandPool(dev, &pci, NULL, &pool[p]));
        ai.commandPool = pool[p];
        CK(vkAllocateCommandBuffers(dev, &ai, cmd[p]));
        uint64_t start = allocated_bytes();
        for (unsigned i = 0; i < 32 && allocated_bytes() < start + (129ull << 20); i++)
            record(cmd[p][i], 0, i, 50 + i);
        REQUIRE(allocated_bytes() >= start + (129ull << 20), "insufficient command storage for two-pool test");
    }
    uint64_t burst = allocated_bytes() - base;
    CK(vkResetCommandPool(dev, pool[0], 0));
    vkFreeCommandBuffers(dev, pool[1], 32, cmd[1]);
    uint64_t idle = allocated_bytes() - base;
    REQUIRE(idle <= (256ull << 20), "idle pools retain the combined loading burst");
    vkTrimCommandPool(dev, pool[0], 0);
    vkTrimCommandPool(dev, pool[1], 0);
    REQUIRE(allocated_bytes() == base, "trim kept empty pool heaps");
    record(cmd[0][0], 0, 0, 404);
    CK(vkResetCommandBuffer(cmd[0][0], 0));
    CK(vkResetCommandPool(dev, pool[0], VK_COMMAND_POOL_RESET_RELEASE_RESOURCES_BIT));
    REQUIRE(allocated_bytes() == base, "pool release left a heap on an already-reset buffer");
    record(cmd[0][0], 0, 0, 505);
    submit(cmd[0][0], 0, 505, true);
    for (unsigned p = 0; p < 2; p++) vkDestroyCommandPool(dev, pool[p], NULL);
    printf("OK command_allocator: burst=%" PRIu64 " idle=%" PRIu64 " trim/release and reuse\n", burst, idle);
}

/* STEAMAC-N2/N3: IOGPU's storage accounting races when a commit's storage
 * comes back on the feedback thread while a command buffer encodes with the
 * same allocator; releasing the allocator then aborted. The race itself is
 * rare, so check its precondition: hold the returns of 16 completed command
 * buffers until another one, recorded from the same pool while they are
 * executable, has begun, then let them through while it encodes. None may go
 * to its allocator. The 16 are not reset first: that would hand their Metal
 * command buffers to the last one, whose begin returns their storage on this
 * thread. Without Metal API validation, which wraps allocators. */
static void storage_return_race(void)
{
    Class iogpu = NSClassFromString(@"IOGPUMetal4CommandAllocator");
    Method ret = iogpu ? class_getInstanceMethod(iogpu,
        NSSelectorFromString(@"returnCommandBufferStorage:commandAllocatorGeneration:")) : NULL;
    REQUIRE(ret, "IOGPU command storage return not found");
    original_return = method_setImplementation(ret, (IMP)hold_return);
    id<MTLDevice> metal = MTLCreateSystemDefaultDevice();
    id<MTL4CommandBuffer> sample = [metal newCommandBuffer];
    Method begin = class_getInstanceMethod([sample class], @selector(beginCommandBufferWithAllocator:));
    Method end = class_getInstanceMethod([sample class], @selector(endCommandBuffer));
    original_begin = method_setImplementation(begin, (IMP)track_begin);
    original_end = method_setImplementation(end, (IMP)track_end);
    [sample release]; [metal release];

    VkCommandPoolCreateInfo pci = { VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO };
    VkCommandPool pool; CK(vkCreateCommandPool(dev, &pci, NULL, &pool));
    enum { COMMITTED = 16 };
    VkCommandBufferAllocateInfo ai = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, .commandPool = pool,
        .level = VK_COMMAND_BUFFER_LEVEL_PRIMARY, .commandBufferCount = COMMITTED + 1 };
    VkCommandBuffer cmd[COMMITTED + 1]; CK(vkAllocateCommandBuffers(dev, &ai, cmd));
    VkCommandBuffer growing = cmd[COMMITTED];
    VkFenceCreateInfo fci = { VK_STRUCTURE_TYPE_FENCE_CREATE_INFO };
    VkFence fence; CK(vkCreateFence(dev, &fci, NULL, &fence));
    VkCommandBufferBeginInfo bi = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
        .flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT };
    const unsigned rounds = 20;
    for (unsigned round = 0; round < rounds; round++) {
        atomic_store(&hold_returns, true);
        for (unsigned i = 0; i < COMMITTED; i++) {
            CK(vkBeginCommandBuffer(cmd[i], &bi));
            clear_pass(cmd[i]);
            CK(vkEndCommandBuffer(cmd[i]));
        }
        VkSubmitInfo si = { VK_STRUCTURE_TYPE_SUBMIT_INFO, .commandBufferCount = COMMITTED, .pCommandBuffers = cmd };
        CK(vkQueueSubmit(queue, 1, &si, fence));
        CK(vkWaitForFences(dev, 1, &fence, VK_TRUE, UINT64_MAX));
        CK(vkResetFences(dev, 1, &fence));
        CK(vkBeginCommandBuffer(growing, &bi));
        clear_pass(growing);
        for (unsigned wait = 0; !atomic_load(&feedback_returns_in_flight); wait++) {
            REQUIRE(wait < 40000, "no command storage came back on the feedback thread");
            usleep(50);
        }
        atomic_store(&hold_returns, false);
        while (atomic_load(&feedback_returns_in_flight)) usleep(50);
        for (unsigned pass = 1; pass < 24; pass++) clear_pass(growing);
        CK(vkEndCommandBuffer(growing));
        CK(vkQueueWaitIdle(queue));
    }
    vkDestroyFence(dev, fence, NULL);
    vkDestroyCommandPool(dev, pool, NULL);
    const unsigned overlaps = atomic_load(&overlapping_returns);
    if (overlaps) {
        fprintf(stderr, "FAIL %u command storage returns to an allocator a command buffer was encoding with\n", overlaps);
        exit(1);
    }
    printf("OK command_allocator: %u rounds, no storage returned to an allocator being encoded\n", rounds);
}

/* CS2 kept about 4100 command buffers: with an allocator each until reset
 * the VM grew past 70 GiB. */
static unsigned long live_allocators(void)
{
    @autoreleasepool {
        @synchronized(allocators) { return allocators.allObjects.count; }
    }
}
static void kept_recordings(void)
{
    enum { KEPT = 64, LIMIT = 8 };
    VkCommandPoolCreateInfo pci = { VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
        .flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT };
    VkCommandPool pool; CK(vkCreateCommandPool(dev, &pci, NULL, &pool));
    VkCommandBufferAllocateInfo ai = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, .commandPool = pool,
        .level = VK_COMMAND_BUFFER_LEVEL_PRIMARY, .commandBufferCount = KEPT };
    VkCommandBuffer cmd[KEPT], secondary[KEPT];
    CK(vkAllocateCommandBuffers(dev, &ai, cmd));
    ai.level = VK_COMMAND_BUFFER_LEVEL_SECONDARY;
    CK(vkAllocateCommandBuffers(dev, &ai, secondary));
    const unsigned long base = live_allocators();
    /* Reusable recordings: a later submission replays them */
    for (unsigned i = 0; i < KEPT; i++) {
        record(cmd[i], 0, i, 100 + i);
        submit(cmd[i], i, 100 + i, i % 2);
        usleep(2000); /* The feedback can follow the idle queue */
    }
    const unsigned long primaries = live_allocators() - base;
    fprintf(stderr, "command_allocator: %u completed command buffers keep %lu allocators\n", KEPT, primaries);
    REQUIRE(primaries <= LIMIT, "completed command buffers keep their allocators until reset");
    for (unsigned i = 0; i < KEPT; i++) {
        mapped[i] = 0;
        submit(cmd[i], i, 100 + i, i % 2);
    }
    VkCommandBufferInheritanceInfo inherit = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_INHERITANCE_INFO };
    VkCommandBufferBeginInfo bi = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO, .pInheritanceInfo = &inherit };
    for (unsigned i = 0; i < KEPT; i++) {
        CK(vkBeginCommandBuffer(secondary[i], &bi));
        vkCmdFillBuffer(secondary[i], buffer, i * sizeof(uint32_t), sizeof(uint32_t), 200 + i);
        CK(vkEndCommandBuffer(secondary[i]));
    }
    const unsigned long total = live_allocators() - base;
    fprintf(stderr, "command_allocator: with %u secondary command buffers %lu allocators\n", KEPT, total);
    REQUIRE(total <= 2 * LIMIT, "secondary command buffers keep their allocators");
    CK(vkBeginCommandBuffer(cmd[0], &bi));
    vkCmdExecuteCommands(cmd[0], KEPT, secondary);
    CK(vkEndCommandBuffer(cmd[0]));
    submit(cmd[0], KEPT - 1, 200 + KEPT - 1, true);
    for (unsigned i = 0; i < KEPT; i++) REQUIRE(mapped[i] == 200 + i, "secondary command buffer not executed");
    /* A burst in flight needs an allocator each, but not afterwards */
    for (unsigned i = 0; i < KEPT; i++) record(cmd[i], 0, i, 300 + i);
    const unsigned long burst = live_allocators() - base;
    REQUIRE(burst >= KEPT, "recordings in flight share an allocator");
    for (unsigned i = 0; i < KEPT; i++) submit(cmd[i], i, 300 + i, i % 2);
    for (unsigned i = 0; i < 8 * KEPT; i++) {
        record(cmd[i % KEPT], 0, i % KEPT, 400 + i);
        submit(cmd[i % KEPT], i % KEPT, 400 + i, i % 2);
    }
    const unsigned long after = live_allocators() - base;
    fprintf(stderr, "command_allocator: burst of %lu allocators, %lu after\n", burst, after);
    REQUIRE(after <= LIMIT, "the pool keeps the allocators of a burst");
    vkDestroyCommandPool(dev, pool, NULL);
    printf("OK command_allocator: %u kept command buffers, %lu allocators, %lu with secondaries, burst %lu -> %lu\n",
        KEPT, primaries, total, burst, after);
}

/* CS2 left 340 free allocators (460 MB) in 130 pools that recorded its
 * loading. Recording with another pool has to get them released, whether the
 * recordings were reset or not, but not what an unsubmitted one needs. */
static pthread_mutex_t queue_lock = PTHREAD_MUTEX_INITIALIZER;
static void *use_pool(void *arg)
{
    unsigned seed = (unsigned)(uintptr_t)arg;
    VkCommandPoolCreateInfo pci = { VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
        .flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT };
    VkCommandPool pool; CK(vkCreateCommandPool(dev, &pci, NULL, &pool));
    VkCommandBufferAllocateInfo ai = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, .commandPool = pool,
        .level = VK_COMMAND_BUFFER_LEVEL_PRIMARY, .commandBufferCount = 4 };
    VkCommandBuffer cmd[4]; CK(vkAllocateCommandBuffers(dev, &ai, cmd));
    VkFenceCreateInfo fci = { VK_STRUCTURE_TYPE_FENCE_CREATE_INFO };
    VkFence fence; CK(vkCreateFence(dev, &fci, NULL, &fence));
    VkCommandBufferBeginInfo bi = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
        .flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT };
    for (unsigned i = 0; i < 150; i++) {
        for (unsigned c = 0; c < 4; c++) {
            CK(vkBeginCommandBuffer(cmd[c], &bi));
            for (unsigned p = rand_r(&seed) % 8; p; p--)
                vkCmdFillBuffer(cmd[c], buffer, 2048 + 4 * (seed % 256), 4, i);
            CK(vkEndCommandBuffer(cmd[c]));
            if (seed & 64) usleep(seed % 200);
        }
        VkSubmitInfo si = { VK_STRUCTURE_TYPE_SUBMIT_INFO, .commandBufferCount = 3, .pCommandBuffers = cmd };
        pthread_mutex_lock(&queue_lock);
        CK(vkQueueSubmit(queue, 1, &si, fence));
        pthread_mutex_unlock(&queue_lock);
        CK(vkWaitForFences(dev, 1, &fence, VK_TRUE, UINT64_MAX));
        CK(vkResetFences(dev, 1, &fence));
        if (seed & 32) CK(vkResetCommandPool(dev, pool, 0));
        if (seed & 128) usleep(seed % 500);
    }
    vkDestroyFence(dev, fence, NULL);
    vkDestroyCommandPool(dev, pool, NULL);
    return NULL;
}
static void unused_pools(void)
{
    enum { POOLS = 3, BURST = 8 };
    VkCommandPoolCreateInfo pci = { VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
        .flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT };
    VkCommandPool pool[POOLS], busy;
    VkCommandBuffer cmd[POOLS][BURST], other;
    VkCommandBufferAllocateInfo ai = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
        .level = VK_COMMAND_BUFFER_LEVEL_PRIMARY, .commandBufferCount = BURST };
    const unsigned long base = live_allocators();
    for (unsigned p = 0; p < POOLS; p++) {
        CK(vkCreateCommandPool(dev, &pci, NULL, &pool[p]));
        ai.commandPool = pool[p];
        CK(vkAllocateCommandBuffers(dev, &ai, cmd[p]));
        for (unsigned i = 0; i < BURST; i++) record(cmd[p][i], 0, p * BURST + i, 500 + p * BURST + i);
    }
    const unsigned long burst = live_allocators() - base;
    REQUIRE(burst >= POOLS * BURST, "recordings share an allocator");
    /* Pool 0 is never reset, 1 is, 2 has a recording to submit later */
    for (unsigned p = 0; p < POOLS; p++)
        for (unsigned i = p == 2; i < BURST; i++)
            submit(cmd[p][i], p * BURST + i, 500 + p * BURST + i, i % 2);
    CK(vkResetCommandPool(dev, pool[1], 0));
    CK(vkCreateCommandPool(dev, &pci, NULL, &busy));
    ai.commandPool = busy; ai.commandBufferCount = 1;
    CK(vkAllocateCommandBuffers(dev, &ai, &other));
    for (unsigned i = 0; i < 400; i++) {
        record(other, 0, 100, 900 + i);
        submit(other, 100, 900 + i, true);
        usleep(20000);
    }
    const unsigned long after = live_allocators() - base;
    fprintf(stderr, "command_allocator: %u pools with %lu allocators, %lu once unused\n", POOLS, burst, after);
    /* The unsubmitted recording's and the busy pool's */
    REQUIRE(after <= 4, "pools that nothing records with keep their allocators");
    submit(cmd[2][0], 2 * BURST, 500 + 2 * BURST, true);
    for (unsigned p = 0; p < POOLS; p++) {
        const uint32_t slot = p * BURST + 1;
        if (p == 1) record(cmd[p][1], 0, slot, 500 + slot); /* the others replay */
        mapped[slot] = 0;
        submit(cmd[p][1], slot, 500 + slot, p);
    }
    pthread_t thread[4];
    for (uintptr_t i = 0; i < 4; i++) REQUIRE(!pthread_create(&thread[i], NULL, use_pool, (void *)(i + 1)), "pthread_create");
    for (unsigned i = 0; i < 4; i++) pthread_join(thread[i], NULL);
    CK(vkDeviceWaitIdle(dev));
    for (unsigned p = 0; p < POOLS; p++) vkDestroyCommandPool(dev, pool[p], NULL);
    vkDestroyCommandPool(dev, busy, NULL);
    printf("OK command_allocator: %u unused pools, %lu -> %lu allocators\n", POOLS, burst, after);
}

int main(void)
{
    @autoreleasepool {
        id<MTLDevice> metal = MTLCreateSystemDefaultDevice();
        REQUIRE([metal supportsFamily:MTLGPUFamilyMetal4], "Metal 4 required");
        allocators = [[NSHashTable weakObjectsHashTable] retain];
        id sample = [metal newCommandAllocator];
        Method reset = class_getInstanceMethod([sample class], @selector(reset));
        original_reset = method_setImplementation(reset, (IMP)track_reset);
        [sample release];
        Method create = class_getInstanceMethod([metal class], @selector(newCommandAllocator));
        original_new = method_setImplementation(create, (IMP)track_new);

        VkApplicationInfo app = { VK_STRUCTURE_TYPE_APPLICATION_INFO, .pApplicationName = "command_allocator",
            .apiVersion = VK_API_VERSION_1_3 };
        VkInstanceCreateInfo ici = { VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app };
        VkInstance inst; CK(vkCreateInstance(&ici, NULL, &inst));
        VkPhysicalDevice pd; uint32_t n = 1; CK(vkEnumeratePhysicalDevices(inst, &n, &pd));
        float priority = 1;
        VkDeviceQueueCreateInfo qci = { VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, .queueCount = 1, .pQueuePriorities = &priority };
        VkPhysicalDeviceVulkan13Features f13 = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES,
            .dynamicRendering = VK_TRUE, .synchronization2 = VK_TRUE };
        VkDeviceCreateInfo dci = { VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, .pNext = &f13,
            .queueCreateInfoCount = 1, .pQueueCreateInfos = &qci };
        CK(vkCreateDevice(pd, &dci, NULL, &dev)); vkGetDeviceQueue(dev, 0, 0, &queue);
        VkBufferCreateInfo bci = { VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, .size = 4096, .usage = VK_BUFFER_USAGE_TRANSFER_DST_BIT };
        CK(vkCreateBuffer(dev, &bci, NULL, &buffer));
        VkMemoryRequirements mr; vkGetBufferMemoryRequirements(dev, buffer, &mr);
        VkMemoryAllocateInfo ai = { VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .allocationSize = mr.size,
            .memoryTypeIndex = memory_type(pd, mr.memoryTypeBits, VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT) };
        VkDeviceMemory bm; CK(vkAllocateMemory(dev, &ai, NULL, &bm)); CK(vkBindBufferMemory(dev, buffer, bm, 0));
        CK(vkMapMemory(dev, bm, 0, VK_WHOLE_SIZE, 0, (void **)&mapped)); memset(mapped, 0, 4096);
        VkImageCreateInfo ii = { VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, .imageType = VK_IMAGE_TYPE_2D,
            .format = VK_FORMAT_R8G8B8A8_UNORM, .extent = {16,16,1}, .mipLevels = 1, .arrayLayers = 1,
            .samples = VK_SAMPLE_COUNT_1_BIT, .tiling = VK_IMAGE_TILING_OPTIMAL, .usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT };
        CK(vkCreateImage(dev, &ii, NULL, &image)); vkGetImageMemoryRequirements(dev, image, &mr);
        ai.allocationSize = mr.size; ai.memoryTypeIndex = memory_type(pd, mr.memoryTypeBits, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
        VkDeviceMemory im; CK(vkAllocateMemory(dev, &ai, NULL, &im)); CK(vkBindImageMemory(dev, image, im, 0));
        VkImageViewCreateInfo vi = { VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO, .image = image,
            .viewType = VK_IMAGE_VIEW_TYPE_2D, .format = ii.format, .subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 } };
        CK(vkCreateImageView(dev, &vi, NULL, &view));
        if (getenv("REPRO_ALLOCATOR_IDLE")) {
            idle_pools();
            goto cleanup;
        }
        if (getenv("REPRO_ALLOCATOR_KEPT")) {
            kept_recordings();
            goto cleanup;
        }
        if (getenv("REPRO_ALLOCATOR_UNUSED")) {
            unused_pools();
            goto cleanup;
        }
        if (getenv("REPRO_ALLOCATOR_RACE")) {
            storage_return_race();
            goto cleanup;
        }
        VkCommandPoolCreateInfo pci = { VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO, .flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT };
        VkCommandPool pool; CK(vkCreateCommandPool(dev, &pci, NULL, &pool));
        VkCommandBufferAllocateInfo cai = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, .commandPool = pool,
            .level = VK_COMMAND_BUFFER_LEVEL_PRIMARY, .commandBufferCount = 2 };
        VkCommandBuffer cmd[2]; CK(vkAllocateCommandBuffers(dev, &cai, cmd));
        record(cmd[0], VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT, 0, 101);
        record(cmd[1], VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT, 1, 202);
        uint64_t observed = allocated_bytes();
        fprintf(stderr, "command_allocator: ended siblings allocators=%lu resets=%" PRIu64 " bytes=%" PRIu64 "\n",
            (unsigned long)allocators.count, reset_count(), observed);
        submit(cmd[0], 0, 101, false);
        CK(vkResetCommandBuffer(cmd[0], 0));
        vkTrimCommandPool(dev, pool, 0); /* cmd[1] remains executable. */
        record(cmd[0], VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT, 2, 303);
        observed = MAX(observed, allocated_bytes());
        submit(cmd[1], 1, 202, true); submit(cmd[0], 2, 303, false);
        uint64_t warm = 0, warm_largest = 0;
        const unsigned rounds = getenv("REPRO_ALLOCATOR_ROUNDS") ? (unsigned)strtoul(getenv("REPRO_ALLOCATOR_ROUNDS"), NULL, 10) : 64;
        REQUIRE(rounds >= 4 && rounds <= 256, "REPRO_ALLOCATOR_ROUNDS must be 4..256");
        for (unsigned round = 0; round < rounds; round++) {
            if (round % 3 == 0) CK(vkResetCommandBuffer(cmd[0], 0));
            if (round % 3 == 1) CK(vkResetCommandPool(dev, pool, 0));
            record(cmd[0], VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT, 0, 1000 + round);
            submit(cmd[0], 0, 1000 + round, round % 2);
            uint64_t bytes = allocated_bytes();
            observed = MAX(observed, bytes);
            if (round == 3) { warm = bytes; warm_largest = largest_allocator_bytes(); }
        }
        uint64_t final = allocated_bytes();
        void *driver = dlopen(getenv("VKR_VULKAN_DRIVER"), RTLD_NOLOAD | RTLD_LOCAL | RTLD_LAZY);
        REQUIRE(driver, "loaded ICD not found");
        uint64_t (*storage_peak)(void) = dlsym(driver, "steamac_kk_command_storage_peak");
        REQUIRE(storage_peak, "missing command allocator peak");
        uint64_t peak = storage_peak();
        REQUIRE(peak && peak <= observed, "reported more storage than the observed Metal heaps");
        /* A recording owns its allocators: the peak is one recording's pair */
        REQUIRE(peak >= warm_largest / 2, "command allocator growth missing from VM memory history");
        fprintf(stderr, "command_allocator: %u rounds warm=%" PRIu64 " final=%" PRIu64 " resets=%" PRIu64 "\n", rounds, warm, final, reset_count());
        REQUIRE(final <= warm + 8u * 1024 * 1024,
            "allocator heaps grow across completed recordings instead of being reused");
        CK(vkResetCommandPool(dev, pool, VK_COMMAND_POOL_RESET_RELEASE_RESOURCES_BIT));
        record(cmd[0], 0, 0, 404);
        for (unsigned i = 0; i < 16; i++) submit(cmd[0], 0, 404, i % 2);
        CK(vkResetCommandPool(dev, pool, 0));
        record(cmd[0], VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT, 0, 505);
        vkFreeCommandBuffers(dev, pool, 1, &cmd[0]); /* Never submitted. */
        VkCommandBufferBeginInfo bi = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO };
        CK(vkBeginCommandBuffer(cmd[1], &bi)); /* Destroy while still recording. */
        vkCmdFillBuffer(cmd[1], buffer, 0, 4, 606);
        vkDestroyCommandPool(dev, pool, NULL);
        REQUIRE(storage_peak() >= peak, "destroying the pool erased its high water");
        dlclose(driver);
cleanup:
        CK(vkDeviceWaitIdle(dev));
        print_interposers();
        vkDestroyImageView(dev, view, NULL); vkDestroyImage(dev, image, NULL); vkFreeMemory(dev, im, NULL);
        vkUnmapMemory(dev, bm); vkDestroyBuffer(dev, buffer, NULL); vkFreeMemory(dev, bm, NULL);
        vkDestroyDevice(dev, NULL); vkDestroyInstance(inst, NULL);
        method_setImplementation(create, original_new); method_setImplementation(reset, original_reset);
        [allocators release]; [metal release];
        puts("OK command_allocator: bounded storage, readback, reset modes, replay and abandoned recordings");
    }
    return 0;
}
