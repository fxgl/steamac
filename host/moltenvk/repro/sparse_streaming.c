/*
 * Texture streaming into sparse images like vkd3d-proton's reserved resources (Forza Horizon 6).
 *
 *   sparse_streaming contents (#224)
 *     Block-compressed (BC1/3/4/5/6H/7) and RGBA8 sparse residency images with TRANSFER_DST usage, square and not,
 *     from one block to 1024 texels, full mip chains, one and six layers: bind every tile and tail, copy in, copy
 *     out, compare each level. Then unbind the last layer: it must read zero and the others keep their texels.
 *     Then bind it again and fill it again. (KosmicKrisp made them ShaderWrite, which lost the copies; Metal loses
 *     the smaller levels of a texture whose level 0 is one block, and held back unbinds.) Metal skips copies out of
 *     unbound levels smaller than a block, which leaves the buffer as it was: allowed here, old texels are not.
 *   sparse_streaming order (#225)
 *     Bursts of vkQueueBindSparse that mix read-only and storage images, compressed ones and residency buffers with
 *     a texel buffer view, in random order with few submissions in between. Every fence must signal, and each
 *     image that is bound at the end must hold a copy. (Metal hung the queue on a read-only texture's mapping
 *     update after a writable one's that followed a read-only one's.)
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <vulkan/vulkan.h>

#define CK(x) do { VkResult r_ = (x); if (r_) { printf("FAIL %s = %d (line %d)\n", #x, r_, __LINE__); exit(1); } } while (0)

#define PAGE 65536u
#define HEAP (64u << 20)
#define MAX_COPIES 128u

static VkPhysicalDevice pd;
static VkDevice dev;
static VkQueue queue;
static VkCommandPool pool;
static VkDeviceMemory heap;
static VkBuffer heap_buffer, upload, readback;
static uint8_t *up, *back;
static int failures;

static const struct format { VkFormat format; uint32_t block, block_B; const char *name; } formats[] = {
	{ VK_FORMAT_BC1_RGBA_UNORM_BLOCK, 4, 8, "BC1" }, { VK_FORMAT_BC3_UNORM_BLOCK, 4, 16, "BC3" },
	{ VK_FORMAT_BC4_UNORM_BLOCK, 4, 8, "BC4" }, { VK_FORMAT_BC5_UNORM_BLOCK, 4, 16, "BC5" },
	{ VK_FORMAT_BC6H_UFLOAT_BLOCK, 4, 16, "BC6H" }, { VK_FORMAT_BC7_SRGB_BLOCK, 4, 16, "BC7" },
	{ VK_FORMAT_R8G8B8A8_UNORM, 1, 4, "RGBA8" },
};
#define FORMATS (sizeof(formats) / sizeof(formats[0]))

struct image {
	VkImage image;
	const struct format *f;
	uint32_t width, height, levels, layers;
	VkMemoryRequirements mr;
	VkSparseImageMemoryRequirements sparse;
};

static uint32_t rng = 1;
static uint32_t rnd(uint32_t n)
{
	rng ^= rng << 13;
	rng ^= rng >> 17;
	rng ^= rng << 5;
	return rng % n;
}

static VkBuffer buffer(VkDeviceSize size, VkMemoryPropertyFlags props, void **map, VkDeviceMemory *memory)
{
	VkBufferCreateInfo ci = { VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, .size = size,
		.usage = VK_BUFFER_USAGE_TRANSFER_SRC_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT };
	VkBuffer b;
	CK(vkCreateBuffer(dev, &ci, NULL, &b));
	VkMemoryRequirements mr;
	vkGetBufferMemoryRequirements(dev, b, &mr);
	VkPhysicalDeviceMemoryProperties mp;
	vkGetPhysicalDeviceMemoryProperties(pd, &mp);
	uint32_t t = 0;
	while (t < mp.memoryTypeCount && !((mr.memoryTypeBits >> t & 1) && (mp.memoryTypes[t].propertyFlags & props) == props))
		t++;
	if (t == mp.memoryTypeCount) { printf("FAIL no memory type\n"); exit(1); }
	VkMemoryAllocateInfo ai = { VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .allocationSize = mr.size, .memoryTypeIndex = t };
	VkDeviceMemory m;
	CK(vkAllocateMemory(dev, &ai, NULL, &m));
	CK(vkBindBufferMemory(dev, b, m, 0));
	if (map) CK(vkMapMemory(dev, m, 0, VK_WHOLE_SIZE, 0, map));
	if (memory) *memory = m;
	return b;
}

static struct image image_create(const struct format *f, uint32_t width, uint32_t height, uint32_t levels, uint32_t layers,
	VkImageUsageFlags usage)
{
	struct image im = { .f = f, .width = width, .height = height, .levels = levels, .layers = layers };
	VkImageCreateInfo ci = { VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO,
		.flags = VK_IMAGE_CREATE_SPARSE_BINDING_BIT | VK_IMAGE_CREATE_SPARSE_RESIDENCY_BIT | VK_IMAGE_CREATE_SPARSE_ALIASED_BIT |
			VK_IMAGE_CREATE_MUTABLE_FORMAT_BIT,
		.imageType = VK_IMAGE_TYPE_2D, .format = f->format, .extent = { width, height, 1 }, .mipLevels = levels,
		.arrayLayers = layers, .samples = VK_SAMPLE_COUNT_1_BIT, .tiling = VK_IMAGE_TILING_OPTIMAL, .usage = usage };
	CK(vkCreateImage(dev, &ci, NULL, &im.image));
	vkGetImageMemoryRequirements(dev, im.image, &im.mr);
	uint32_t n = 1;
	vkGetImageSparseMemoryRequirements(dev, im.image, &n, &im.sparse);
	return im;
}

static void bind(const VkBindSparseInfo *info) { CK(vkQueueBindSparse(queue, 1, info, VK_NULL_HANDLE)); }

/* Opaque bind (memory at heap page `page`) or unbind of whole layers */
static void bind_layers(const struct image *im, uint32_t layer, uint32_t count, int bound, uint32_t page)
{
	const VkDeviceSize layer_B = im->mr.size / im->layers;
	VkSparseMemoryBind b = { .resourceOffset = layer * layer_B, .size = count * layer_B,
		.memory = bound ? heap : VK_NULL_HANDLE, .memoryOffset = bound ? (VkDeviceSize)page * PAGE : 0 };
	VkSparseImageOpaqueMemoryBindInfo o = { im->image, 1, &b };
	bind(&(VkBindSparseInfo){ VK_STRUCTURE_TYPE_BIND_SPARSE_INFO, .imageOpaqueBindCount = 1, .pImageOpaqueBinds = &o });
}

