// Configure the devices the launcher links against, without creating or starting a VM.
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#include <libkrun.h>
#include <libkrun_steamac_gpu.h>

static bool write_error(void *data, KrunStr message)
{
    (void)data;
    return fwrite(message.data, 1, message.len, stderr) == message.len;
}

static void check(const char *what, bool success, KrunError error)
{
    if (success && !error)
        return;

    fprintf(stderr, "%s failed", what);
    if (error) {
        KrunPushStrVtable vtable = KRUN_VTABLE(KrunPushStrVtable, .push = write_error);
        KrunVtableHandle writer = KRUN_TEMP_OBJ(KRUN_PUSH_STR_TYPE_TAG, &vtable, NULL);
        fputs(": ", stderr);
        krun_error_message(error, &writer);
        krun_error_destroy(error);
    }
    fputc('\n', stderr);
    exit(EXIT_FAILURE);
}

int main(void)
{
    KrunError error = NULL;
    KrunVmmBuilder builder = krun_vmm_builder_new();
    KrunMmioDeviceManager devices = krun_mmio_device_manager_new();
    check("krun_vmm_builder_new", builder != NULL, NULL);
    check("krun_mmio_device_manager_new", devices != NULL, NULL);

    KrunResult result = krun_vmm_builder_vcpus(builder, 4, &error);
    check("krun_vmm_builder_vcpus", result == KRUN_RESULT_SUCCESS, error);
    result = krun_vmm_builder_ram_mib(builder, 4096, &error);
    check("krun_vmm_builder_ram_mib", result == KRUN_RESULT_SUCCESS, error);
    krun_vmm_builder_shutdown_support(builder, true);

    KrunGpuDevice gpu = krun_gpu_device_new(KRUN_GPU_CAPSET_VENUS, &error);
    check("krun_gpu_device_new", gpu != NULL, error);
    krun_gpu_device_set_shm_size(gpu, 1ULL << 33);

    // The GPU and input workers never start, so these backends have no callbacks.
    KrunDisplayBackendVtable display_vtable = KRUN_VTABLE(KrunDisplayBackendVtable);
    KrunDisplayBackend display = krun_vtable_handle_new(KRUN_DISPLAY_BACKEND_TYPE_TAG, &display_vtable, NULL);
    check("display backend handle", display != NULL, NULL);
    krun_gpu_device_set_display_backend(gpu, display);
    krun_mmio_device_manager_add(devices, gpu);

    KrunInputBackendVtable input_vtable = KRUN_VTABLE(KrunInputBackendVtable);
    KrunInputBackend input = krun_vtable_handle_new(KRUN_INPUT_BACKEND_TYPE_TAG, &input_vtable, NULL);
    check("input backend handle", input != NULL, NULL);
    KrunInputDevice input_device = krun_input_device_new(input);
    check("krun_input_device_new", input_device != NULL, NULL);
    krun_mmio_device_manager_add(devices, input_device);

    check("krun_display_resize before VM start",
          krun_display_resize(0, 1600, 1000, 423, 265) == -ENODEV, NULL);
    check("krun_gpu_get_activity before VM start", krun_gpu_get_activity(NULL, NULL) == -ENODEV, NULL);

    KrunBalloonDevice balloon = krun_balloon_device_new(&error);
    check("krun_balloon_device_new", balloon != NULL, error);
    krun_balloon_device_set_free_page_reporting_mode(balloon, KRUN_FREE_PAGE_REPORTING_MODE_REPLACE);
    krun_mmio_device_manager_add(devices, balloon);

    KrunConsoleBuilder con = krun_console_device_builder();
    check("krun_console_device_builder", con != NULL, NULL);
    result = krun_console_builder_add_inout_port(con, KRUN_STR("fx.progress"), -1, 2, NULL, &error);
    check("krun_console_builder_add_inout_port", result == KRUN_RESULT_SUCCESS, error);
    KrunConsoleDevice console = krun_console_builder_build(con, &error);
    check("krun_console_builder_build", console != NULL, error);
    krun_mmio_device_manager_add(devices, console);

    krun_vmm_builder_devices(builder, devices);
    krun_vmm_builder_destroy(builder);

    puts("OK");
    return 0;
}
