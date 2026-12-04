/* Verify that a D3D12 fence reports completion immediately after its event wakes.
 * Build with x86_64-w64-mingw32-clang neptune-d3d12.c -ld3d12 -o neptune-d3d12.exe.
 * Run under the D3DMetal Proton tool or pass the executable to run-d3dmetal-vm.sh.
 */
#define COBJMACROS
#include <windows.h>
#include <initguid.h>
#include <d3d12.h>
#include <inttypes.h>
#include <stdio.h>

int main(void)
{
    if (!freopen("d3d12-windowless.log", "w", stdout)) {
        perror("d3d12-windowless.log");
        return 1;
    }
    ID3D12Device *device = NULL;
    ID3D12CommandQueue *queue = NULL;
    ID3D12Fence *fence = NULL;
    HANDLE event = NULL;
    int status = 1;
    const char *operation = "D3D12CreateDevice";
    HRESULT hr = D3D12CreateDevice(NULL, D3D_FEATURE_LEVEL_12_0,
                                   &IID_ID3D12Device, (void **)&device);
    if (FAILED(hr))
        goto done;
    puts("D3D12 device created");
    fflush(stdout);

    D3D12_COMMAND_QUEUE_DESC desc = { .Type = D3D12_COMMAND_LIST_TYPE_DIRECT };
    operation = "CreateCommandQueue";
    hr = ID3D12Device_CreateCommandQueue(device, &desc, &IID_ID3D12CommandQueue,
                                         (void **)&queue);
    if (FAILED(hr))
        goto done;

    operation = "CreateFence";
    hr = ID3D12Device_CreateFence(device, 0, D3D12_FENCE_FLAG_NONE,
                                 &IID_ID3D12Fence, (void **)&fence);
    if (FAILED(hr))
        goto done;

    operation = "CreateEvent";
    event = CreateEventW(NULL, FALSE, FALSE, NULL);
    if (!event) {
        hr = HRESULT_FROM_WIN32(GetLastError());
        goto done;
    }

    const UINT64 signals = 512;
    unsigned stale_reads = 0;
    for (UINT64 value = 1; value <= signals; value++) {
        operation = "SetEventOnCompletion";
        hr = ID3D12Fence_SetEventOnCompletion(fence, value, event);
        if (FAILED(hr))
            goto done;

        operation = "Queue signal";
        hr = ID3D12CommandQueue_Signal(queue, fence, value);
        if (FAILED(hr))
            goto done;

        DWORD wait = WaitForSingleObject(event, 10000);
        if (wait != WAIT_OBJECT_0) {
            printf("Fence %" PRIu64 " wait returned %#lx\n", value, (unsigned long)wait);
            goto done;
        }

        UINT64 completed = ID3D12Fence_GetCompletedValue(fence);
        if (completed == UINT64_MAX) {
            puts("Device removed while reading the fence");
            goto done;
        }
        if (completed < value && ++stale_reads == 1)
            printf("Fence woke at %" PRIu64 " with completed value %" PRIu64 "\n",
                   value, completed);
    }
    printf("Fence feedback: %u stale reads after %" PRIu64 " event wakes\n",
           stale_reads, signals);
    if (stale_reads) {
        status = 2;
        goto done;
    }
    puts("D3D12 queue fence signalled");
    status = 0;

done:
    if (FAILED(hr))
        printf("%s failed with HRESULT %#lx\n", operation, (unsigned long)hr);
    if (event)
        CloseHandle(event);
    if (fence)
        ID3D12Fence_Release(fence);
    if (queue)
        ID3D12CommandQueue_Release(queue);
    if (device)
        ID3D12Device_Release(device);
    return status;
}
