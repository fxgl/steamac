/* Float NaN constants must preserve their raw bits. */
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <vulkan/vulkan.h>

#define CK(x) do { VkResult r_ = (x); if (r_) { fprintf(stderr, "FAIL %s = %d (line %d)\n", #x, r_, __LINE__); exit(1); } } while (0)

static VkShaderModule load_shader(VkDevice dev, const char *path)
{
	FILE *file = fopen(path, "rb");
	if (!file) { perror(path); exit(1); }
	if (fseek(file, 0, SEEK_END)) { perror(path); exit(1); }
	long size = ftell(file);
	if (size <= 0 || size % 4) { fprintf(stderr, "FAIL invalid SPIR-V size in %s\n", path); exit(1); }
	rewind(file);
	uint32_t *code = malloc(size);
	if (!code || fread(code, 1, size, file) != (size_t)size) {
		fprintf(stderr, "FAIL loading %s\n", path);
		exit(1);
	}
	fclose(file);
	VkShaderModuleCreateInfo ci = { VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO, .codeSize = size, .pCode = code };
	VkShaderModule shader;
	CK(vkCreateShaderModule(dev, &ci, NULL, &shader));
	free(code);
	return shader;
}

static void make_buffer(VkDevice dev, VkPhysicalDevice pd, VkDeviceSize size,
                        VkBuffer *buf, VkDeviceMemory *mem, void **map)
{
	VkBufferCreateInfo bci = { VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
		.size = size, .usage = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT };
	CK(vkCreateBuffer(dev, &bci, NULL, buf));
	VkMemoryRequirements mr;
	vkGetBufferMemoryRequirements(dev, *buf, &mr);
	VkPhysicalDeviceMemoryProperties mp;
	vkGetPhysicalDeviceMemoryProperties(pd, &mp);
	const VkMemoryPropertyFlags want = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT |
		VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
	uint32_t type = 0;
	for (; type < mp.memoryTypeCount; ++type)
		if ((mr.memoryTypeBits & (1u << type)) &&
		    (mp.memoryTypes[type].propertyFlags & want) == want)
			break;
	if (type == mp.memoryTypeCount) {
		fprintf(stderr, "FAIL no coherent host-visible memory\n");
		exit(1);
	}
	VkMemoryAllocateInfo mai = { VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
		.allocationSize = mr.size, .memoryTypeIndex = type };
	CK(vkAllocateMemory(dev, &mai, NULL, mem));
	CK(vkBindBufferMemory(dev, *buf, *mem, 0));
	CK(vkMapMemory(dev, *mem, 0, VK_WHOLE_SIZE, 0, map));
}

static int has_instance_ext(const char *name)
{
	uint32_t count = 0;
	if (vkEnumerateInstanceExtensionProperties(NULL, &count, NULL) != VK_SUCCESS || !count)
		return 0;
	VkExtensionProperties *exts = calloc(count, sizeof(*exts));
	if (vkEnumerateInstanceExtensionProperties(NULL, &count, exts) != VK_SUCCESS) {
		free(exts);
		return 0;
	}
	int found = 0;
	for (uint32_t i = 0; i < count; ++i)
		if (!strcmp(exts[i].extensionName, name)) found = 1;
	free(exts);
	return found;
}

static int has_device_ext(VkPhysicalDevice pd, const char *name)
{
	uint32_t count = 0;
	if (vkEnumerateDeviceExtensionProperties(pd, NULL, &count, NULL) != VK_SUCCESS || !count)
		return 0;
	VkExtensionProperties *exts = calloc(count, sizeof(*exts));
	if (vkEnumerateDeviceExtensionProperties(pd, NULL, &count, exts) != VK_SUCCESS) {
		free(exts);
		return 0;
	}
	int found = 0;
	for (uint32_t i = 0; i < count; ++i)
		if (!strcmp(exts[i].extensionName, name)) found = 1;
	free(exts);
	return found;
}

