// virtio-snd harness: boots the steamac guest like the launcher (kernel + initramfs, disks,
// Venus GPU with one headless display, hvc0 + fx.progress console ports, virtio-snd) without
// a network, a window or input devices, and takes commands on a FIFO while the VM runs:
//
//   type TEXT            write TEXT and a newline to the guest console (hvc0)
//   intr                 write Ctrl-C to the guest console
//   device UID|default   krun_snd_control_set_output_device (default = follow the system default)
//   volume GAIN [mute]   krun_snd_control_set_volume
//   buffer MS            krun_snd_control_set_buffer_ms
//   devices              list the CoreAudio output devices (UID, rate, IO buffer)
//
// `audio --list-devices` only lists the output devices. The guest console is copied to
// --console; libkrun logs (and STEAMAC_SND_TRACE / STEAMAC_SND_DUMP output) go to stderr.
// libkrun exits the process when the guest powers off.
#include <CoreAudio/CoreAudio.h>
#include <CoreFoundation/CoreFoundation.h>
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
    fprintf(stderr, "[audio %8.3f] ", now() - start_time);
    vfprintf(stderr, fmt, ap);
    fputc('\n', stderr);
    va_end(ap);
}

static void die(const char *what, long r)
{
    say("%s failed: %ld", what, r);
    exit(1);
}

static KrunStr krun_str(const char *s)
{
    return (KrunStr){s, strlen(s)};
}

static KrunPath krun_path(const char *s)
{
    return (KrunPath){(const uint8_t *)s, strlen(s)};
}

static void krun_fail(const char *what, KrunResult result, KrunError error)
{
    if (error) {
        result = krun_error_result(error);
        krun_error_destroy(error);
    }
    say("%s failed: %s", what, krun_result_name_cstr(result));
    exit(1);
}

#define KRUN(call) do { \
    KrunResult result = (call); \
    if (result != KRUN_RESULT_SUCCESS) \
        krun_fail(#call, result, error); \
} while (0)

#define KRUN_HANDLE(variable, call) do { \
    variable = (call); \
    if (!(variable)) \
        krun_fail(#call, KRUN_RESULT_SUCCESS, error); \
} while (0)

// --- CoreAudio output devices
static bool device_prop(AudioObjectID dev, AudioObjectPropertySelector sel,
                        AudioObjectPropertyScope scope, void *out, UInt32 size)
{
    AudioObjectPropertyAddress a = {sel, scope, kAudioObjectPropertyElementMain};
    return AudioObjectGetPropertyData(dev, &a, 0, NULL, &size, out) == noErr;
}

static void cfstr(CFStringRef s, char *buf, size_t len)
{
    buf[0] = 0;
    if (s) {
        CFStringGetCString(s, buf, (CFIndex)len, kCFStringEncodingUTF8);
        CFRelease(s);
    }
}

static void list_devices(void)
{
    AudioObjectPropertyAddress a = {kAudioHardwarePropertyDevices,
                                    kAudioObjectPropertyScopeGlobal,
                                    kAudioObjectPropertyElementMain};
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &a, 0, NULL, &size) != noErr)
        return;
    AudioObjectID *ids = malloc(size);
    AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, 0, NULL, &size, ids);
    AudioObjectID def = 0;
    device_prop(kAudioObjectSystemObject, kAudioHardwarePropertyDefaultOutputDevice,
                kAudioObjectPropertyScopeGlobal, &def, sizeof(def));
    for (UInt32 i = 0; i < size / sizeof(AudioObjectID); i++) {
        AudioObjectPropertyAddress s = {kAudioDevicePropertyStreams,
                                        kAudioObjectPropertyScopeOutput,
                                        kAudioObjectPropertyElementMain};
        UInt32 ssize = 0;
        if (AudioObjectGetPropertyDataSize(ids[i], &s, 0, NULL, &ssize) != noErr || !ssize)
            continue;
        CFStringRef uid_s = NULL, name_s = NULL;
        char uid[256], name[256];
        device_prop(ids[i], kAudioDevicePropertyDeviceUID, kAudioObjectPropertyScopeGlobal,
                    &uid_s, sizeof(uid_s));
        device_prop(ids[i], kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal, &name_s,
                    sizeof(name_s));
        cfstr(uid_s, uid, sizeof(uid));
        cfstr(name_s, name, sizeof(name));
        Float64 rate = 0;
        UInt32 frames = 0, safety = 0;
        device_prop(ids[i], kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal,
                    &rate, sizeof(rate));
        device_prop(ids[i], kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeOutput,
                    &frames, sizeof(frames));
        device_prop(ids[i], kAudioDevicePropertySafetyOffset, kAudioObjectPropertyScopeOutput,
                    &safety, sizeof(safety));
        say("output device %s'%s' uid=%s rate=%.0f io=%u safety=%u", ids[i] == def ? "*" : "",
            name, uid, rate, frames, safety);
    }
    free(ids);
}

