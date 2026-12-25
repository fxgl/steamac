/* Run inside a throwaway Venus guest on KosmicKrisp (STEAMAC-8, patch 0028).
 * glslangValidator -V giant.comp -o giant.spv   (straight-line code, several MiB of MSL)
 * gcc -O2 -std=gnu11 -Wall -Wextra -Werror exit_while_compiling.c -lvulkan -o exit_while_compiling
 * exit_while_compiling giant.spv [seconds]
 * A child creates a compute pipeline that Metal compiles for seconds and exits. The parent, another
 * Vulkan process, then submits empty work and starts further Vulkan processes. Neither may wait for
 * the dead child's compile. Prints the longest of each; fails over 1 s.
 */
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include <vulkan/vulkan.h>

#define CHECK(call) do { VkResult r = (call); if (r != VK_SUCCESS) { \
   fprintf(stderr, "%s: VkResult %d\n", #call, r); exit(1); } } while (0)

static double now(void)
{
   struct timespec t;
   clock_gettime(CLOCK_MONOTONIC, &t);
   return t.tv_sec + t.tv_nsec / 1e9;
}

static VkDevice make_device(VkQueue *queue)
{
   VkApplicationInfo app = { .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO, .apiVersion = VK_API_VERSION_1_1 };
   VkInstanceCreateInfo ici = { .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app };
   VkInstance instance;
   CHECK(vkCreateInstance(&ici, NULL, &instance));
   uint32_t n = 1;
   VkPhysicalDevice physical;
   CHECK(vkEnumeratePhysicalDevices(instance, &n, &physical));
   if (!n) exit(1);
   float priority = 1;
   VkDeviceQueueCreateInfo qci = { .sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
      .queueCount = 1, .pQueuePriorities = &priority };
   VkDeviceCreateInfo dci = { .sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
      .queueCreateInfoCount = 1, .pQueueCreateInfos = &qci };
   VkDevice device;
   CHECK(vkCreateDevice(physical, &dci, NULL, &device));
   vkGetDeviceQueue(device, 0, 0, queue);
   return device;
}

static void compile_and_exit(const char *path)
{
   FILE *f = fopen(path, "rb");
   if (!f) exit(1);
   fseek(f, 0, SEEK_END);
   size_t size = ftell(f);
   rewind(f);
   uint32_t *code = malloc(size);
   if (fread(code, 1, size, f) != size) exit(1);
   VkQueue queue;
   VkDevice device = make_device(&queue);
   VkShaderModuleCreateInfo sm = { .sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO, .codeSize = size, .pCode = code };
   VkShaderModule module;
   CHECK(vkCreateShaderModule(device, &sm, NULL, &module));
   VkDescriptorSetLayoutBinding b = { 0, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1, VK_SHADER_STAGE_COMPUTE_BIT, NULL };
   VkDescriptorSetLayoutCreateInfo dl = { .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
      .bindingCount = 1, .pBindings = &b };
   VkDescriptorSetLayout set;
   CHECK(vkCreateDescriptorSetLayout(device, &dl, NULL, &set));
   VkPushConstantRange pc = { VK_SHADER_STAGE_COMPUTE_BIT, 0, 4 };
   VkPipelineLayoutCreateInfo pl = { .sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO,
      .setLayoutCount = 1, .pSetLayouts = &set, .pushConstantRangeCount = 1, .pPushConstantRanges = &pc };
   VkPipelineLayout layout;
   CHECK(vkCreatePipelineLayout(device, &pl, NULL, &layout));
   /* a program Metal has not seen */
   uint32_t seed = (uint32_t)time(NULL) ^ (uint32_t)getpid() << 16;
   VkSpecializationMapEntry e = { 1, 0, 4 };
   VkSpecializationInfo si = { 1, &e, 4, &seed };
   VkComputePipelineCreateInfo ci = { .sType = VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO,
      .stage = { .sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_COMPUTE_BIT,
                 .module = module, .pName = "main", .pSpecializationInfo = &si }, .layout = layout };
   VkPipeline pipeline;
   CHECK(vkCreateComputePipelines(device, VK_NULL_HANDLE, 1, &ci, NULL, &pipeline));
   CHECK(vkDeviceWaitIdle(device)); /* the host has seen the pipeline */
   usleep(300000);
   kill(getpid(), SIGKILL);
}

int main(int argc, char **argv)
{
   setvbuf(stdout, NULL, _IONBF, 0);
   if (argc < 2) return 2;
   if (!strcmp(argv[1], "device")) { VkQueue q; make_device(&q); return 0; }
   const double seconds = argc > 2 ? atof(argv[2]) : 15;
   /* fork before Vulkan starts threads */
   int go[2];
   if (pipe(go)) return 1;
   pid_t child = fork();
   if (!child) { char c; if (read(go[0], &c, 1) != 1) exit(1); compile_and_exit(argv[1]); }
   VkQueue queue;
   VkDevice device = make_device(&queue);
   VkFenceCreateInfo fi = { .sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO };
   VkFence fence;
   CHECK(vkCreateFence(device, &fi, NULL, &fence));
   if (write(go[1], "g", 1) != 1) return 1;
   int status;
   waitpid(child, &status, 0);
   if (!WIFSIGNALED(status)) { puts("FAIL the child did not create its pipeline"); return 1; }
   double worst_submit = 0, worst_process = 0;
   unsigned submits = 0, processes = 0;
   for (const double end = now() + seconds; now() < end;) {
      double t = now();
      CHECK(vkQueueSubmit(queue, 0, NULL, fence));
      CHECK(vkWaitForFences(device, 1, &fence, VK_TRUE, UINT64_MAX));
      CHECK(vkResetFences(device, 1, &fence));
      t = now() - t;
      worst_submit = t > worst_submit ? t : worst_submit;
      submits++;
      t = now();
      pid_t p = vfork();
      if (!p) { execl("/proc/self/exe", argv[0], "device", (char *)NULL); _exit(127); }
      waitpid(p, &status, 0);
      if (status) { printf("FAIL Vulkan process: status 0x%x\n", status); return 1; }
      t = now() - t;
      worst_process = t > worst_process ? t : worst_process;
      processes++;
   }
   const int failed = worst_submit > 1 || worst_process > 1;
   printf("%s submits %u, longest %.2f s; processes %u, longest %.2f s\n", failed ? "FAIL" : "PASS",
          submits, worst_submit, processes, worst_process);
   return failed;
}
