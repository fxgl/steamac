/* KosmicKrisp 0174 and 0178: pipelines whose shaders use an undefined image (OpUndef) are created.
 * Usage: undef_images comp|frag <shader.spv> [vertex.spv] */
#include <vulkan/vulkan.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHECK(expr) do { VkResult r=(expr); if (r!=VK_SUCCESS) { fprintf(stderr,"%s: %d\n",#expr,r);exit(1); } } while(0)
static VkDevice device;
static VkShaderModule module(const char *file) {
    uint32_t buf[4096];
    FILE *f=fopen(file,"rb");
    if (!f) exit(2);
    size_t n=fread(buf,1,sizeof buf,f);
    if (!feof(f) || !n || n%4) exit(2);
    fclose(f);
    VkShaderModule m;
    VkShaderModuleCreateInfo ci={.sType=VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO,.codeSize=n,.pCode=buf};
    CHECK(vkCreateShaderModule(device,&ci,NULL,&m));
    return m;
}
int main(int argc,char **argv) {
    if(argc<3) return 2;
    int compute=!strcmp(argv[1],"comp");
    if(!compute && argc!=4) return 2;
    VkInstance instance;
    VkApplicationInfo app={.sType=VK_STRUCTURE_TYPE_APPLICATION_INFO,.apiVersion=VK_API_VERSION_1_3};
    VkInstanceCreateInfo ci={.sType=VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,.pApplicationInfo=&app};
    CHECK(vkCreateInstance(&ci,NULL,&instance));
    uint32_t count=1;
    VkPhysicalDevice gpu;
    CHECK(vkEnumeratePhysicalDevices(instance,&count,&gpu));
    if(!count) return 2;
    float priority=1;
    VkDeviceQueueCreateInfo q={.sType=VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,.queueCount=1,.pQueuePriorities=&priority};
    VkPhysicalDeviceDynamicRenderingFeatures dr={.sType=VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DYNAMIC_RENDERING_FEATURES,.dynamicRendering=1};
    VkPhysicalDeviceFeatures enabled={.fragmentStoresAndAtomics=1};
    VkDeviceCreateInfo dc={.sType=VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,.pNext=&dr,.pEnabledFeatures=&enabled,.queueCreateInfoCount=1,.pQueueCreateInfos=&q};
    CHECK(vkCreateDevice(gpu,&dc,NULL,&device));
    VkDescriptorSetLayoutBinding sampler={0,VK_DESCRIPTOR_TYPE_SAMPLER,1,VK_SHADER_STAGE_FRAGMENT_BIT};
    VkDescriptorSetLayoutCreateInfo sc={.sType=VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,.bindingCount=1,.pBindings=&sampler};
    VkDescriptorSetLayout set;
    CHECK(vkCreateDescriptorSetLayout(device,&sc,NULL,&set));
    VkPipelineLayout layout;
    VkPipelineLayoutCreateInfo lc={.sType=VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO,.setLayoutCount=1,.pSetLayouts=&set};
    CHECK(vkCreatePipelineLayout(device,&lc,NULL,&layout));
    VkPipelineShaderStageCreateInfo stages[2]={
        {.sType=VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,.pName="main",.stage=compute?VK_SHADER_STAGE_COMPUTE_BIT:VK_SHADER_STAGE_FRAGMENT_BIT,.module=module(argv[2])},
        {.sType=VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,.pName="main",.stage=VK_SHADER_STAGE_VERTEX_BIT}};
    VkPipeline pipe;
    if(compute) {
        VkComputePipelineCreateInfo pc={.sType=VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO,.layout=layout,.stage=stages[0]};
        CHECK(vkCreateComputePipelines(device,0,1,&pc,NULL,&pipe));
    } else {
        stages[1].module=module(argv[3]);
        VkFormat fmt=VK_FORMAT_R8G8B8A8_UNORM;
        VkPipelineRenderingCreateInfo render={.sType=VK_STRUCTURE_TYPE_PIPELINE_RENDERING_CREATE_INFO,.colorAttachmentCount=1,.pColorAttachmentFormats=&fmt};
        VkPipelineVertexInputStateCreateInfo vi={.sType=VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO};
        VkPipelineInputAssemblyStateCreateInfo ia={.sType=VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO,.topology=VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST};
        VkViewport vp={0,0,1,1,0,1};
        VkRect2D rect={{0,0},{1,1}};
        VkPipelineViewportStateCreateInfo view={.sType=VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO,.viewportCount=1,.scissorCount=1,.pViewports=&vp,.pScissors=&rect};
        VkPipelineRasterizationStateCreateInfo rs={.sType=VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO,.lineWidth=1};
        VkPipelineMultisampleStateCreateInfo ms={.sType=VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO,.rasterizationSamples=VK_SAMPLE_COUNT_1_BIT};
        VkPipelineColorBlendAttachmentState color={.colorWriteMask=15};
        VkPipelineColorBlendStateCreateInfo blend={.sType=VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO,.attachmentCount=1,.pAttachments=&color};
        VkGraphicsPipelineCreateInfo pc={.sType=VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO,.layout=layout,.pNext=&render,.stageCount=2,.pStages=stages,.pVertexInputState=&vi,.pInputAssemblyState=&ia,.pViewportState=&view,.pRasterizationState=&rs,.pMultisampleState=&ms,.pColorBlendState=&blend};
        CHECK(vkCreateGraphicsPipelines(device,0,1,&pc,NULL,&pipe));
        vkDestroyShaderModule(device,stages[1].module,NULL);
    }
    vkDestroyPipeline(device,pipe,NULL);
    vkDestroyShaderModule(device,stages[0].module,NULL);
    vkDestroyPipelineLayout(device,layout,NULL);
    vkDestroyDescriptorSetLayout(device,set,NULL);
    vkDestroyDevice(device,NULL);
    vkDestroyInstance(instance,NULL);
    printf("OK undefined image: %s\n",argv[2]);
    return 0;
}