/* Tiles through image binds and the mip tails through opaque ones, as vkd3d-proton binds them */
static void bind_tiles(const struct image *im)
{
	static VkSparseImageMemoryBind tiles[8192];
	VkSparseMemoryBind tails[6];
	uint32_t ntiles = 0, ntails = 0;
	VkDeviceSize at = 0;
	const VkExtent3D g = im->sparse.formatProperties.imageGranularity;
	for (uint32_t a = 0; a < im->layers; a++)
		for (uint32_t l = 0; l < im->sparse.imageMipTailFirstLod && l < im->levels; l++) {
			const uint32_t w = im->width >> l ? im->width >> l : 1, h = im->height >> l ? im->height >> l : 1;
			for (uint32_t y = 0; y < h; y += g.height)
				for (uint32_t x = 0; x < w; x += g.width, at += PAGE)
					tiles[ntiles++] = (VkSparseImageMemoryBind){ { VK_IMAGE_ASPECT_COLOR_BIT, l, a }, { x, y, 0 },
						{ w - x < g.width ? w - x : g.width, h - y < g.height ? h - y : g.height, 1 }, heap, at, 0 };
		}
	if (im->sparse.imageMipTailFirstLod < im->levels)
		for (uint32_t a = 0; a < im->layers; a++, at += im->sparse.imageMipTailSize)
			tails[ntails++] = (VkSparseMemoryBind){ im->sparse.imageMipTailOffset + a * im->sparse.imageMipTailStride,
				im->sparse.imageMipTailSize, heap, at, 0 };
	VkSparseImageMemoryBindInfo t = { im->image, ntiles, tiles };
	VkSparseImageOpaqueMemoryBindInfo o = { im->image, ntails, tails };
	bind(&(VkBindSparseInfo){ VK_STRUCTURE_TYPE_BIND_SPARSE_INFO, .imageBindCount = !!ntiles, .pImageBinds = &t,
		.imageOpaqueBindCount = !!ntails, .pImageOpaqueBinds = &o });
}

