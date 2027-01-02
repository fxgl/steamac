/* #174: verify the float controls that vkd3d-proton needs for native FP16 shaders. */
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

int main(int argc, char **argv)
{
	if (argc != 2) { fprintf(stderr, "usage: %s <fp16_denorm.comp.spv>\n", argv[0]); return 2; }
	VkApplicationInfo app = { VK_STRUCTURE_TYPE_APPLICATION_INFO, .apiVersion = VK_API_VERSION_1_3 };
	VkInstanceCreateInfo ici = { VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app };
	VkInstance inst;
	CK(vkCreateInstance(&ici, NULL, &inst));
	uint32_t count = 1;
	VkPhysicalDevice pd;
	if (vkEnumeratePhysicalDevices(inst, &count, &pd) < 0 || !count) {
		fprintf(stderr, "FAIL no Vulkan physical device\n");
		return 1;
	}
	VkPhysicalDeviceFloatControlsProperties fc = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FLOAT_CONTROLS_PROPERTIES };
	VkPhysicalDeviceProperties2 props = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2, &fc };
	vkGetPhysicalDeviceProperties2(pd, &props);
	if (!fc.shaderDenormPreserveFloat16 ||
	    (fc.denormBehaviorIndependence != VK_SHADER_FLOAT_CONTROLS_INDEPENDENCE_32_BIT_ONLY && fc.denormBehaviorIndependence != VK_SHADER_FLOAT_CONTROLS_INDEPENDENCE_ALL)) {
		fprintf(stderr, "FAIL %s: shaderDenormPreserveFloat16=%u, denormBehaviorIndependence=%d (want true, 32_BIT_ONLY or ALL)\n",
		        props.properties.deviceName, fc.shaderDenormPreserveFloat16, fc.denormBehaviorIndependence);
		return 1;
	}
	printf("OK %s: shaderDenormPreserveFloat16=true, denormBehaviorIndependence=%s\n", props.properties.deviceName, fc.denormBehaviorIndependence == VK_SHADER_FLOAT_CONTROLS_INDEPENDENCE_ALL ? "ALL" : "32_BIT_ONLY");

	VkPhysicalDeviceShaderFloat16Int8Features fp16 = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SHADER_FLOAT16_INT8_FEATURES,
		.shaderFloat16 = VK_TRUE };
	float priority = 1;
	VkDeviceQueueCreateInfo qci = { VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, .queueCount = 1, .pQueuePriorities = &priority };
	VkDeviceCreateInfo dci = { VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, &fp16, .queueCreateInfoCount = 1, .pQueueCreateInfos = &qci };
	VkDevice dev;
	CK(vkCreateDevice(pd, &dci, NULL, &dev));
	VkQueue queue;
	vkGetDeviceQueue(dev, 0, 0, &queue);

	/* Low then high half lane. Two independent products distinguish flushing
	 * a subnormal operand from flushing a subnormal arithmetic result. */
	const uint32_t data[] = {
		0x80010200, 0x64004400, /* (+2^-15, -2^-24) * (4, 1024) -> (+2^-13, -2^-14) */
		0x84000400, 0x14003800, /* (+2^-14, -2^-14) * (1/2, 2^-10) -> (+2^-15, -2^-24) */
		UINT32_MAX, UINT32_MAX,
	};
	VkBufferCreateInfo bci = { VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, .size = sizeof(data), .usage = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT };
	VkBuffer buf;
	CK(vkCreateBuffer(dev, &bci, NULL, &buf));
	VkMemoryRequirements mr;
	vkGetBufferMemoryRequirements(dev, buf, &mr);
	VkPhysicalDeviceMemoryProperties mp;
	vkGetPhysicalDeviceMemoryProperties(pd, &mp);
	const VkMemoryPropertyFlags coherent = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
	uint32_t type = 0;
	for (; type < mp.memoryTypeCount; ++type)
		if ((mr.memoryTypeBits & (1u << type)) && (mp.memoryTypes[type].propertyFlags & coherent) == coherent)
			break;
	if (type == mp.memoryTypeCount) { fprintf(stderr, "FAIL no coherent host-visible memory for the storage buffer\n"); return 1; }
	VkMemoryAllocateInfo mai = { VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .allocationSize = mr.size, .memoryTypeIndex = type };
	VkDeviceMemory mem;
	CK(vkAllocateMemory(dev, &mai, NULL, &mem));
	CK(vkBindBufferMemory(dev, buf, mem, 0));
	void *ptr;
	CK(vkMapMemory(dev, mem, 0, VK_WHOLE_SIZE, 0, &ptr));
	memcpy(ptr, data, sizeof(data));
	const uint32_t *map = ptr;

	VkDescriptorSetLayoutBinding binding = { 0, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1, VK_SHADER_STAGE_COMPUTE_BIT };
	VkDescriptorSetLayoutCreateInfo dlci = { VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO, .bindingCount = 1, .pBindings = &binding };
	VkDescriptorSetLayout dl;
	CK(vkCreateDescriptorSetLayout(dev, &dlci, NULL, &dl));
	VkPipelineLayoutCreateInfo plci = { VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO, .setLayoutCount = 1, .pSetLayouts = &dl };
	VkPipelineLayout layout;
	CK(vkCreatePipelineLayout(dev, &plci, NULL, &layout));
	VkDescriptorPoolSize ps = { VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1 };
	VkDescriptorPoolCreateInfo dpci = { VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO, .maxSets = 1, .poolSizeCount = 1, .pPoolSizes = &ps };
	VkDescriptorPool dp;
	CK(vkCreateDescriptorPool(dev, &dpci, NULL, &dp));
	VkDescriptorSetAllocateInfo dsai = { VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO, .descriptorPool = dp,
		.descriptorSetCount = 1, .pSetLayouts = &dl };
	VkDescriptorSet ds;
	CK(vkAllocateDescriptorSets(dev, &dsai, &ds));
	VkDescriptorBufferInfo dbi = { buf, 0, sizeof(data) };
	VkWriteDescriptorSet write = { VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = ds, .descriptorCount = 1,
		.descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, .pBufferInfo = &dbi };
	vkUpdateDescriptorSets(dev, 1, &write, 0, NULL);

	VkShaderModule shader = load_shader(dev, argv[1]);
	VkComputePipelineCreateInfo ci = { VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO,
		.stage = { VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_COMPUTE_BIT, .module = shader, .pName = "main" },
		.layout = layout };
	VkPipeline pipeline;
	CK(vkCreateComputePipelines(dev, VK_NULL_HANDLE, 1, &ci, NULL, &pipeline));
	vkDestroyShaderModule(dev, shader, NULL);

	VkCommandPoolCreateInfo cpci = { VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO };
	VkCommandPool pool;
	CK(vkCreateCommandPool(dev, &cpci, NULL, &pool));
	VkCommandBufferAllocateInfo cbai = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, .commandPool = pool, .commandBufferCount = 1 };
	VkCommandBuffer cmd;
	CK(vkAllocateCommandBuffers(dev, &cbai, &cmd));
	VkCommandBufferBeginInfo begin = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO };
	CK(vkBeginCommandBuffer(cmd, &begin));
	vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pipeline);
	vkCmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, layout, 0, 1, &ds, 0, NULL);
	vkCmdDispatch(cmd, 1, 1, 1);
	VkMemoryBarrier barrier = { VK_STRUCTURE_TYPE_MEMORY_BARRIER, .srcAccessMask = VK_ACCESS_SHADER_WRITE_BIT,
		.dstAccessMask = VK_ACCESS_HOST_READ_BIT };
	vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT, VK_PIPELINE_STAGE_HOST_BIT, 0, 1, &barrier, 0, NULL, 0, NULL);
	CK(vkEndCommandBuffer(cmd));
	VkSubmitInfo submit = { VK_STRUCTURE_TYPE_SUBMIT_INFO, .commandBufferCount = 1, .pCommandBuffers = &cmd };
	CK(vkQueueSubmit(queue, 1, &submit, VK_NULL_HANDLE));
	CK(vkQueueWaitIdle(queue));

	const uint32_t expected[] = { 0x84000800, 0x80010200 };
	const char *cases[] = { "subnormal inputs", "subnormal outputs" };
	int failed = 0;
	for (unsigned i = 0; i < 2; ++i) {
		uint32_t actual = map[4 + i];
		int ok = actual == expected[i];
		printf("%s FP16 DenormPreserve %s: 0x%08" PRIx32 " (want 0x%08" PRIx32 ")\n",
		       ok ? "OK" : "FAIL", cases[i], actual, expected[i]);
		failed |= !ok;
	}

	vkDestroyCommandPool(dev, pool, NULL);
	vkDestroyPipeline(dev, pipeline, NULL);
	vkDestroyDescriptorPool(dev, dp, NULL);
	vkDestroyPipelineLayout(dev, layout, NULL);
	vkDestroyDescriptorSetLayout(dev, dl, NULL);
	vkUnmapMemory(dev, mem);
	vkDestroyBuffer(dev, buf, NULL);
	vkFreeMemory(dev, mem, NULL);
	vkDestroyDevice(dev, NULL);
	vkDestroyInstance(inst, NULL);
	return failed;
}
