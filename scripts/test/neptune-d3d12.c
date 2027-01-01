/* Verify D3D12 replies, concurrent root signatures and fence feedback across Neptune.
 * Build with x86_64-w64-mingw32-clang neptune-d3d12.c -ld3d12 -o neptune-d3d12.exe.
 * Run without arguments for the standalone D3D12 client, with --unified for the
 * extended payload, or pass the executable to run-d3dmetal-vm.sh.
 */
#define COBJMACROS
#include <windows.h>
#include <initguid.h>
#include <d3d12.h>
#include <inttypes.h>
#include <stdio.h>
#include <string.h>

/* Queue an earlier value, then let the CPU complete a higher one first. */
static BOOL check_mixed_signals(ID3D12Device *device, ID3D12CommandQueue *queue,
                                ID3D12Fence *marker, HANDLE event)
{
    ID3D12Fence *fence = NULL, *gate = NULL;
    if (FAILED(ID3D12Device_CreateFence(device, 0, D3D12_FENCE_FLAG_NONE,
                                        &IID_ID3D12Fence, (void **)&fence)))
        return FALSE;
    if (FAILED(ID3D12Device_CreateFence(device, 0, D3D12_FENCE_FLAG_NONE,
                                        &IID_ID3D12Fence, (void **)&gate))) {
        ID3D12Fence_Release(fence);
        return FALSE;
    }

    /* Only the target fence should have two producers. */
    UINT64 next = ID3D12Fence_GetCompletedValue(marker) + 1;
    BOOL queued = SUCCEEDED(ID3D12CommandQueue_Wait(queue, gate, 1)) &&
                  SUCCEEDED(ID3D12CommandQueue_Signal(queue, fence, 1)) &&
                  SUCCEEDED(ID3D12CommandQueue_Signal(queue, marker, next)) &&
                  SUCCEEDED(ID3D12Fence_Signal(fence, 2)) &&
                  ID3D12Fence_GetCompletedValue(fence) == 2;

    /* Give the feedback poller time to publish 2 while the queue is blocked. */
    Sleep(12);

    /* Always unblock the queue, even if an earlier check failed. */
    HRESULT unblock = ID3D12Fence_Signal(gate, 1);
    BOOL ok = SUCCEEDED(unblock) && queued &&
              SUCCEEDED(ID3D12Fence_SetEventOnCompletion(marker, next, event)) &&
              WaitForSingleObject(event, 10000) == WAIT_OBJECT_0 &&
              ID3D12Fence_GetCompletedValue(marker) == next &&
              ID3D12Fence_GetCompletedValue(fence) == 1;
    ID3D12Fence_Release(gate);
    ID3D12Fence_Release(fence);
    return ok;
}

static DWORD WINAPI serialize_root_signature(void *start)
{
    if (WaitForSingleObject(start, 10000) != WAIT_OBJECT_0)
        return E_FAIL;
    const D3D12_VERSIONED_ROOT_SIGNATURE_DESC desc = { .Version = D3D_ROOT_SIGNATURE_VERSION_1_1 };
    ID3DBlob *blob = NULL;
    HRESULT hr = D3D12SerializeVersionedRootSignature(&desc, &blob, NULL);
    if (SUCCEEDED(hr) && (!blob || !ID3D10Blob_GetBufferSize(blob) || !ID3D10Blob_GetBufferPointer(blob)))
        hr = E_FAIL;
    if (blob)
        ID3D10Blob_Release(blob);
    return hr;
}

static BOOL check_root_signatures(void)
{
    /* One ring heartbeat must not count as three misses for four waiters. */
    HANDLE threads[4];
    HANDLE start = CreateEventW(NULL, TRUE, FALSE, NULL);
    if (!start)
        return FALSE;
    unsigned count = 0;
    for (; count < ARRAYSIZE(threads); ++count) {
        threads[count] = CreateThread(NULL, 0, serialize_root_signature, start, 0, NULL);
        if (!threads[count])
            break;
    }
    BOOL ok = SetEvent(start) && count == ARRAYSIZE(threads);
    for (unsigned i = 0; i < count; ++i) {
        DWORD result = E_FAIL;
        if (WaitForSingleObject(threads[i], INFINITE) != WAIT_OBJECT_0 ||
            !GetExitCodeThread(threads[i], &result) || FAILED(result)) {
            printf("Root signature worker %u failed with %#lx\n", i, result);
            ok = FALSE;
        }
        CloseHandle(threads[i]);
    }
    CloseHandle(start);
    return ok;
}