static uint32_t copies(const struct image *im, uint32_t first_layer, uint32_t layers, VkBufferImageCopy *c, VkDeviceSize *size)
{
	uint32_t n = 0;
	VkDeviceSize at = 0;
	for (uint32_t l = 0; l < im->levels; l++)
		for (uint32_t a = first_layer; a < first_layer + layers; a++) {
			const uint32_t w = im->width >> l ? im->width >> l : 1, h = im->height >> l ? im->height >> l : 1;
			c[n++] = (VkBufferImageCopy){ .bufferOffset = at, .imageSubresource = { VK_IMAGE_ASPECT_COLOR_BIT, l, a, 1 },
				.imageExtent = { w, h, 1 } };
			at += (VkDeviceSize)((w + im->f->block - 1) / im->f->block) * ((h + im->f->block - 1) / im->f->block) * im->f->block_B;
			at = (at + 15) & ~(VkDeviceSize)15;
		}
	*size = at;
	return n;
}

static VkCommandBuffer begin(void)
{
	VkCommandBufferAllocateInfo ai = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, .commandPool = pool, .commandBufferCount = 1 };
	VkCommandBuffer c;
	CK(vkAllocateCommandBuffers(dev, &ai, &c));
	CK(vkBeginCommandBuffer(c, &(VkCommandBufferBeginInfo){ VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO }));
	return c;
}

static void submit(VkCommandBuffer c)
{
	CK(vkEndCommandBuffer(c));
	CK(vkQueueSubmit(queue, 1, &(VkSubmitInfo){ VK_STRUCTURE_TYPE_SUBMIT_INFO, .commandBufferCount = 1, .pCommandBuffers = &c },
		VK_NULL_HANDLE));
	CK(vkQueueWaitIdle(queue));
	vkFreeCommandBuffers(dev, pool, 1, &c);
}

static void image_barrier(VkCommandBuffer c, const struct image *im)
{
	VkImageMemoryBarrier b = { VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER, .srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT,
		.dstAccessMask = VK_ACCESS_TRANSFER_READ_BIT | VK_ACCESS_TRANSFER_WRITE_BIT, .oldLayout = VK_IMAGE_LAYOUT_GENERAL,
		.newLayout = VK_IMAGE_LAYOUT_GENERAL, .image = im->image,
		.subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, im->levels, 0, im->layers } };
	vkCmdPipelineBarrier(c, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 0, NULL, 0, NULL, 1, &b);
}