// --- headless display: frames are accepted and dropped
static uint8_t *frame;
static size_t frame_size;
static bool frame_busy;

static void disp_drop(void *instance)
{
    (void)instance;
    free(frame);
    frame = NULL;
    frame_size = 0;
    frame_busy = false;
}

static uint32_t disp_max_displays(void *instance)
{
    (void)instance;
    return 1;
}

static uint64_t disp_features(void *instance)
{
    (void)instance;
    return KRUN_DISPLAY_FEATURES_BASIC_FRAMEBUFFER;
}

static KrunResult disp_info(void *instance, uint32_t id, KrunDisplayInfoWriter info, KrunError *error)
{
    (void)instance;
    (void)error;
    if (id == 0)
        krun_display_info_writer_size(info, 1280, 800);
    krun_display_info_writer_destroy(info);
    return id == 0 ? KRUN_RESULT_SUCCESS : KRUN_ERROR_DISPLAY_BACKEND_INVALID_SCANOUT_ID;
}

static KrunResult disp_configure(void *instance, uint32_t id, uint32_t w, uint32_t h,
                                 uint32_t fmt, KrunError *error)
{
    (void)fmt;
    (void)error;
    if (id != 0)
        return KRUN_ERROR_DISPLAY_BACKEND_INVALID_SCANOUT_ID;
    if (!w || !h || w > SIZE_MAX / h / 4)
        return KRUN_ERROR_DISPLAY_BACKEND_INVALID_PARAM;
    disp_drop(instance);
    frame_size = (size_t)w * h * 4;
    frame = calloc(frame_size, 1);
    return frame ? KRUN_RESULT_SUCCESS : KRUN_ERROR_DISPLAY_BACKEND_OUT_OF_BUFFERS;
}

static KrunResult disp_disable(void *instance, uint32_t id, KrunError *error)
{
    (void)error;
    if (id != 0)
        return KRUN_ERROR_DISPLAY_BACKEND_INVALID_SCANOUT_ID;
    disp_drop(instance);
    return KRUN_RESULT_SUCCESS;
}

static KrunResult disp_alloc(void *instance, uint32_t id, uint32_t *result, KrunError *error)
{
    (void)instance;
    (void)error;
    if (id != 0)
        return KRUN_ERROR_DISPLAY_BACKEND_INVALID_SCANOUT_ID;
    if (!frame || frame_busy)
        return KRUN_ERROR_DISPLAY_BACKEND_OUT_OF_BUFFERS;
    frame_busy = true;
    *result = 1;
    return KRUN_RESULT_SUCCESS;
}

static KrunResult disp_buffer(void *instance, uint32_t id, KrunBytesMut *result, KrunError *error)
{
    (void)instance;
    (void)error;
    if (id != 1 || !frame_busy)
        return KRUN_ERROR_DISPLAY_BACKEND_INVALID_PARAM;
    *result = (KrunBytesMut){frame, frame_size};
    return KRUN_RESULT_SUCCESS;
}

static void disp_release(void *instance, uint32_t id)
{
    (void)instance;
    if (id == 1)
        frame_busy = false;
}

static KrunResult disp_present(void *instance, uint32_t id, uint32_t frame_id,
                                const KrunRect *damage, KrunError *error)
{
    (void)damage;
    (void)error;
    disp_release(instance, frame_id);
    return id == 0 ? KRUN_RESULT_SUCCESS : KRUN_ERROR_DISPLAY_BACKEND_INVALID_SCANOUT_ID;
}

