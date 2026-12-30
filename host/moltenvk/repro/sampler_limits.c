/* STEAMAC-G, BioShock Infinite on M1 and M2 Macs: the driver advertises 4000 samplers there, DXVK keeps up to 2048
 * different ones, and vkCreateSampler failed past the 1024 Metal reports as maxArgumentBufferSamplerCount. Venus
 * creates samplers without waiting, so the first descriptor update with one killed the game.
 * Creating them past Metal's limit makes shaders read a wrong sampler from the 1024th on, so the driver has to share
 * similar ones. 3008 samplers alive at once, each with a LOD clamp of its own (steps of 1/256 level, in an order that
 * spreads the first ones over all levels), read an image whose levels hold their number: all must be created and select
 * their LOD, or one within 1/16 level where Metal has 1024. A second device takes 512 first, the limit is the process's.
 * After they are destroyed, 512 new ones select their LOD exactly: the samplers were given back.
 * Run: sampler_limits <spv dir>
 */
#include <math.h>
#include "shader_test.h"

#define SAMPLERS 3008u
#define LEVELS 13u

int main(int argc, char **argv)
{
	if (argc != 2) return 2;
	VkApplicationInfo app = { VK_STRUCTURE_TYPE_APPLICATION_INFO, .apiVersion = VK_API_VERSION_1_3 };
	VkInstanceCreateInfo ici = { VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app };
	VkInstance inst;
	CK(vkCreateInstance(&ici, NULL, &inst));
	uint32_t n = 1;
	if (vkEnumeratePhysicalDevices(inst, &n, &pd) < 0 || !n) { printf("FAIL no physical device\n"); return 1; }
	VkPhysicalDeviceProperties props;
	vkGetPhysicalDeviceProperties(pd, &props);
	if (props.limits.maxSamplerAllocationCount < SAMPLERS) {
		printf("SKIP sampler_limits: maxSamplerAllocationCount %u\n", props.limits.maxSamplerAllocationCount);
		return 0;
	}
	float prio = 1;
	VkDeviceQueueCreateInfo qci = { VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, .queueCount = 1, .pQueuePriorities = &prio };
	VkPhysicalDeviceFeatures features = { .shaderSampledImageArrayDynamicIndexing = VK_TRUE };
	VkDeviceCreateInfo dci = { VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, .pEnabledFeatures = &features, .queueCreateInfoCount = 1, .pQueueCreateInfos = &qci };
	CK(vkCreateDevice(pd, &dci, NULL, &dev));
	vkGetDeviceQueue(dev, 0, 0, &queue);
	VkCommandPoolCreateInfo cpci = { VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO };
	CK(vkCreateCommandPool(dev, &cpci, NULL, &pool));

	VkImageCreateInfo imci = { VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, .imageType = VK_IMAGE_TYPE_2D, .format = VK_FORMAT_R16_SFLOAT,
		.extent = { 1u << (LEVELS - 1), 1u << (LEVELS - 1), 1 }, .mipLevels = LEVELS, .arrayLayers = 1, .samples = VK_SAMPLE_COUNT_1_BIT,
		.usage = VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT };
	VkImage img;
	CK(vkCreateImage(dev, &imci, NULL, &img));
	VkMemoryRequirements mr;
	vkGetImageMemoryRequirements(dev, img, &mr);
	VkMemoryAllocateInfo mai = { VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .allocationSize = mr.size,
		.memoryTypeIndex = mem_type(mr.memoryTypeBits, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT) };
	VkDeviceMemory imem;
	CK(vkAllocateMemory(dev, &mai, NULL, &imem));
	CK(vkBindImageMemory(dev, img, imem, 0));
	VkImageViewCreateInfo ivci = { VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO, .image = img, .viewType = VK_IMAGE_VIEW_TYPE_2D,
		.format = VK_FORMAT_R16_SFLOAT, .subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, LEVELS, 0, 1 } };
	VkImageView iv;
	CK(vkCreateImageView(dev, &ivci, NULL, &iv));
	VkCommandBuffer cmd = begin();
	VkImageMemoryBarrier ib = { VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER, .dstAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT,
		.newLayout = VK_IMAGE_LAYOUT_GENERAL, .srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
		.dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED, .image = img, .subresourceRange = ivci.subresourceRange };
	vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 0, NULL, 0, NULL, 1, &ib);
	for (uint32_t l = 0; l < LEVELS; l++) {
		VkClearColorValue c = { .float32 = { (float)l } };
		VkImageSubresourceRange r = { VK_IMAGE_ASPECT_COLOR_BIT, l, 1, 0, 1 };
		vkCmdClearColorImage(cmd, img, VK_IMAGE_LAYOUT_GENERAL, &c, 1, &r);
	}
	submit(cmd);

	VkDevice other;
	CK(vkCreateDevice(pd, &dci, NULL, &other));
	static VkSampler others[512];
	for (uint32_t i = 0; i < 512; i++) {
		VkSamplerCreateInfo ci = { VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO, .minFilter = VK_FILTER_LINEAR, .magFilter = VK_FILTER_LINEAR,
			.mipmapMode = VK_SAMPLER_MIPMAP_MODE_LINEAR, .minLod = (float)i / 512.0f, .maxLod = 5 };
		CK(vkCreateSampler(other, &ci, NULL, &others[i]));
	}
	static VkSampler samplers[SAMPLERS];
	static float lods[SAMPLERS];
	float *values;
	VkBuffer buf = host_buffer(SAMPLERS * sizeof(float), VK_BUFFER_USAGE_STORAGE_BUFFER_BIT, (void **)&values);
	VkDescriptorSetLayoutBinding b[2] = { { 0, VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, 64, VK_SHADER_STAGE_COMPUTE_BIT, NULL },
		{ 1, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1, VK_SHADER_STAGE_COMPUTE_BIT, NULL } };
	VkDescriptorSetLayoutCreateInfo slci = { VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO, .bindingCount = 2, .pBindings = b };
	VkDescriptorSetLayout sl;
	CK(vkCreateDescriptorSetLayout(dev, &slci, NULL, &sl));
	VkPushConstantRange pc = { VK_SHADER_STAGE_COMPUTE_BIT, 0, 4 };
	VkPipelineLayoutCreateInfo plci = { VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO, .setLayoutCount = 1, .pSetLayouts = &sl,
		.pushConstantRangeCount = 1, .pPushConstantRanges = &pc };
	VkPipelineLayout layout;
	CK(vkCreatePipelineLayout(dev, &plci, NULL, &layout));
	char path[1024];
	snprintf(path, sizeof(path), "%s/sampler_limits.comp.spv", argv[1]);
	VkComputePipelineCreateInfo cpi = { VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO, .stage = { VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
		.stage = VK_SHADER_STAGE_COMPUTE_BIT, .module = module(path), .pName = "main" }, .layout = layout };
	VkPipeline p;
	CK(vkCreateComputePipelines(dev, VK_NULL_HANDLE, 1, &cpi, NULL, &p));
	const uint32_t sets = SAMPLERS / 64;
	VkDescriptorPoolSize ps[2] = { { VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, 2 * SAMPLERS }, { VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 2 * sets } };
	VkDescriptorPoolCreateInfo dpci = { VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO, .maxSets = 2 * sets, .poolSizeCount = 2, .pPoolSizes = ps };
	VkDescriptorPool dp;
	CK(vkCreateDescriptorPool(dev, &dpci, NULL, &dp));
	uint32_t bad = 0;
	for (int round = 0; round < 2; round++) {
		const uint32_t count = round ? 512 : SAMPLERS;
		const float tolerance = round ? 0.02f : 1.0f / 16.0f;
		for (uint32_t i = 0; i < count; i++) {
			lods[i] = (float)(i * 1201u % SAMPLERS) / 256.0f + (round ? 0.5f / 256.0f : 0.0f);
			VkSamplerCreateInfo ci = { VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO, .minFilter = VK_FILTER_LINEAR, .magFilter = VK_FILTER_LINEAR,
				.mipmapMode = VK_SAMPLER_MIPMAP_MODE_LINEAR, .minLod = lods[i], .maxLod = VK_LOD_CLAMP_NONE };
			VkResult r = vkCreateSampler(dev, &ci, NULL, &samplers[i]);
			if (r) { printf("FAIL vkCreateSampler %u of %u (maxSamplerAllocationCount %u): %d\n", i, count, props.limits.maxSamplerAllocationCount, r); return 1; }
		}
		cmd = begin();
		vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, p);
		for (uint32_t s = 0; s < count / 64; s++) {
			VkDescriptorSetAllocateInfo dsai = { VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO, .descriptorPool = dp, .descriptorSetCount = 1, .pSetLayouts = &sl };
			VkDescriptorSet set;
			CK(vkAllocateDescriptorSets(dev, &dsai, &set));
			VkDescriptorImageInfo ii[64];
			for (uint32_t i = 0; i < 64; i++) ii[i] = (VkDescriptorImageInfo){ samplers[s * 64 + i], iv, VK_IMAGE_LAYOUT_GENERAL };
			VkDescriptorBufferInfo bi = { buf, 0, VK_WHOLE_SIZE };
			VkWriteDescriptorSet writes[2] = {
				{ VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = set, .descriptorCount = 64, .descriptorType = VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, .pImageInfo = ii },
				{ VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = set, .dstBinding = 1, .descriptorCount = 1, .descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, .pBufferInfo = &bi } };
			vkUpdateDescriptorSets(dev, 2, writes, 0, NULL);
			vkCmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, layout, 0, 1, &set, 0, NULL);
			uint32_t first = s * 64;
			vkCmdPushConstants(cmd, layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, 4, &first);
			vkCmdDispatch(cmd, 64, 1, 1);
		}
		submit(cmd);
		uint32_t wrong = 0;
		float worst = 0;
		for (uint32_t i = 0; i < count; i++) {
			const float d = fabsf(values[i] - lods[i]);
			worst = d > worst ? d : worst;
			if (d > tolerance && !wrong++)
				printf("FAIL sampler %u: LOD %.3f, want %.3f\n", i, values[i], lods[i]);
		}
		printf("%-4s sampler_limits: %u of %u samplers alive at once select their LOD, at most %.4f off\n",
		       wrong ? "FAIL" : "OK", count - wrong, count, worst);
		bad += wrong;
		for (uint32_t i = 0; i < count; i++) vkDestroySampler(dev, samplers[i], NULL);
	}
	for (uint32_t i = 0; i < 512; i++) vkDestroySampler(other, others[i], NULL);
	vkDestroyDevice(other, NULL);
	vkDestroyDevice(dev, NULL);
	vkDestroyInstance(inst, NULL);
	return bad != 0;
}