/* Copies new texels into the layers (write) and all of them out; levels of the layers must hold them, or zero */
static int check(const struct image *im, uint32_t first, uint32_t layers, int write, int zero, const char *what)
{
	enum { UNTOUCHED = 0x5a };
	VkBufferImageCopy c[MAX_COPIES];
	VkDeviceSize size;
	const uint32_t n = copies(im, first, layers, c, &size);
	if (write) {
		const uint32_t salt = rnd(1u << 30);
		for (VkDeviceSize i = 0; i < size; i += 4) {
			const uint32_t v = (uint32_t)((i + salt) * 2654435761u) | 1u;
			memcpy(up + i, &v, 4);
		}
	}
	memset(back, UNTOUCHED, size);
	VkCommandBuffer cmd = begin();
	image_barrier(cmd, im);
	if (write) {
		vkCmdCopyBufferToImage(cmd, upload, im->image, VK_IMAGE_LAYOUT_GENERAL, n, c);
		image_barrier(cmd, im);
	}
	vkCmdCopyImageToBuffer(cmd, im->image, VK_IMAGE_LAYOUT_GENERAL, readback, n, c);
	submit(cmd);
	uint32_t bad = 0;
	for (uint32_t i = 0; i < n; i++) {
		const VkExtent3D e = c[i].imageExtent;
		const size_t bytes = (size_t)((e.width + im->f->block - 1) / im->f->block) * ((e.height + im->f->block - 1) / im->f->block) *
			im->f->block_B;
		size_t wrong = 0, untouched = 0;
		for (size_t j = 0; j < bytes; j++) {
			wrong += back[c[i].bufferOffset + j] != (zero ? 0 : up[c[i].bufferOffset + j]);
			untouched += back[c[i].bufferOffset + j] == UNTOUCHED;
		}
		if (zero && untouched == bytes && (e.width < im->f->block || e.height < im->f->block)) continue;
		if (wrong && !bad++)
			printf("     %s %ux%u, %u levels, %u layers, %s: level %u layer %u has %zu of %zu bytes wrong\n", im->f->name, im->width,
				im->height, im->levels, im->layers, what, c[i].imageSubresource.mipLevel, c[i].imageSubresource.baseArrayLayer,
				wrong, bytes);
	}
	return bad != 0;
}

static void contents(void)
{
	static const uint32_t sizes[][2] = { { 1, 1 }, { 2, 2 }, { 4, 4 }, { 4, 2 }, { 8, 4 }, { 4, 8 }, { 8, 8 }, { 16, 16 },
		{ 64, 16 }, { 128, 128 }, { 256, 512 }, { 512, 512 }, { 1024, 1024 } };
	for (uint32_t f = 0; f < FORMATS; f++) {
		uint32_t bad = 0, total = 0;
		for (uint32_t s = 0; s < sizeof(sizes) / sizeof(sizes[0]); s++)
			for (uint32_t layers = 1; layers <= 6; layers += 5) {
				const uint32_t w = sizes[s][0], h = sizes[s][1];
				uint32_t levels = 1;
				while ((w > h ? w : h) >> levels) levels++;
				struct image im = image_create(&formats[f], w, h, levels, layers, VK_IMAGE_USAGE_TRANSFER_SRC_BIT |
					VK_IMAGE_USAGE_TRANSFER_DST_BIT | VK_IMAGE_USAGE_SAMPLED_BIT);
				if (im.mr.size > HEAP) { vkDestroyImage(dev, im.image, NULL); continue; }
				/* What the memory held must not show in unbound texels */
				VkCommandBuffer cmd = begin();
				vkCmdFillBuffer(cmd, heap_buffer, 0, HEAP, 0xabababab);
				submit(cmd);
				bind_tiles(&im);
				int wrong = check(&im, 0, layers, 1, 0, "bound");
				/* up keeps the texels of the last write: check the kept layers before writing others */
				bind_layers(&im, layers - 1, 1, 0, 0);
				wrong |= check(&im, layers - 1, 1, 0, 1, "last layer unbound");
				bind_layers(&im, layers - 1, 1, 1, 0);
				wrong |= check(&im, layers - 1, 1, 1, 0, "last layer bound again");
				bind_layers(&im, 0, layers, 1, 0);
				wrong |= check(&im, 0, layers, 1, 0, "all bound again");
				if (layers > 1) {
					/* Unbinding a layer leaves the ones before it alone: write only those, unbind, read them */
					wrong |= check(&im, 0, layers - 1, 1, 0, "first layers");
					bind_layers(&im, layers - 1, 1, 0, 0);
					wrong |= check(&im, 0, layers - 1, 0, 0, "first layers after the last one's unbind");
				}
				bad += wrong;
				total++;
				vkDestroyImage(dev, im.image, NULL);
			}
		printf("%s sparse %s contents: %u of %u images wrong\n", bad ? "FAIL" : "OK  ", formats[f].name, bad, total);
		failures += bad != 0;
	}
}