static KrunDisplayContext disp_create(void *instance, KrunError *error)
{
    (void)instance;
    static const KrunDisplayContextVtable context = KRUN_VTABLE(KrunDisplayContextVtable,
        .drop = disp_drop,
        .display_info = disp_info,
        .configure_scanout_frame = disp_configure,
        .disable_scanout = disp_disable,
        .alloc_frame = disp_alloc,
        .frame_buffer = disp_buffer,
        .present_frame = disp_present,
        .release_frame = disp_release,
    );
    KrunDisplayContext result = krun_vtable_handle_new(KRUN_DISPLAY_CONTEXT_TYPE_TAG, &context, NULL);
    if (!result && error)
        *error = krun_error_new(KRUN_ERROR_DISPLAY_BACKEND_UNSPECIFIED_ERROR);
    return result;
}

// --- control FIFO
static KrunSndControl sound;
static int console_master = -1;

static void console_write(const char *s, size_t len)
{
    while (len) {
        ssize_t n = write(console_master, s, len);
        if (n <= 0)
            return;
        s += n;
        len -= (size_t)n;
    }
}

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
        line[strcspn(line, "\n")] = 0;
        char arg1[4000];
        float gain;
        unsigned ms;
        if (!strncmp(line, "type ", 5)) {
            console_write(line + 5, strlen(line + 5));
            console_write("\n", 1);
        } else if (!strcmp(line, "intr")) {
            console_write("\003", 1);
        } else if (sscanf(line, "device %3999s", arg1) == 1) {
            bool def = !strcmp(arg1, "default");
            int32_t r = krun_snd_control_set_output_device(sound, krun_str(def ? "" : arg1));
            say("krun_snd_control_set_output_device(%s) = %d", def ? "default" : arg1, r);
        } else if (sscanf(line, "volume %f", &gain) == 1) {
            bool mute = strstr(line, "mute") != NULL;
            int32_t r = krun_snd_control_set_volume(sound, gain, mute);
            say("krun_snd_control_set_volume(%.2f, %s) = %d", gain, mute ? "mute" : "unmuted", r);
        } else if (sscanf(line, "buffer %u", &ms) == 1) {
            int32_t r = krun_snd_control_set_buffer_ms(sound, ms);
            say("krun_snd_control_set_buffer_ms(%u) = %d", ms, r);
        } else if (!strcmp(line, "devices")) {
            list_devices();
        } else {
            say("unknown command: %s", line);
        }
    }
    return NULL;
}

// --- hvc0: a pty whose master is copied to the console log
static void *console_thread(void *arg)
{
    int out = *(int *)arg;
    char buf[4096];
    ssize_t n;
    while ((n = read(console_master, buf, sizeof(buf))) > 0)
        if (write(out, buf, (size_t)n) != n)
            break;
    return NULL;
}

static void usage(void)
{
    fprintf(stderr,
            "usage: audio --kernel IMAGE --initrd CPIO --disk PATH[:ro]... --console LOG\n"
            "             --control FIFO [--cmdline STR] [--cpus N] [--mem MiB] [--shm-mib MiB]\n"
            "             [--log-level 0-5]\n"
            "       audio --list-devices\n");
    exit(2);
}

