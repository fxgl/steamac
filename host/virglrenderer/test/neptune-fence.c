/* Run in work/build/host-virglrenderer after host/virglrenderer/build.sh --neptune.
 * clang -arch x86_64 -Iworker-x86 -Iworker-x86/src -include worker-x86/config.h \
 *   -Isrc/src -Isrc/src/neptune -Isrc/src/mesa -Isrc/src/mesa/compat \
 *   ../../../host/virglrenderer/test/neptune-fence.c worker-x86/src/libvirglrenderer.a \
 *   worker-x86/src/libvirgl.a worker-x86/src/mesa/libmesa.a -o neptune-fence
 * ./neptune-fence
 */
#include "npt_context.h"
#include "virgl_context.h"
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

#define CHECK(condition) do { \
    if (!(condition)) { \
        fprintf(stderr, "Fence check failed at line %d: %s\n", __LINE__, #condition); \
        exit(1); \
    } \
} while (0)

static const uint64_t fence_id = 0x100000001ull;
static struct npt_context *ctx;
static UINT64 value, recheck;
static unsigned reads;
static bool detach;

static HRESULT NPT_STDMETHODCALLTYPE query(void *self, const GUID *iid, void **out)
{
    (void)self;
    (void)iid;
    (void)out;
    return NPT_E_NOINTERFACE;
}

static uint32_t NPT_STDMETHODCALLTYPE release(void *self)
{
    (void)self;
    return 0;
}

static UINT64 NPT_STDMETHODCALLTYPE completed(void *self)
{
    (void)self;
    if (++reads == 1)
        return value;
    if (detach) {
        /* The control thread may detach this mapping before the poller stores the value. */
        CHECK(npt_context_get_resource(ctx, 1)->pin_count);
        npt_context_destroy_resource(ctx, 1);
    }
    return recheck;
}

static void readback(UINT64 first, UINT64 second)
{
    struct npt_command_header cmd = {
        .cmd_type = NPT_CMD_TYPE(255, NPT_IFACE_ID_ID3D12Fence, NPT_METHOD_ID3D12Fence_GetCompletedValue),
        .cmd_flags = NPT_CMD_FLAG_REPLY,
        .object_id = fence_id,
        .cmd_size = sizeof(cmd),
    };
    struct { struct npt_reply_header header; UINT64 result; } reply = {0};
    struct npt_resource stream = { .size = sizeof(reply), .u.data = (uint8_t *)&reply };
    npt_cs_encoder_set_stream(&ctx->encoder, &stream, 0, sizeof(reply));
    reads = 0;
    value = first;
    recheck = second;
    CHECK(npt_context_submit_cmd(ctx, &cmd, sizeof(cmd)));
    CHECK(!ctx->cs_fatal_error && reply.header.cmd_type == cmd.cmd_type);
    CHECK(reply.result == first);
    npt_cs_encoder_set_stream(&ctx->encoder, NULL, 0, 0);
}

int main(void)
{
    void *vtable[] = {
        [NPT_IUNKNOWN_VTBL_QUERY_INTERFACE] = query,
        [NPT_IUNKNOWN_VTBL_RELEASE] = release,
        [NPT_VTBL_ID3D12Fence_GetCompletedValue] = completed,
    };
    void **fence = vtable;
    struct virgl_context_blob blob;
    ctx = npt_context_create(1, NULL, 0, NULL);
    CHECK(ctx && npt_context_create_resource(ctx, 1, 0, 4096, 0, &blob));
    close(blob.u.fd);
    struct npt_d3d11_fence_feedback_slot *slot = (void *)npt_context_get_resource(ctx, 1)->u.data;
    npt_context_register_object(ctx, fence_id, &fence, NPT_OBJECT_TYPE_ID3D12FENCE);
    npt_feedback_fence_register(ctx, fence_id, 1, 0, NPT_FENCE_FEEDBACK_API_D3D12);
    npt_feedback_fence_mark_signal(ctx, &fence, 42);
    readback(41, 41);
    CHECK(reads == 1);
    CHECK(slot->completed_value == 0 && ctx->feedback.pending_count == 1);
    /* A rewind between the reply and the locked recheck must leave the target pending. */
    readback(42, 0);
    CHECK(slot->completed_value == 0 && ctx->feedback.pending_count == 1);
    readback(42, 42);
    CHECK(slot->completed_value == 42 && ctx->feedback.pending_count == 0);
    readback(42, 42);
    CHECK(reads == 1);
    CHECK(!npt_context_get_resource(ctx, 1)->pin_count);

    npt_feedback_fence_mark_signal(ctx, &fence, 43);
    detach = true;
    readback(43, 43);
    CHECK(!npt_context_get_resource(ctx, 1) && ctx->feedback.pending_count == 0);

    npt_context_release_object(ctx, fence_id);
    npt_context_destroy(ctx);
    return 0;
}