struct footprint_job {
    ID3D12Device *device;
    D3D12_RESOURCE_DESC texture;
    HANDLE start;
};

static DWORD WINAPI query_footprints(void *arg)
{
    struct footprint_job *job = arg;
    if (WaitForSingleObject(job->start, 10000) != WAIT_OBJECT_0)
        return 1;

    /* Distinct widths expose a reply delivered to the wrong caller. Alternate
     * complete and partial outputs while the shared reply pool wraps. */
    D3D12_RESOURCE_DESC texture = job->texture;
    for (unsigned i = 0; i < 1024; ++i) {
        UINT width = (UINT)job->texture.Width + 2 * (i % 32);
        texture.Width = width;
        D3D12_PLACED_SUBRESOURCE_FOOTPRINT layouts[2] = {0};
        UINT rows[2] = {0};
        UINT64 sizes[2] = {0}, full = 0, total = 0;
        ID3D12Device_GetCopyableFootprints(job->device, &texture, 0, 2, 0,
                                          layouts, rows, sizes, &full);
        ID3D12Device_GetCopyableFootprints(job->device, &texture, 0, 2, 0,
                                          NULL, NULL, NULL, &total);
        if (!full || full == UINT64_MAX || total != full ||
            layouts[0].Footprint.Width != width || layouts[1].Footprint.Width != width / 2 ||
            rows[0] != 64 || rows[1] != 32 || sizes[0] != 4 * width || sizes[1] != 2 * width)
            return 2;

        sizes[0] = sizes[1] = 0;
        ID3D12Device_GetCopyableFootprints(job->device, &texture, 0, 2, 0,
                                          NULL, NULL, sizes, NULL);
        if (sizes[0] != 4 * width || sizes[1] != 2 * width)
            return 3;
    }
    return 0;
}

static BOOL check_footprints(ID3D12Device *device, const D3D12_RESOURCE_DESC *texture)
{
    enum { workers = 4 };
    struct footprint_job jobs[workers];
    HANDLE threads[workers];
    HANDLE start = CreateEventW(NULL, TRUE, FALSE, NULL);
    if (!start) {
        printf("CreateEvent for footprint workers failed: %lu\n", GetLastError());
        return FALSE;
    }

    unsigned count = 0;
    for (; count < workers; ++count) {
        jobs[count] = (struct footprint_job){ device, *texture, start };
        jobs[count].texture.Width += 64 * count;
        threads[count] = CreateThread(NULL, 0, query_footprints, &jobs[count], 0, NULL);
        if (!threads[count]) {
            printf("CreateThread for footprint worker %u failed: %lu\n", count, GetLastError());
            break;
        }
    }
    BOOL ok = SetEvent(start);
    if (!ok)
        printf("Starting footprint workers failed: %lu\n", GetLastError());
    for (unsigned i = 0; i < count; ++i) {
        DWORD result = 0;
        if (WaitForSingleObject(threads[i], INFINITE) != WAIT_OBJECT_0) {
            printf("Failed to join footprint worker %u: %lu\n", i, GetLastError());
            fflush(stdout);
            ExitProcess(1); /* Other workers may still reference jobs on our stack. */
        }
        if (!GetExitCodeThread(threads[i], &result) || result) {
            printf("Footprint worker %u failed at check %lu\n", i, result);
            ok = FALSE;
        }
        CloseHandle(threads[i]);
    }
    CloseHandle(start);
    return ok && count == workers;
}

/* A successful address import must return a usable heap. When the transport
 * cannot import guest memory, callers need a failure to select CreateHeap. */
static BOOL check_heap_import(ID3D12Device *device)
{
    ID3D12Device3 *device3 = NULL;
    HRESULT hr = ID3D12Device_QueryInterface(device, &IID_ID3D12Device3, (void **)&device3);
    if (FAILED(hr) || !device3)
        return FALSE;
    void *base = VirtualAlloc(NULL, 65536, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE);
    if (!base) {
        ID3D12Device3_Release(device3);
        return FALSE;
    }
    ID3D12Heap *heap = NULL;
    hr = ID3D12Device3_OpenExistingHeapFromAddress(device3, base, &IID_ID3D12Heap, (void **)&heap);
    printf("OpenExistingHeapFromAddress: %#lx, heap %s\n", hr, heap ? "present" : "absent");
    if (FAILED(hr) && !heap) {
        D3D12_HEAP_DESC desc = {
            .SizeInBytes = 65536,
            .Properties = { D3D12_HEAP_TYPE_CUSTOM, D3D12_CPU_PAGE_PROPERTY_WRITE_BACK,
                            D3D12_MEMORY_POOL_L0, 1, 1 },
            .Flags = D3D12_HEAP_FLAG_ALLOW_ONLY_BUFFERS,
        };
        hr = ID3D12Device_CreateHeap(device, &desc, &IID_ID3D12Heap, (void **)&heap);
    }
    BOOL ok = SUCCEEDED(hr) && heap && SUCCEEDED(ID3D12Heap_SetName(heap, L"Test heap"));
    if (heap)
        ID3D12Heap_Release(heap);
    VirtualFree(base, 0, MEM_RELEASE);
    ID3D12Device3_Release(device3);
    return ok;
}