int main(int argc, char **argv)
{
    start_time = now();
    if (argc == 2 && !strcmp(argv[1], "--list-devices")) {
        list_devices();
        return 0;
    }
    const char *kernel = NULL, *initrd = NULL, *console = NULL, *control = NULL;
    const char *cmdline = "console=hvc0 loglevel=4 rootwait";
    const char *disks[8];
    int ndisks = 0;
    unsigned cpus = 8, mem = 16384, shm = 8192, level = KRUN_LOG_LEVEL_INFO;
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
        else if (!strcmp(a, "--console"))
            console = v;
        else if (!strcmp(a, "--control"))
            control = v;
        else if (!strcmp(a, "--cpus"))
            cpus = (unsigned)atoi(v);
        else if (!strcmp(a, "--mem"))
            mem = (unsigned)atoi(v);
        else if (!strcmp(a, "--shm-mib"))
            shm = (unsigned)atoi(v);
        else if (!strcmp(a, "--log-level"))
            level = (unsigned)atoi(v);
        else
            usage();
    }
    if (!kernel || !initrd || !ndisks || !console || !control)
        usage();

    KrunError error = NULL;
    KRUN(krun_init_log(-1, level, KRUN_LOG_STYLE_AUTO, 0, &error));
    KrunVmmBuilder builder = krun_vmm_builder_new();
    KrunMmioDeviceManager devices = krun_mmio_device_manager_new();
    KRUN(krun_vmm_builder_vcpus(builder, (uint8_t)cpus, &error));
    KRUN(krun_vmm_builder_ram_mib(builder, mem, &error));

    KrunConsoleBuilder con = krun_console_device_builder();
    int slave;
    if (openpty(&console_master, &slave, NULL, NULL, NULL) < 0)
        die("openpty", -errno);
    static int console_log;
    console_log = open(console, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (console_log < 0)
        die("open console log", -errno);
    pthread_t t;
    pthread_create(&t, NULL, console_thread, &console_log);
    // The VMM borrows the console descriptors until krun_vmm_run_and_exit exits the process.
    KRUN(krun_console_builder_add_tty_port(con, krun_str(""), slave, &error));
    // The guest's progress agent writes boot progress here; nothing reads it but the sink.
    int progress_in[2];
    if (pipe(progress_in) < 0)
        die("pipe", -errno);
    int discard = open("/dev/null", O_WRONLY);
    if (discard < 0)
        die("open /dev/null", -errno);
    KRUN(krun_console_builder_add_inout_port(con, krun_str("fx.progress"), progress_in[0],
                                            discard, NULL, &error));
    KrunConsoleDevice console_device;
    KRUN_HANDLE(console_device, krun_console_builder_build(con, &error));
    krun_mmio_device_manager_add(devices, console_device);

    KrunPayload payload;
    KRUN_HANDLE(payload, krun_payload_load_external(krun_path(kernel), KRUN_KERNEL_FORMAT_RAW,
                                                   krun_path(initrd), krun_str(cmdline), &error));
    krun_vmm_builder_payload(builder, payload);
    for (int i = 0; i < ndisks; i++) {
        char path[4096], id[4] = {'v', 'd', (char)('a' + i), 0};
        snprintf(path, sizeof(path), "%s", disks[i]);
        size_t len = strlen(path);
        bool ro = len > 3 && !strcmp(path + len - 3, ":ro");
        if (ro)
            path[len - 3] = 0;
        KrunBlockDevice disk;
        KRUN_HANDLE(disk, krun_block_device_new(krun_str(id), krun_path(path), KRUN_DISK_FORMAT_RAW, &error));
        krun_block_device_set_read_only(disk, ro);
        krun_mmio_device_manager_add(devices, disk);
    }

    KrunGpuDevice gpu;
    KRUN_HANDLE(gpu, krun_gpu_device_new(KRUN_GPU_CAPSET_VENUS, &error));
    krun_gpu_device_set_shm_size(gpu, (uint64_t)shm << 20);
    static const KrunDisplayBackendVtable display = KRUN_VTABLE(KrunDisplayBackendVtable,
        .max_displays = disp_max_displays,
        .features = disp_features,
        .create_context = disp_create,
    );
    KrunDisplayBackend backend = krun_vtable_handle_new(KRUN_DISPLAY_BACKEND_TYPE_TAG, &display, NULL);
    if (!backend)
        die("create display backend", -ENOMEM);
    krun_gpu_device_set_display_backend(gpu, backend);
    krun_mmio_device_manager_add(devices, gpu);

    KrunSndDevice device = krun_snd_device_new();
    sound = krun_snd_device_control(device);
    krun_mmio_device_manager_add(devices, device);
    krun_vmm_builder_devices(builder, devices);

    list_devices();
    pthread_create(&t, NULL, control_thread, (void *)control);
    say("booting");
    KrunVmm vmm;
    KRUN_HANDLE(vmm, krun_vmm_builder_build(builder, &error));
    KRUN(krun_vmm_run_and_exit(vmm, &error));
    return 0;
}