int main(int argc, char **argv)
{
	if (argc < 2 || argc > 3) {
		fprintf(stderr, "usage: %s <nan_const.comp.spv> [nan_const_f16.comp.spv]\n", argv[0]);
		return 2;
	}
	const char *inst_exts[1];
	uint32_t inst_ext_count = 0;
	VkInstanceCreateFlags inst_flags = 0;
	if (has_instance_ext("VK_KHR_portability_enumeration")) {
		inst_exts[inst_ext_count++] = "VK_KHR_portability_enumeration";
		inst_flags |= VK_INSTANCE_CREATE_ENUMERATE_PORTABILITY_BIT_KHR;
	}
	VkApplicationInfo app = { VK_STRUCTURE_TYPE_APPLICATION_INFO, .apiVersion = VK_API_VERSION_1_3 };
	VkInstanceCreateInfo ici = { VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
		.flags = inst_flags, .pApplicationInfo = &app,
		.enabledExtensionCount = inst_ext_count, .ppEnabledExtensionNames = inst_exts };
	VkInstance inst;
	CK(vkCreateInstance(&ici, NULL, &inst));
	uint32_t count = 1;
	VkPhysicalDevice pd;
	if (vkEnumeratePhysicalDevices(inst, &count, &pd) < 0 || !count) {
		fprintf(stderr, "FAIL no Vulkan physical device\n");
		return 1;
	}
	const char *dev_exts[1];
	uint32_t dev_ext_count = 0;
	if (has_device_ext(pd, "VK_KHR_portability_subset"))
		dev_exts[dev_ext_count++] = "VK_KHR_portability_subset";

	VkPhysicalDeviceShaderFloat16Int8Features f16_features = {
		VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SHADER_FLOAT16_INT8_FEATURES };
	VkPhysicalDevice16BitStorageFeatures storage16 = {
		VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_16BIT_STORAGE_FEATURES,
		.pNext = &f16_features };
	VkPhysicalDeviceFeatures2 features2 = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2,
		.pNext = &storage16 };
	vkGetPhysicalDeviceFeatures2(pd, &features2);
	int test_f16 = argc > 2 && f16_features.shaderFloat16 && storage16.storageBuffer16BitAccess;
	if (argc > 2 && !test_f16)
		printf("SKIP nan-const f16: shaderFloat16/storageBuffer16BitAccess not supported\n");
	if (test_f16) {
		storage16.storageBuffer16BitAccess = VK_TRUE;
		f16_features.shaderFloat16 = VK_TRUE;
		f16_features.shaderInt8 = VK_FALSE;
	}
	float priority = 1;
	VkDeviceQueueCreateInfo qci = { VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
		.queueCount = 1, .pQueuePriorities = &priority };
	VkDeviceCreateInfo dci = { VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
		.pNext = test_f16 ? &storage16 : NULL,
		.queueCreateInfoCount = 1, .pQueueCreateInfos = &qci,
		.enabledExtensionCount = dev_ext_count, .ppEnabledExtensionNames = dev_exts };
	VkDevice dev;
	CK(vkCreateDevice(pd, &dci, NULL, &dev));
	VkQueue queue;
	vkGetDeviceQueue(dev, 0, 0, &queue);

	const uint32_t input[4] = { 0x3fa00000u, 0xc0200000u, 0x40600000u, 0x40900000u };
	VkBuffer in_buf, out_buf;
	VkDeviceMemory in_mem, out_mem;
	void *in_map, *out_map;
	make_buffer(dev, pd, sizeof(input), &in_buf, &in_mem, &in_map);
	make_buffer(dev, pd, 48, &out_buf, &out_mem, &out_map);
	memcpy(in_map, input, sizeof(input));
	memset(out_map, 0, 48);
	const uint32_t *out_ptr = out_map;

	VkDescriptorSetLayoutBinding bindings[2] = {
		{ 0, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1, VK_SHADER_STAGE_COMPUTE_BIT },
		{ 1, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1, VK_SHADER_STAGE_COMPUTE_BIT },
	};
	VkDescriptorSetLayoutCreateInfo dlci = { VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
		.bindingCount = 2, .pBindings = bindings };
	VkDescriptorSetLayout dl;
	CK(vkCreateDescriptorSetLayout(dev, &dlci, NULL, &dl));
	VkPipelineLayoutCreateInfo plci = { VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO,
		.setLayoutCount = 1, .pSetLayouts = &dl };
	VkPipelineLayout layout;
	CK(vkCreatePipelineLayout(dev, &plci, NULL, &layout));
	VkDescriptorPoolSize ps = { VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 2 };
	VkDescriptorPoolCreateInfo dpci = { VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO,
		.maxSets = 1, .poolSizeCount = 1, .pPoolSizes = &ps };
	VkDescriptorPool dp;
	CK(vkCreateDescriptorPool(dev, &dpci, NULL, &dp));
	VkDescriptorSetAllocateInfo dsai = { VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO,
		.descriptorPool = dp, .descriptorSetCount = 1, .pSetLayouts = &dl };
	VkDescriptorSet ds;
	CK(vkAllocateDescriptorSets(dev, &dsai, &ds));
	VkDescriptorBufferInfo dbi[2] = { { in_buf, 0, sizeof(input) }, { out_buf, 0, 48 } };
	VkWriteDescriptorSet writes[2];
	for (unsigned i = 0; i < 2; ++i) {
		writes[i] = (VkWriteDescriptorSet){ VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
			.dstSet = ds, .dstBinding = i, .descriptorCount = 1,
			.descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER,
			.pBufferInfo = &dbi[i] };
	}
	vkUpdateDescriptorSets(dev, 2, writes, 0, NULL);

	VkShaderModule shader = load_shader(dev, argv[1]);
	VkComputePipelineCreateInfo ci = { VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO,
		.stage = { VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
			.stage = VK_SHADER_STAGE_COMPUTE_BIT, .module = shader, .pName = "main" },
		.layout = layout };
	VkPipeline pipeline;
	CK(vkCreateComputePipelines(dev, VK_NULL_HANDLE, 1, &ci, NULL, &pipeline));
	vkDestroyShaderModule(dev, shader, NULL);
	VkPipeline f16_pipeline = VK_NULL_HANDLE;
	if (test_f16) {
		VkShaderModule f16_shader = load_shader(dev, argv[2]);
		VkComputePipelineCreateInfo f16ci = { VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO,
			.stage = { VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
				.stage = VK_SHADER_STAGE_COMPUTE_BIT, .module = f16_shader, .pName = "main" },
			.layout = layout };
		CK(vkCreateComputePipelines(dev, VK_NULL_HANDLE, 1, &f16ci, NULL, &f16_pipeline));
		vkDestroyShaderModule(dev, f16_shader, NULL);
	}

	VkCommandPoolCreateInfo cpci = { VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO };
	VkCommandPool pool;
	CK(vkCreateCommandPool(dev, &cpci, NULL, &pool));
	VkCommandBufferAllocateInfo cbai = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
		.commandPool = pool, .commandBufferCount = 1 };
	VkCommandBuffer cmd;
	CK(vkAllocateCommandBuffers(dev, &cbai, &cmd));
	VkCommandBufferBeginInfo begin = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO };
	VkMemoryBarrier barrier = { VK_STRUCTURE_TYPE_MEMORY_BARRIER,
		.srcAccessMask = VK_ACCESS_SHADER_WRITE_BIT,
		.dstAccessMask = VK_ACCESS_HOST_READ_BIT };
	VkSubmitInfo submit = { VK_STRUCTURE_TYPE_SUBMIT_INFO,
		.commandBufferCount = 1, .pCommandBuffers = &cmd };
	CK(vkBeginCommandBuffer(cmd, &begin));
	vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pipeline);
	vkCmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, layout, 0, 1, &ds, 0, NULL);
	vkCmdDispatch(cmd, 1, 1, 1);
	vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
		VK_PIPELINE_STAGE_HOST_BIT, 0, 1, &barrier, 0, NULL, 0, NULL);
	CK(vkEndCommandBuffer(cmd));
	CK(vkQueueSubmit(queue, 1, &submit, VK_NULL_HANDLE));
	CK(vkQueueWaitIdle(queue));

	/* Metal quiets signaling NaNs (lanes 8/9) but keeps sign and payload. */
	const uint32_t expected[12] = {
		0x3f200000u, 0x7fc12345u, 0xffffffffu, 0x40b00000u,
		0xffc00001u, 0xbf200000u, 0x7fd54321u, 0x80000000u,
		0x7fc00001u, 0xffc00001u, 0x3fa00000u, 0x00000000u,
	};
	int failed = 0;
	for (unsigned i = 0; i < 12; ++i) {
		int ok = out_ptr[i] == expected[i];
		printf("%s nan-const lane %u: 0x%08" PRIx32 " (want 0x%08" PRIx32 ")\n",
		       ok ? "OK" : "FAIL", i, out_ptr[i], expected[i]);
		failed |= !ok;
	}
	if (!failed)
		printf("OK nan-const: float NaN constants keep their exact bit patterns\n");

	if (f16_pipeline != VK_NULL_HANDLE) {
		CK(vkResetCommandPool(dev, pool, 0));
		CK(vkBeginCommandBuffer(cmd, &begin));
		vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, f16_pipeline);
		vkCmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, layout, 0, 1, &ds, 0, NULL);
		vkCmdDispatch(cmd, 1, 1, 1);
		vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
			VK_PIPELINE_STAGE_HOST_BIT, 0, 1, &barrier, 0, NULL, 0, NULL);
		CK(vkEndCommandBuffer(cmd));
		CK(vkQueueSubmit(queue, 1, &submit, VK_NULL_HANDLE));
		CK(vkQueueWaitIdle(queue));
		const uint32_t expected_f16[2] = { 0x7e45u, 0xfe45u };
		uint16_t actual_f16[2];
		memcpy(actual_f16, out_ptr, sizeof(actual_f16));
		for (unsigned i = 0; i < 2; ++i) {
			int ok = actual_f16[i] == expected_f16[i];
			printf("%s nan-const f16 lane %u: 0x%04x (want 0x%04x)\n",
			       ok ? "OK" : "FAIL", i, actual_f16[i], expected_f16[i]);
			failed |= !ok;
		}
	}

	vkDestroyCommandPool(dev, pool, NULL);
	vkDestroyPipeline(dev, pipeline, NULL);
	if (f16_pipeline != VK_NULL_HANDLE)
		vkDestroyPipeline(dev, f16_pipeline, NULL);
	vkDestroyDescriptorPool(dev, dp, NULL);
	vkDestroyPipelineLayout(dev, layout, NULL);
	vkDestroyDescriptorSetLayout(dev, dl, NULL);
	vkUnmapMemory(dev, in_mem);
	vkUnmapMemory(dev, out_mem);
	vkDestroyBuffer(dev, in_buf, NULL);
	vkDestroyBuffer(dev, out_buf, NULL);
	vkFreeMemory(dev, in_mem, NULL);
	vkFreeMemory(dev, out_mem, NULL);
	vkDestroyDevice(dev, NULL);
	vkDestroyInstance(inst, NULL);
	return failed;
}