/* Map alone can succeed on the guest when a placed buffer failed on the
 * host. Exercise both directions on one imported heap and verify a GPU copy. */
static BOOL check_custom_buffers(ID3D12Device *device, ID3D12CommandQueue *queue,
                                 ID3D12Fence *fence, HANDLE event)
{
    const UINT64 stride = D3D12_DEFAULT_RESOURCE_PLACEMENT_ALIGNMENT;
    D3D12_HEAP_DESC heap_desc = {
        .SizeInBytes = 2 * stride,
        .Properties = { D3D12_HEAP_TYPE_CUSTOM, D3D12_CPU_PAGE_PROPERTY_WRITE_BACK,
                        D3D12_MEMORY_POOL_L0, 1, 1 },
        .Flags = D3D12_HEAP_FLAG_ALLOW_ONLY_BUFFERS,
    };
    D3D12_RESOURCE_DESC desc = {
        .Dimension = D3D12_RESOURCE_DIMENSION_BUFFER, .Width = 4096,
        .Height = 1, .DepthOrArraySize = 1, .MipLevels = 1,
        .SampleDesc = { .Count = 1 }, .Layout = D3D12_TEXTURE_LAYOUT_ROW_MAJOR,
    };
    ID3D12Heap *heap = NULL;
    ID3D12Resource *buffers[2] = {0};
    ID3D12CommandAllocator *allocator = NULL;
    ID3D12GraphicsCommandList *list = NULL;
    BOOL ok = FALSE;
    if (FAILED(ID3D12Device_CreateHeap(device, &heap_desc, &IID_ID3D12Heap, (void **)&heap)) || !heap)
        goto done;
    for (unsigned i = 0; i < 2; i++) {
        desc.Flags = i ? D3D12_RESOURCE_FLAG_DENY_SHADER_RESOURCE : D3D12_RESOURCE_FLAG_NONE;
        D3D12_RESOURCE_STATES state = i ? D3D12_RESOURCE_STATE_COPY_DEST : D3D12_RESOURCE_STATE_GENERIC_READ;
        if (FAILED(ID3D12Device_CreatePlacedResource(device, heap, i * stride, &desc, state, NULL,
                                                     &IID_ID3D12Resource, (void **)&buffers[i])) ||
            !buffers[i] || !ID3D12Resource_GetGPUVirtualAddress(buffers[i]))
            goto done;
        ID3D12Device *owner = NULL;
        HRESULT hr = ID3D12Resource_GetDevice(buffers[i], &IID_ID3D12Device, (void **)&owner);
        if (FAILED(hr) || !owner)
            goto done;
        ID3D12Device_Release(owner);
    }
    if (FAILED(ID3D12Device_CreateCommandAllocator(device, D3D12_COMMAND_LIST_TYPE_DIRECT,
                                                   &IID_ID3D12CommandAllocator, (void **)&allocator)) ||
        FAILED(ID3D12Device_CreateCommandList(device, 0, D3D12_COMMAND_LIST_TYPE_DIRECT, allocator,
                                              NULL, &IID_ID3D12GraphicsCommandList, (void **)&list)))
        goto done;
    UINT *words = NULL;
    if (FAILED(ID3D12Resource_Map(buffers[0], 0, NULL, (void **)&words)) || !words)
        goto done;
    for (unsigned i = 0; i < desc.Width / sizeof(UINT); i++)
        words[i] = 0x12345678u + i * 73u;
    ID3D12Resource_Unmap(buffers[0], 0, NULL);
    ID3D12GraphicsCommandList_CopyBufferRegion(list, buffers[1], 0, buffers[0], 0, desc.Width);
    if (FAILED(ID3D12GraphicsCommandList_Close(list)))
        goto done;
    ID3D12CommandList *commands[] = { (ID3D12CommandList *)list };
    UINT64 value = ID3D12Fence_GetCompletedValue(fence) + 1;
    ID3D12CommandQueue_ExecuteCommandLists(queue, 1, commands);
    if (FAILED(ID3D12CommandQueue_Signal(queue, fence, value)) ||
        FAILED(ID3D12Fence_SetEventOnCompletion(fence, value, event)) ||
        WaitForSingleObject(event, 10000) != WAIT_OBJECT_0)
        ExitProcess(1); /* GPU may still reference the buffers. */
    words = NULL;
    if (FAILED(ID3D12Resource_Map(buffers[1], 0, NULL, (void **)&words)) || !words)
        goto done;
    ok = TRUE;
    for (unsigned i = 0; i < desc.Width / sizeof(UINT); i++)
        if (words[i] != 0x12345678u + i * 73u)
            ok = FALSE;
    ID3D12Resource_Unmap(buffers[1], 0, NULL);
done:
    if (list) ID3D12GraphicsCommandList_Release(list);
    if (allocator) ID3D12CommandAllocator_Release(allocator);
    for (unsigned i = 0; i < 2; i++)
        if (buffers[i]) ID3D12Resource_Release(buffers[i]);
    if (heap) ID3D12Heap_Release(heap);
    return ok;
}

