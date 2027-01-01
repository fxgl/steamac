/* SPDX-License-Identifier: MIT
 * Build with x86_64-w64-mingw32-clang neptune-pipeline-library.c
 *   -o library.exe -ld3d12 -ld3dcompiler_47
 * Run under Neptune. Compare repeated runs after warming the Metal cache.
 */
#define COBJMACROS
#include <windows.h>
#include <initguid.h>
#include <d3d12.h>
#include <d3dcompiler.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHECK(expr) do { HRESULT hr_ = (expr); if (FAILED(hr_)) { \
    fprintf(stderr, "line %d: %s: %08lx\n", __LINE__, #expr, hr_); \
    exit(1); } } while (0)

static ID3DBlob *compile(const char *src, const char *profile)
{
    ID3DBlob *blob = NULL;
    CHECK(D3DCompile(src, strlen(src), NULL, NULL, NULL, "main", profile,
                     0, 0, &blob, NULL));
    return blob;
}

static D3D12_SHADER_BYTECODE code(ID3DBlob *blob)
{
    return (D3D12_SHADER_BYTECODE){ID3D10Blob_GetBufferPointer(blob),
                                   ID3D10Blob_GetBufferSize(blob)};
}

enum { count = 99 };

static void key(WCHAR *name, int i)
{
    /* Exercise prefixes, a long name and a partial final batch. */
    swprintf(name, 128, i == 16 ? L"pipeline%080d" : L"pipeline%d", i);
}

static void check_load(ID3D12PipelineLibrary *lib, const WCHAR *name,
                       D3D12_GRAPHICS_PIPELINE_STATE_DESC *desc)
{
    ID3D12PipelineState *pso = NULL;
    CHECK(ID3D12PipelineLibrary_LoadGraphicsPipeline(
        lib, name, desc, &IID_ID3D12PipelineState, (void **)&pso));
    if (!pso)
        exit(2);
    ID3D12PipelineState_Release(pso);
}

int main(int argc, char **argv)
{
    if (argc == 2 && !freopen(argv[1], "w", stdout))
        return 5;
    ID3D12Device *device = NULL;
    ID3D12Device1 *dev = NULL;
    ID3D12PipelineLibrary *lib = NULL;
    CHECK(D3D12CreateDevice(NULL, D3D_FEATURE_LEVEL_11_0, &IID_ID3D12Device,
                            (void **)&device));
    CHECK(ID3D12Device_QueryInterface(device, &IID_ID3D12Device1, (void **)&dev));
    CHECK(ID3D12Device1_CreatePipelineLibrary(dev, NULL, 0,
          &IID_ID3D12PipelineLibrary, (void **)&lib));
    D3D12_ROOT_SIGNATURE_DESC root_desc = {0};
    ID3DBlob *signature = NULL;
    CHECK(D3D12SerializeRootSignature(&root_desc, D3D_ROOT_SIGNATURE_VERSION_1,
                                      &signature, NULL));
    ID3D12RootSignature *root = NULL;
    CHECK(ID3D12Device_CreateRootSignature(device, 0, ID3D10Blob_GetBufferPointer(signature),
          ID3D10Blob_GetBufferSize(signature), &IID_ID3D12RootSignature, (void **)&root));
    ID3D10Blob_Release(signature);
    ID3DBlob *vs = compile("float4 main(uint v:SV_VertexID):SV_Position"
                           "{return float4(v,0,0,1);}", "vs_5_0");
    ID3DBlob *ps[count];
    D3D12_GRAPHICS_PIPELINE_STATE_DESC desc[count] = {0};
    for (int i = 0; i < count; ++i) {
        char src[256];
        snprintf(src, sizeof(src), "float4 main(float4 v:SV_Position):SV_Target"
                 "{return float4(v.x*0.%06d,v.y*0.%06d,0,1);}", 421331+i, 421342+i);
        ps[i] = compile(src, "ps_5_0");
        desc[i].pRootSignature = root;
        desc[i].VS = code(vs);
        desc[i].PS = code(ps[i]);
        desc[i].SampleMask = ~0u;
        desc[i].SampleDesc.Count = 1;
        desc[i].NumRenderTargets = 1;
        desc[i].RTVFormats[0] = DXGI_FORMAT_R8G8B8A8_UNORM;
        desc[i].PrimitiveTopologyType = D3D12_PRIMITIVE_TOPOLOGY_TYPE_TRIANGLE;
        desc[i].RasterizerState.FillMode = D3D12_FILL_MODE_SOLID;
        desc[i].RasterizerState.CullMode = D3D12_CULL_MODE_NONE;
        desc[i].RasterizerState.DepthClipEnable = TRUE;
        desc[i].BlendState.RenderTarget[0].RenderTargetWriteMask = 15;
    }

    WCHAR name[128];
    LARGE_INTEGER start, end, freq;
    QueryPerformanceFrequency(&freq);
    QueryPerformanceCounter(&start);
    for (int i = 0; i < count; ++i) {
        key(name, i);
        ID3D12PipelineState *pso = NULL;
        HRESULT hr = ID3D12PipelineLibrary_LoadGraphicsPipeline(
            lib, name, &desc[i], &IID_ID3D12PipelineState, (void **)&pso);
        if (hr != E_INVALIDARG || pso)
            return 3;
        CHECK(ID3D12Device_CreateGraphicsPipelineState(
            device, &desc[i], &IID_ID3D12PipelineState, (void **)&pso));
        CHECK(ID3D12PipelineLibrary_StorePipeline(lib, name, pso));
        ID3D12PipelineState_Release(pso);
        memset(name, 0, sizeof(name));
        if (i == 2) {
            key(name, 1);
            check_load(lib, name, &desc[1]);
        }
    }
    SIZE_T size = ID3D12PipelineLibrary_GetSerializedSize(lib);
    QueryPerformanceCounter(&end);
    void *bytes = malloc(size);
    if (!bytes || !size)
        return 4;
    CHECK(ID3D12PipelineLibrary_Serialize(lib, bytes, size));
    ID3D12PipelineLibrary_Release(lib);
    lib = NULL;
    CHECK(ID3D12Device1_CreatePipelineLibrary(dev, bytes, size,
          &IID_ID3D12PipelineLibrary, (void **)&lib));
    for (int i = 0; i < count; ++i) {
        key(name, i);
        check_load(lib, name, &desc[i]);
        ID3D10Blob_Release(ps[i]);
    }
    printf("%d pipelines verified, %zu bytes, create/store incl. size: %.2f ms\n",
           count, size, 1000.0 * (end.QuadPart-start.QuadPart) / freq.QuadPart);
    ID3D12PipelineLibrary_Release(lib);
    free(bytes);
    ID3D10Blob_Release(vs);
    ID3D12RootSignature_Release(root);
    ID3D12Device1_Release(dev);
    ID3D12Device_Release(device);
    return 0;
}