/* kinds: bit 0 read-only RGBA8, 1 storage RGBA8, 2 BC7 with TRANSFER_DST, 3 residency buffer with a texel buffer view */
static void order(uint32_t kinds, uint32_t rounds, const char *what)
{
	enum { IMAGES = 48 };
	struct image im[IMAGES];
	int bound[IMAGES] = { 0 };
	uint32_t images = 0;
	const VkImageUsageFlags src = VK_IMAGE_USAGE_TRANSFER_SRC_BIT | VK_IMAGE_USAGE_SAMPLED_BIT;
	for (uint32_t i = 0; images < IMAGES; i++) {
		const uint32_t kind = i % 3;
		if (!(kinds >> kind & 1)) continue;
		im[images++] = image_create(&formats[kind == 2 ? 5 : 6], 64, 64, 7, 1,
			kind == 0 ? src : kind == 1 ? src | VK_IMAGE_USAGE_STORAGE_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT :
			src | VK_IMAGE_USAGE_TRANSFER_DST_BIT);
	}
	VkBuffer sparse;
	CK(vkCreateBuffer(dev, &(VkBufferCreateInfo){ VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
		.flags = VK_BUFFER_CREATE_SPARSE_BINDING_BIT | VK_BUFFER_CREATE_SPARSE_RESIDENCY_BIT | VK_BUFFER_CREATE_SPARSE_ALIASED_BIT,
		.size = 256 * PAGE, .usage = VK_BUFFER_USAGE_TRANSFER_DST_BIT | VK_BUFFER_USAGE_STORAGE_TEXEL_BUFFER_BIT }, NULL, &sparse));
	VkBufferView view;
	CK(vkCreateBufferView(dev, &(VkBufferViewCreateInfo){ VK_STRUCTURE_TYPE_BUFFER_VIEW_CREATE_INFO, .buffer = sparse,
		.format = VK_FORMAT_R32_UINT, .range = 64 * PAGE }, NULL, &view));

	VkFence fence;
	CK(vkCreateFence(dev, &(VkFenceCreateInfo){ VK_STRUCTURE_TYPE_FENCE_CREATE_INFO }, NULL, &fence));
	VkCommandBuffer cmd = begin();
	vkCmdFillBuffer(cmd, readback, 0, PAGE, 0x5555);
	CK(vkEndCommandBuffer(cmd));
	for (uint32_t r = 0; r < rounds; r++) {
		for (uint32_t j = 0; j < 20; j++) {
			if ((kinds & 8) && rnd(4) == 0) {
				const int on = rnd(3) != 0;
				VkSparseMemoryBind b = { rnd(256) * (VkDeviceSize)PAGE, PAGE, on ? heap : VK_NULL_HANDLE,
					on ? rnd(1000) * (VkDeviceSize)PAGE : 0, 0 };
				VkSparseBufferMemoryBindInfo bi = { sparse, 1, &b };
				bind(&(VkBindSparseInfo){ VK_STRUCTURE_TYPE_BIND_SPARSE_INFO, .bufferBindCount = 1, .pBufferBinds = &bi });
				continue;
			}
			const uint32_t i = rnd(images);
			bound[i] = rnd(4) != 0;
			bind_layers(&im[i], 0, 1, bound[i], rnd(900));
		}
		CK(vkQueueSubmit(queue, 1, &(VkSubmitInfo){ VK_STRUCTURE_TYPE_SUBMIT_INFO, .commandBufferCount = 1, .pCommandBuffers = &cmd },
			fence));
		const VkResult result = vkWaitForFences(dev, 1, &fence, VK_TRUE, 20000000000ull);
		if (result) {
			printf("FAIL sparse bind order, %s: round %u of %u, fence = %d\n", what, r, rounds, result);
			fflush(stdout);
			/* The queue does not come back: teardown would wait for it */
			_exit(1);
		}
		CK(vkResetFences(dev, 1, &fence));
	}
	/* Images on pages of their own */
	uint32_t wrong = 0, checked = 0;
	for (uint32_t i = 0; i < images; i++) {
		if (!(kinds & 6) || im[i].f == &formats[6]) continue;
		bind_layers(&im[i], 0, 1, 1, i * 4);
		wrong += check(&im[i], 0, 1, 1, 0, what);
		checked++;
	}
	printf("%s sparse bind order, %s: %u rounds of 20 binds, %u of %u images wrong\n", wrong ? "FAIL" : "OK  ", what, rounds, wrong,
		checked);
	failures += wrong != 0;
	vkFreeCommandBuffers(dev, pool, 1, &cmd);
	vkDestroyFence(dev, fence, NULL);
	vkDestroyBufferView(dev, view, NULL);
	vkDestroyBuffer(dev, sparse, NULL);
	for (uint32_t i = 0; i < images; i++) vkDestroyImage(dev, im[i].image, NULL);
}