/* A READBACK heap may be 4 MiB aligned. Map before the GPU writes, then
 * verify both submissions through the same pointer without another Map. */
static BOOL check_persistent_readback(ID3D12Device *device, ID3D12CommandQueue *queue,
                                      ID3D12Fence *fence, HANDLE event)
{
    const UINT64 alignment = D3D12_DEFAULT_MSAA_RESOURCE_PLACEMENT_ALIGNMENT;
    D3D12_HEAP_DESC heap_desc = {
        .SizeInBytes = 2 * alignment, .Alignment = alignment,
        .Properties = { .Type = D3D12_HEAP_TYPE_READBACK, .CreationNodeMask = 1, .VisibleNodeMask = 1 }
    };
    D3D12_RESOURCE_DESC desc = {
        .Dimension = D3D12_RESOURCE_DIMENSION_BUFFER, .Width = 256,
        .Height = 1, .DepthOrArraySize = 1, .MipLevels = 1, .SampleDesc = {1, 0},
        .Layout = D3D12_TEXTURE_LAYOUT_ROW_MAJOR
    };
    D3D12_HEAP_PROPERTIES props = { .Type = D3D12_HEAP_TYPE_UPLOAD, .CreationNodeMask = 1, .VisibleNodeMask = 1 };
    ID3D12Heap *heap = NULL;
    ID3D12Resource *upload = NULL, *readback = NULL;
    ID3D12CommandAllocator *allocator = NULL;
    ID3D12GraphicsCommandList *list = NULL;
    D3D12_RANGE empty = {0, 0};
    UINT *src = NULL, *dst = NULL;
    BOOL ok = FALSE;
    if (FAILED(ID3D12Device_CreateHeap(device, &heap_desc, &IID_ID3D12Heap, (void **)&heap)) ||
        FAILED(ID3D12Device_CreatePlacedResource(device, heap, alignment, &desc, D3D12_RESOURCE_STATE_COPY_DEST,
                                                  NULL, &IID_ID3D12Resource, (void **)&readback)) ||
        FAILED(ID3D12Device_CreateCommittedResource(device, &props, 0, &desc, D3D12_RESOURCE_STATE_GENERIC_READ,
                                                     NULL, &IID_ID3D12Resource, (void **)&upload)) ||
        FAILED(ID3D12Device_CreateCommandAllocator(device, D3D12_COMMAND_LIST_TYPE_DIRECT,
                                                    &IID_ID3D12CommandAllocator, (void **)&allocator)) ||
        FAILED(ID3D12Device_CreateCommandList(device, 0, D3D12_COMMAND_LIST_TYPE_DIRECT, allocator, NULL,
                                              &IID_ID3D12GraphicsCommandList, (void **)&list)) ||
        FAILED(ID3D12Resource_Map(upload, 0, &empty, (void **)&src)) || !src ||
        FAILED(ID3D12Resource_Map(readback, 0, NULL, (void **)&dst)) || !dst)
        goto done;
    ID3D12GraphicsCommandList_CopyBufferRegion(list, readback, 0, upload, 0, sizeof(UINT));
    if (FAILED(ID3D12GraphicsCommandList_Close(list)))
        goto done;
    ID3D12CommandList *command = (ID3D12CommandList *)list;
    UINT64 value = ID3D12Fence_GetCompletedValue(fence);
    for (UINT i = 0; i < 2; ++i) {
        UINT expected = 0xabcdef00u + i;
        *src = expected;
        ID3D12CommandQueue_ExecuteCommandLists(queue, 1, &command);
        ++value;
        if (FAILED(ID3D12CommandQueue_Signal(queue, fence, value)) ||
            FAILED(ID3D12Fence_SetEventOnCompletion(fence, value, event)) ||
            WaitForSingleObject(event, 10000) != WAIT_OBJECT_0 ||
            ID3D12Fence_GetCompletedValue(fence) != value || *dst != expected)
            goto done;
    }
    ok = TRUE;
done:
    if (dst) ID3D12Resource_Unmap(readback, 0, &empty);
    if (src) ID3D12Resource_Unmap(upload, 0, NULL);
    if (list) ID3D12GraphicsCommandList_Release(list);
    if (allocator) ID3D12CommandAllocator_Release(allocator);
    if (upload) ID3D12Resource_Release(upload);
    if (readback) ID3D12Resource_Release(readback);
    if (heap) ID3D12Heap_Release(heap);
    return ok;
}

