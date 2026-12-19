// Display resize harness: boots the steamac guest like the launcher (kernel + initramfs,
// disks, gvproxy virtio-net, Venus GPU, one display, hvc0 + fx.progress console ports) but
// without a window or input devices, and takes commands on a FIFO while the VM runs:
//
//   resize W H WMM HMM   krun_display_resize(0, W, H, WMM, HMM)
//   dump PATH            write the last presented frame as PNG
//
// The display backend logs every framebuffer reconfiguration on stderr.
// Run by resize-test.sh; libkrun exits the process when the guest powers off.
#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <ImageIO/ImageIO.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <util.h>

#include <libkrun.h>
#include <libkrun_steamac_gpu.h>

static double start_time;

static double now(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

static void say(const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    fprintf(stderr, "[%8.3f] ", now() - start_time);
    vfprintf(stderr, fmt, ap);
    fputc('\n', stderr);
    va_end(ap);
}

static void die(const char *what, long r)
{
    say("%s failed: %ld", what, r);
    exit(1);
}

#define KRUN(call)                                                                                 \
    do {                                                                                           \
        KrunResult r_ = (call);                                                                     \
        if (r_ != 0) {                                                                             \
            say("%s failed: %s", #call, krun_result_name_cstr(r_));                                  \
            exit(1);                                                                               \
        }                                                                                          \
    } while (0)

static void *required(void *handle, const char *name)
{
    if (!handle)
        die(name, -1);
    return handle;
}

// The worker uses the back buffer until it presents or abandons its frame.
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static uint8_t *bufs[2];
static uint32_t width, height, format;
static uint32_t boot_width, boot_height;
static uint16_t boot_width_mm, boot_height_mm;
static int front;
static bool allocated, have_frame;
static unsigned long presents;

static KrunResult disp_info(void *data, uint32_t id, KrunDisplayInfoWriter writer, KrunError *err)
{
    (void)data;
    (void)err;
    if (id == 0) {
        krun_display_info_writer_size(writer, boot_width, boot_height);
        krun_display_info_writer_physical_size(writer, boot_width_mm, boot_height_mm);
    }
    krun_display_info_writer_destroy(writer);
    return id == 0 ? 0 : KRUN_ERROR_DISPLAY_BACKEND_INVALID_SCANOUT_ID;
}

static KrunResult disp_configure(void *data, uint32_t id, uint32_t w, uint32_t h,
                                 uint32_t fmt, KrunError *err)
{
    (void)data;
    (void)err;
    if (id != 0)
        return KRUN_ERROR_DISPLAY_BACKEND_INVALID_SCANOUT_ID;
    if (!w || !h || w > 16384 || h > 16384)
        return KRUN_ERROR_DISPLAY_BACKEND_INVALID_PARAM;

    pthread_mutex_lock(&lock);
    if (w != width || h != height || fmt != format) {
        uint8_t *next[2] = {calloc((size_t)w * h, 4), calloc((size_t)w * h, 4)};
        if (!next[0] || !next[1]) {
            free(next[0]);
            free(next[1]);
            pthread_mutex_unlock(&lock);
            return KRUN_ERROR_DISPLAY_BACKEND_OUT_OF_BUFFERS;
        }
        for (int i = 0; i < 2; i++) {
            free(bufs[i]);
            bufs[i] = next[i];
        }
        allocated = have_frame = false;
    }
    width = w;
    height = h;
    format = fmt;
    pthread_mutex_unlock(&lock);
    say("configure_scanout: scanout %ux%u format %u", w, h, fmt);
    return 0;
}

static KrunResult disp_disable(void *data, uint32_t id, KrunError *err)
{
    (void)data;
    (void)err;
    if (id != 0)
        return KRUN_ERROR_DISPLAY_BACKEND_INVALID_SCANOUT_ID;
    pthread_mutex_lock(&lock);
    for (int i = 0; i < 2; i++) {
        free(bufs[i]);
        bufs[i] = NULL;
    }
    width = height = 0;
    allocated = have_frame = false;
    pthread_mutex_unlock(&lock);
    say("disable_scanout %u", id);
    return 0;
}

static KrunResult disp_alloc(void *data, uint32_t id, uint32_t *frame, KrunError *err)
{
    (void)data;
    (void)err;
    if (id != 0 || !width)
        return KRUN_ERROR_DISPLAY_BACKEND_INVALID_SCANOUT_ID;
    if (allocated)
        return KRUN_ERROR_DISPLAY_BACKEND_OUT_OF_BUFFERS;
    allocated = true;
    *frame = 0;
    return 0;
}

static KrunResult disp_buffer(void *data, uint32_t frame, KrunBytesMut *buffer, KrunError *err)
{
    (void)data;
    (void)err;
    if (frame != 0 || !allocated)
        return KRUN_ERROR_DISPLAY_BACKEND_INVALID_PARAM;
    *buffer = (KrunBytesMut){.data = bufs[!front], .len = (size_t)width * height * 4};
    return 0;
}

static void disp_release(void *data, uint32_t frame)
{
    (void)data;
    if (frame == 0)
        allocated = false;
}

static KrunResult disp_present(void *data, uint32_t id, uint32_t frame, const KrunRect *damage,
                               KrunError *err)
{
    (void)damage;
    (void)err;
    if (frame != 0 || !allocated)
        return KRUN_ERROR_DISPLAY_BACKEND_INVALID_PARAM;
    disp_release(data, frame);
    if (id != 0)
        return KRUN_ERROR_DISPLAY_BACKEND_INVALID_SCANOUT_ID;
    pthread_mutex_lock(&lock);
    front = !front;
    have_frame = true;
    presents++;
    pthread_mutex_unlock(&lock);
    return 0;
}

static KrunDisplayContext disp_create(void *data, KrunError *err)
{
    (void)err;
    static const KrunDisplayContextVtable context = KRUN_VTABLE(KrunDisplayContextVtable,
        .display_info = disp_info,
        .configure_scanout_frame = disp_configure,
        .disable_scanout = disp_disable,
        .alloc_frame = disp_alloc,
        .frame_buffer = disp_buffer,
        .present_frame = disp_present,
        .release_frame = disp_release,
    );
    return required(krun_vtable_handle_new(KRUN_DISPLAY_CONTEXT_TYPE_TAG, &context, data),
                    "create display context");
}

static uint32_t disp_max_displays(void *data)
{
    (void)data;
    return 1;
}

static uint64_t disp_features(void *data)
{
    (void)data;
    return KRUN_DISPLAY_FEATURES_BASIC_FRAMEBUFFER;
}

static const KrunDisplayBackendVtable display_backend = KRUN_VTABLE(KrunDisplayBackendVtable,
    .max_displays = disp_max_displays,
    .features = disp_features,
    .create_context = disp_create,
);

// Byte offsets of R, G, B in a pixel; virtio-gpu format names give the memory byte order.
static int rgb_offsets(uint32_t fmt, int off[3])
{
    switch (fmt) {
    case KRUN_RESOURCE_FORMAT_B_G_R_A:
    case KRUN_RESOURCE_FORMAT_B_G_R_X:
        off[0] = 2, off[1] = 1, off[2] = 0;
        return 0;
    case KRUN_RESOURCE_FORMAT_A_R_G_B:
    case KRUN_RESOURCE_FORMAT_X_R_G_B:
        off[0] = 1, off[1] = 2, off[2] = 3;
        return 0;
    case KRUN_RESOURCE_FORMAT_R_G_B_A:
    case KRUN_RESOURCE_FORMAT_R_G_B_X:
        off[0] = 0, off[1] = 1, off[2] = 2;
        return 0;
    case KRUN_RESOURCE_FORMAT_X_B_G_R:
    case KRUN_RESOURCE_FORMAT_A_B_G_R:
        off[0] = 3, off[1] = 2, off[2] = 1;
        return 0;
    }
    return -1;
}

static void dump(const char *path)
{
    pthread_mutex_lock(&lock);
    uint32_t w = width, h = height;
    int off[3];
    if (!have_frame || rgb_offsets(format, off) < 0) {
        pthread_mutex_unlock(&lock);
        say("dump %s: no frame (format %u)", path, format);
        return;
    }
    uint8_t *rgbx = malloc((size_t)w * h * 4);
    const uint8_t *src = bufs[front];
    for (size_t i = 0; i < (size_t)w * h; i++) {
        rgbx[i * 4 + 0] = src[i * 4 + off[0]];
        rgbx[i * 4 + 1] = src[i * 4 + off[1]];
        rgbx[i * 4 + 2] = src[i * 4 + off[2]];
        rgbx[i * 4 + 3] = 0xff;
    }
    unsigned long n = presents;
    pthread_mutex_unlock(&lock);

    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef cg = CGBitmapContextCreate(rgbx, w, h, 8, (size_t)w * 4, cs,
                                            (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
    CGImageRef img = CGBitmapContextCreateImage(cg);
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)path,
                                                           (CFIndex)strlen(path), false);
    CGImageDestinationRef dst = CGImageDestinationCreateWithURL(url, CFSTR("public.png"), 1, NULL);
    int ok = dst != NULL;
    if (dst) {
        CGImageDestinationAddImage(dst, img, NULL);
        ok = CGImageDestinationFinalize(dst);
        CFRelease(dst);
    }
    CFRelease(url);
    CGImageRelease(img);
    CGContextRelease(cg);
    CGColorSpaceRelease(cs);
    free(rgbx);
    say("dump %s: %ux%u frame #%lu%s", path, w, h, n, ok ? "" : " FAILED");
}

// --- control FIFO
static void *control_thread(void *arg)
{
    const char *fifo = arg;
    // O_RDWR: never sees EOF when a writer closes.
    FILE *f = fopen(fifo, "r+");
    if (!f) {
        say("cannot open %s: %s", fifo, strerror(errno));
        return NULL;
    }
    char line[4096];
    while (fgets(line, sizeof(line), f)) {
        unsigned w, h, wmm, hmm;
        char path[4000];
        if (sscanf(line, "resize %u %u %u %u", &w, &h, &wmm, &hmm) == 4) {
            int32_t r = krun_display_resize(0, w, h, (uint16_t)wmm, (uint16_t)hmm);
            say("krun_display_resize(%ux%u, %ux%u mm) = %d", w, h, wmm, hmm, r);
        } else if (sscanf(line, "dump %3999s", path) == 1) {
            dump(path);
        } else {
            say("unknown command: %s", line);
        }
    }
    return NULL;
}

// --- hvc0: a pty whose master is copied to the console log
static void *console_thread(void *arg)
{
    int *fds = arg;
    char buf[4096];
    ssize_t n;
    while ((n = read(fds[0], buf, sizeof(buf))) > 0)
        if (write(fds[1], buf, (size_t)n) != n)
            break;
    return NULL;
}

static void usage(void)
{
    fprintf(stderr,
            "usage: resize --kernel IMAGE --initrd CPIO --disk PATH[:ro]... --net SOCK\n"
            "              --console LOG --control FIFO [--cmdline STR] [--size WxH] [--mm WxH]\n"
            "              [--cpus N] [--mem MiB] [--shm-mib MiB]\n");
    exit(2);
}

int main(int argc, char **argv)
{
    start_time = now();
    const char *kernel = NULL, *initrd = NULL, *net = NULL, *console = NULL, *control = NULL;
    const char *cmdline = "console=hvc0 loglevel=4 rootwait";
    const char *disks[8];
    int ndisks = 0;
    unsigned w = 1280, h = 800, wmm = 339, hmm = 212, cpus = 8, mem = 16384, shm = 8192;
    for (int i = 1; i < argc; i++) {
        const char *a = argv[i], *v = i + 1 < argc ? argv[i + 1] : NULL;
        if (!v)
            usage();
        i++;
        if (!strcmp(a, "--kernel"))
            kernel = v;
        else if (!strcmp(a, "--initrd"))
            initrd = v;
        else if (!strcmp(a, "--cmdline"))
            cmdline = v;
        else if (!strcmp(a, "--disk") && ndisks < 8)
            disks[ndisks++] = v;
        else if (!strcmp(a, "--net"))
            net = v;
        else if (!strcmp(a, "--console"))
            console = v;
        else if (!strcmp(a, "--control"))
            control = v;
        else if (!strcmp(a, "--size") && sscanf(v, "%ux%u", &w, &h) == 2)
            ;
        else if (!strcmp(a, "--mm") && sscanf(v, "%ux%u", &wmm, &hmm) == 2)
            ;
        else if (!strcmp(a, "--cpus"))
            cpus = (unsigned)atoi(v);
        else if (!strcmp(a, "--mem"))
            mem = (unsigned)atoi(v);
        else if (!strcmp(a, "--shm-mib"))
            shm = (unsigned)atoi(v);
        else
            usage();
    }
    if (!kernel || !initrd || !ndisks || !net || !console || !control)
        usage();

    KRUN(krun_init_log(-1, KRUN_LOG_LEVEL_WARN, KRUN_LOG_STYLE_AUTO, 0, NULL));
    KrunVmmBuilder builder = required(krun_vmm_builder_new(), "create VMM builder");
    KRUN(krun_vmm_builder_vcpus(builder, (uint8_t)cpus, NULL));
    KRUN(krun_vmm_builder_ram_mib(builder, mem, NULL));
    KrunMmioDeviceManager devices = required(krun_mmio_device_manager_new(), "create MMIO manager");
    KrunConsoleBuilder con = required(krun_console_device_builder(), "create console builder");
    int master, slave;
    if (openpty(&master, &slave, NULL, NULL, NULL) < 0)
        die("openpty", -errno);
    static int console_fds[2];
    console_fds[0] = master;
    console_fds[1] = open(console, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (console_fds[1] < 0)
        die("open console log", -errno);
    pthread_t t;
    pthread_create(&t, NULL, console_thread, console_fds);
    KRUN(krun_console_builder_add_tty_port(con, KRUN_STR(""), slave, NULL));
    // The guest's progress agent writes boot progress here; nothing reads it but the sink.
    int progress_in[2];
    if (pipe(progress_in) < 0)
        die("pipe", -errno);
    int progress_out = open("/dev/null", O_WRONLY);
    if (progress_out < 0)
        die("open progress sink", -errno);
    KRUN(krun_console_builder_add_inout_port(con, KRUN_STR("fx.progress"), progress_in[0],
                                             progress_out, NULL, NULL));
    krun_mmio_device_manager_add(devices, required(krun_console_builder_build(con, NULL), "build console"));

    KrunPayload payload = required(krun_payload_load_external(KRUN_PATH(kernel), KRUN_KERNEL_FORMAT_RAW,
                                  KRUN_PATH(initrd), KRUN_STR(cmdline), NULL), "load kernel payload");
    krun_vmm_builder_payload(builder, payload);
    for (int i = 0; i < ndisks; i++) {
        char path[4096], id[4] = {'v', 'd', (char)('a' + i), 0};
        snprintf(path, sizeof(path), "%s", disks[i]);
        size_t len = strlen(path);
        bool ro = len > 3 && !strcmp(path + len - 3, ":ro");
        if (ro)
            path[len - 3] = 0;
        KrunBlockDevice disk = required(krun_block_device_new(KRUN_STR(id), KRUN_PATH(path),
                                        KRUN_DISK_FORMAT_RAW, NULL), "create block device");
        krun_block_device_set_read_only(disk, ro);
        krun_mmio_device_manager_add(devices, disk);
    }

    boot_width = w;
    boot_height = h;
    boot_width_mm = (uint16_t)wmm;
    boot_height_mm = (uint16_t)hmm;
    KrunGpuDevice gpu = required(krun_gpu_device_new(KRUN_GPU_CAPSET_VENUS, NULL), "create GPU");
    krun_gpu_device_set_shm_size(gpu, (uint64_t)shm << 20);
    krun_gpu_device_set_display_backend(gpu, required(krun_vtable_handle_new(
        KRUN_DISPLAY_BACKEND_TYPE_TAG, &display_backend, NULL), "create display backend"));
    krun_mmio_device_manager_add(devices, gpu);

    uint8_t mac[6] = {0x5a, 0x94, 0xef, 0xe4, 0x0c, 0xee}; // gvproxy's static lease
    // Virtio-net checksum and TSO4/UFO offload bits used by gvproxy.
    const uint32_t features = (1u << 0) | (1u << 1) | (1u << 7) | (1u << 10) | (1u << 11) | (1u << 14);
    KrunNetDevice nic = required(krun_net_device_new_unixgram_path(KRUN_STR("net0"), KRUN_PATH(net), mac,
                                  features, KRUN_NET_FLAGS_VFKIT, NULL), "create network device");
    krun_mmio_device_manager_add(devices, nic);
    krun_vmm_builder_devices(builder, devices);
    KrunVmm vm = required(krun_vmm_builder_build(builder, NULL), "build VMM");

    pthread_create(&t, NULL, control_thread, (void *)control);
    say("booting: display %ux%u, %ux%u mm", w, h, wmm, hmm);
    KRUN(krun_vmm_run_and_exit(vm, NULL));
    die("krun_vmm_run_and_exit returned", 0);
}