int main(int argc, char **argv)
{
	if (argc < 2 || (strcmp(argv[1], "contents") && strcmp(argv[1], "order"))) {
		fprintf(stderr, "usage: %s contents|order [rounds]\n", argv[0]);
		return 2;
	}
	VkApplicationInfo app = { VK_STRUCTURE_TYPE_APPLICATION_INFO, .apiVersion = VK_API_VERSION_1_3 };
	VkInstance instance;
	CK(vkCreateInstance(&(VkInstanceCreateInfo){ VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app }, NULL, &instance));
	uint32_t n = 1;
	if (vkEnumeratePhysicalDevices(instance, &n, &pd) < 0 || !n) { printf("FAIL no physical device\n"); return 1; }
	VkPhysicalDeviceFeatures have, want = { .sparseBinding = 1, .sparseResidencyBuffer = 1, .sparseResidencyImage2D = 1,
		.sparseResidencyAliased = 1, .textureCompressionBC = 1 };
	vkGetPhysicalDeviceFeatures(pd, &have);
	if (!have.sparseBinding || !have.sparseResidencyImage2D || !have.sparseResidencyBuffer || !have.sparseResidencyAliased ||
		!have.textureCompressionBC) {
		printf("FAIL sparse residency or BC textures missing\n");
		return 1;
	}
	float priority = 1;
	VkDeviceQueueCreateInfo qi = { VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, .queueCount = 1, .pQueuePriorities = &priority };
	CK(vkCreateDevice(pd, &(VkDeviceCreateInfo){ VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, .queueCreateInfoCount = 1,
		.pQueueCreateInfos = &qi, .pEnabledFeatures = &want }, NULL, &dev));
	vkGetDeviceQueue(dev, 0, 0, &queue);
	CK(vkCreateCommandPool(dev, &(VkCommandPoolCreateInfo){ VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO }, NULL, &pool));
	heap_buffer = buffer(HEAP, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT, NULL, &heap);
	upload = buffer(HEAP, VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT, (void **)&up, NULL);
	readback = buffer(HEAP, VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT, (void **)&back, NULL);

	if (!strcmp(argv[1], "contents")) {
		contents();
	} else {
		const uint32_t rounds = argc > 2 ? (uint32_t)atoi(argv[2]) : 200;
		order(1, rounds, "read-only images");
		order(2, rounds, "storage images");
		order(2 | 8, rounds, "storage images and buffers");
		order(1 | 8, rounds, "read-only images and buffers");
		order(1 | 2, rounds, "read-only and storage images");
		order(2 | 4, rounds, "storage and BC7 images");
		order(1 | 2 | 4 | 8, rounds, "all kinds");
	}
	return failures != 0;
}