int main(int argc, char **argv)
{
    BOOL unified = argc == 2 && !strcmp(argv[1], "--unified");
    if (argc != 1 && !unified) {
        fputs("Usage: neptune-d3d12.exe [--unified]\n", stderr);
        return 1;
    }
    if (!freopen("d3d12-windowless.log", "w", stdout)) {
        perror("d3d12-windowless.log");
        return 1;
    }
    HMODULE d3d9 = NULL;
    if (unified) {
        HMODULE client = GetModuleHandleA("steamac-gptk.dll");
        if (!client) {
            puts("Expected the shared steamac-gptk.dll client");
            return 1;
        }
        HMODULE api = GetModuleHandleA("d3d12.dll");
        FARPROC create_device = GetProcAddress(client, "D3D12CreateDevice");
        if (!create_device || GetProcAddress(api, MAKEINTRESOURCEA(101)) != create_device) {
            puts("D3D12 ordinal 101 did not resolve to the shared client");
            return 1;
        }
        /* Tekken also loads D3D9. Resolving that entry point must not pull in
         * Vulkan on a D3D12 path. Keep the module loaded through the fence test. */
        d3d9 = LoadLibraryA("d3d9.dll");
        if (!d3d9 || !GetProcAddress(d3d9, "Direct3DCreate9")) {
            puts("Could not resolve Direct3DCreate9");
            return 1;
        }
    }
    ID3D12Device *device = NULL;
    ID3D12Device4 *device4 = NULL;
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
    if (!check_heap_import(device)) {
        puts("D3D12 heap import or fallback failed");
        goto done;
    }
    fflush(stdout);

    const D3D12_RESOURCE_DESC texture = {
        .Dimension = D3D12_RESOURCE_DIMENSION_TEXTURE2D,
        .Width = 64,
        .Height = 64,
        .DepthOrArraySize = 1,
        .MipLevels = 2,
        .Format = DXGI_FORMAT_R8G8B8A8_UNORM,
        .SampleDesc = { .Count = 1 },
    };
    if (!check_footprints(device, &texture))
        goto done;
    puts("D3D12 concurrent copyable footprints passed with optional outputs omitted");
    fflush(stdout);

    operation = "QueryInterface(ID3D12Device4)";
    hr = ID3D12Device_QueryInterface(device, &IID_ID3D12Device4, (void **)&device4);
    if (FAILED(hr))
        goto done;
    /* 510 records leave less than one full reply at the end of the 1 MiB pool
     * after 85 pairs if the guest reserves only the total for the second call. */
    enum { count = 510 };
    D3D12_RESOURCE_DESC textures[count];
    D3D12_RESOURCE_ALLOCATION_INFO1 details[count] = {0};
    for (unsigned i = 0; i < count; ++i)
        textures[i] = texture;
    for (unsigned i = 0; i < 100; ++i) {
        D3D12_RESOURCE_ALLOCATION_INFO full = {0}, total = {0};
        details[count - 1].SizeInBytes = 0;
        device4->lpVtbl->GetResourceAllocationInfo1(device4, &full, 0, count, textures, details);
        device4->lpVtbl->GetResourceAllocationInfo1(device4, &total, 0, count, textures, NULL);
        if (!full.SizeInBytes || full.SizeInBytes == UINT64_MAX || !details[count - 1].SizeInBytes ||
            total.SizeInBytes != full.SizeInBytes || total.Alignment != full.Alignment) {
            printf("Allocation query %u failed: full %" PRIu64 ", size only %" PRIu64 "\n",
                   i, full.SizeInBytes, total.SizeInBytes);
            goto done;
        }
    }
    puts("D3D12 resource allocation passed with optional details omitted");
    fflush(stdout);

    if (!check_root_signatures())
        goto done;
    puts("D3D12 concurrent root signature serialization passed");

    D3D12_FEATURE_DATA_D3D12_OPTIONS options = {0};
    operation = "CheckFeatureSupport";
    hr = ID3D12Device_CheckFeatureSupport(device, D3D12_FEATURE_D3D12_OPTIONS, &options, sizeof(options));
    if (FAILED(hr))
        goto done;
    if (options.TiledResourcesTier != D3D12_TILED_RESOURCES_TIER_NOT_SUPPORTED) {
        D3D12_RESOURCE_DESC desc = texture;
        desc.Width = desc.Height = 512;
        desc.MipLevels = 1;
        desc.Layout = D3D12_TEXTURE_LAYOUT_64KB_UNDEFINED_SWIZZLE;
        ID3D12Resource *resource = NULL;
        operation = "CreateReservedResource";
        hr = ID3D12Device_CreateReservedResource(device, &desc, D3D12_RESOURCE_STATE_COMMON,
                                                  NULL, &IID_ID3D12Resource, (void **)&resource);
        if (FAILED(hr))
            goto done;
        D3D12_TILE_SHAPE full = {0}, shape = {0};
        D3D12_PACKED_MIP_INFO packed = {0};
        UINT tiles = 0, capacity = 2;
        D3D12_SUBRESOURCE_TILING tilings[2] = {0};
        ID3D12Device_GetResourceTiling(device, resource, &tiles, &packed, &full, NULL, 0, NULL);
        ID3D12Device_GetResourceTiling(device, resource, NULL, NULL, &shape, NULL, 0, NULL);
        ID3D12Device_GetResourceTiling(device, resource, NULL, NULL, NULL, &capacity, 0, tilings);
        ID3D12Resource_Release(resource);
        if (!full.WidthInTexels || shape.WidthInTexels != full.WidthInTexels ||
            shape.HeightInTexels != full.HeightInTexels || shape.DepthInTexels != full.DepthInTexels ||
            capacity != 1 || !tiles || tilings[0].WidthInTiles * tilings[0].HeightInTiles != tiles) {
            printf("Tile query failed: %ux%u vs %ux%u, %u subresources, %u tiles\n",
                   full.WidthInTexels, full.HeightInTexels, shape.WidthInTexels, shape.HeightInTexels,
                   capacity, tiles);
            goto done;
        }
        puts("D3D12 tiling passed with preceding outputs omitted");
    }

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

        if (value == 1) {
            /* Keep the event alive but close the handle that Neptune received.
             * The notification must reach the same object even if Wine recycles the handle. */
            HANDLE observer;
            operation = "DuplicateHandle";
            if (!DuplicateHandle(GetCurrentProcess(), event, GetCurrentProcess(), &observer,
                                 0, FALSE, DUPLICATE_SAME_ACCESS)) {
                hr = HRESULT_FROM_WIN32(GetLastError());
                goto done;
            }
            CloseHandle(event);
            event = observer;
        }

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
    if (GetModuleHandleA("vulkan_dzn.dll") || GetModuleHandleA("vulkan-1.dll")) {
        puts("Unexpected Vulkan driver in direct D3D12 probe");
        goto done;
    }
    if (!check_mixed_signals(device, queue, fence, event)) {
        puts("Mixed CPU and queue signals returned the wrong fence value");
        goto done;
    }
    if (!check_custom_buffers(device, queue, fence, event)) {
        puts("D3D12 custom heap buffer copy failed");
        goto done;
    }
    puts("D3D12 queue fence signalled");
    if (!check_persistent_readback(device, queue, fence, event)) {
        puts("Persistent readback on a 4 MiB aligned heap failed");
        goto done;
    }
    puts("Persistent readback on a 4 MiB aligned heap passed");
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
    if (device4)
        ID3D12Device4_Release(device4);
    if (device)
        ID3D12Device_Release(device);
    if (d3d9)
        FreeLibrary(d3d9);
    return status;
}
