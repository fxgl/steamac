/* Run inside a throwaway Venus guest (STEAMAC-8). Built by build-map-while-compiling.sh.
 * map_while_compiling comp.spv [pipelines]
 * A child keeps its ring busy for seconds with pipelines created on it, then allocates and maps memory,
 * and has a second thread create shared memory (a reply buffer) meanwhile, as games do while they load.
 * The parent, another Vulkan process, maps memory of its own and starts further Vulkan processes. Neither
 * may wait for the child: the host answered the child's blob request on the thread that serves the whole
 * guest, behind the child's wait for its ring. Prints the longest of each; fails over 1 s, or if the
 * child was not busy for 2 s.
 */
#define _GNU_SOURCE
#include <pthread.h>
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

static VkPhysicalDevice physical;
static VkDevice device;
static VkQueue queue;

static double now(void)
{
   struct timespec t;
   clock_gettime(CLOCK_MONOTONIC, &t);
   return t.tv_sec + t.tv_nsec / 1e9;
}

static void make_device(void)
{
   VkApplicationInfo app = { .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO, .apiVersion = VK_API_VERSION_1_1 };
   VkInstanceCreateInfo ici = { .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app };
   VkInstance instance;
   CHECK(vkCreateInstance(&ici, NULL, &instance));
   uint32_t n = 1;
   CHECK(vkEnumeratePhysicalDevices(instance, &n, &physical));
   if (!n) exit(1);
   float priority = 1;
   VkDeviceQueueCreateInfo qci = { .sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
      .queueCount = 1, .pQueuePriorities = &priority };
   VkDeviceCreateInfo dci = { .sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
      .queueCreateInfoCount = 1, .pQueueCreateInfos = &qci };
   CHECK(vkCreateDevice(physical, &dci, NULL, &device));
   vkGetDeviceQueue(device, 0, 0, &queue);
}

/* Allocates, maps, writes and reads back */
static void map_memory(uint32_t value)
{
   VkPhysicalDeviceMemoryProperties mp;
   vkGetPhysicalDeviceMemoryProperties(physical, &mp);
   uint32_t type = 0;
   while (!(mp.memoryTypes[type].propertyFlags & VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT)) type++;
   VkMemoryAllocateInfo ai = { .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .allocationSize = 4 << 20,
      .memoryTypeIndex = type };
   VkDeviceMemory memory;
   uint32_t *map;
   CHECK(vkAllocateMemory(device, &ai, NULL, &memory));
   CHECK(vkMapMemory(device, memory, 0, VK_WHOLE_SIZE, 0, (void **)&map));
   map[0] = map[(4 << 18) - 1] = value;
   if (map[0] != value || map[(4 << 18) - 1] != value) { puts("FAIL mapped memory"); exit(1); }
   vkFreeMemory(device, memory, NULL);
}

/* The first synchronous call of a thread gives it a ring of its own: shared memory */
static void *new_thread(void *arg)
{
   VkFormatProperties fp;
   vkGetPhysicalDeviceFormatProperties(physical, VK_FORMAT_R8_UNORM, &fp);
   map_memory(7);
   return arg;
}

static void busy_child(const char *path, uint32_t pipelines, int done)
{
   FILE *f = fopen(path, "rb");
   if (!f) exit(1);
   fseek(f, 0, SEEK_END);
   size_t size = ftell(f);
   rewind(f);
   uint32_t *code = malloc(size);
   if (fread(code, 1, size, f) != size) exit(1);
   make_device();
   VkShaderModuleCreateInfo sm = { .sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO, .codeSize = size, .pCode = code };
   VkShaderModule module;
   CHECK(vkCreateShaderModule(device, &sm, NULL, &module));
   VkDescriptorSetLayoutBinding b = { 0, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1, VK_SHADER_STAGE_COMPUTE_BIT, NULL };
   VkDescriptorSetLayoutCreateInfo dl = { .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
      .bindingCount = 1, .pBindings = &b };
   VkDescriptorSetLayout set;
   CHECK(vkCreateDescriptorSetLayout(device, &dl, NULL, &set));
   VkPipelineLayoutCreateInfo pl = { .sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO,
      .setLayoutCount = 1, .pSetLayouts = &set };
   VkPipelineLayout layout;
   CHECK(vkCreatePipelineLayout(device, &pl, NULL, &layout));
   /* With a command pool on this thread Venus creates its pipelines on the primary ring */
   VkCommandPoolCreateInfo cp = { .sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO };
   VkCommandPool pool;
   CHECK(vkCreateCommandPool(device, &cp, NULL, &pool));
   for (uint32_t i = 0; i < pipelines; i++) {
      float seed = (float)(((uint32_t)time(NULL) % 10000) * 256 + i); /* programs Metal has not seen */
      VkSpecializationMapEntry e = { 0, 0, 4 };
      VkSpecializationInfo si = { 1, &e, 4, &seed };
      VkComputePipelineCreateInfo ci = { .sType = VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO,
         .stage = { .sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_COMPUTE_BIT,
                    .module = module, .pName = "main", .pSpecializationInfo = &si }, .layout = layout };
      VkPipeline pipeline;
      CHECK(vkCreateComputePipelines(device, VK_NULL_HANDLE, 1, &ci, NULL, &pipeline));
   }
   pthread_t thread;
   pthread_create(&thread, NULL, new_thread, NULL);
   double t = now();
   map_memory(3);
   pthread_join(thread, NULL);
   t = now() - t;
   if (write(done, &t, sizeof(t)) != sizeof(t)) exit(1);
   _exit(0);
}

int main(int argc, char **argv)
{
   setvbuf(stdout, NULL, _IONBF, 0);
   if (argc < 2) return 2;
   if (!strcmp(argv[1], "device")) { make_device(); return 0; }
   /* fork before Vulkan starts threads */
   int go[2], done[2];
   if (pipe(go) || pipe(done)) return 1;
   pid_t child = fork();
   if (!child) {
      char c;
      if (read(go[0], &c, 1) != 1) exit(1);
      busy_child(argv[1], argc > 2 ? (uint32_t)atoi(argv[2]) : 60, done[1]);
   }
   make_device();
   map_memory(1);
   if (write(go[1], "g", 1) != 1) return 1;
   double worst_map = 0, worst_process = 0;
   unsigned rounds = 0;
   int status;
   pid_t r;
   while ((r = waitpid(child, &status, WNOHANG)) == 0) {
      double t = now();
      map_memory(rounds);
      t = now() - t;
      worst_map = t > worst_map ? t : worst_map;
      t = now();
      pid_t p = vfork();
      if (!p) { execl("/proc/self/exe", argv[0], "device", (char *)NULL); _exit(127); }
      int s;
      waitpid(p, &s, 0);
      if (s) { printf("FAIL Vulkan process: status 0x%x\n", s); return 1; }
      t = now() - t;
      worst_process = t > worst_process ? t : worst_process;
      rounds++;
      usleep(20000);
   }
   double busy = 0;
   if (r < 0 || status || read(done[0], &busy, sizeof(busy)) != sizeof(busy)) { puts("FAIL child"); return 1; }
   const int failed = worst_map > 1 || worst_process > 1 || busy < 2;
   printf("%s child mapped after %.2f s; %u rounds: longest map %.2f s, longest process %.2f s\n",
          failed ? "FAIL" : "PASS", busy, rounds, worst_map, worst_process);
   return failed;
}
