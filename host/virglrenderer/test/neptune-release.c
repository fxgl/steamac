/* From work/build/host-virglrenderer after host/virglrenderer/build.sh --neptune:
 * clang -arch x86_64 -Iworker-x86 -Iworker-x86/src -include worker-x86/config.h \
 *   -Isrc/src -Isrc/src/neptune -Isrc/src/mesa -Isrc/src/mesa/compat \
 *   ../../../host/virglrenderer/test/neptune-release.c worker-x86/src/libvirglrenderer.a \
 *   worker-x86/src/libvirgl.a worker-x86/src/mesa/libmesa.a -o neptune-release
 * ./neptune-release
 */
#include "npt_context.h"
#include <stdio.h>
#include <stdlib.h>

static thrd_t ring;
static mtx_t gate;

static void *create(struct npt_async_create *job)
{
    (void)job;
    if (thrd_equal(thrd_current(), ring)) {
        fputs("Release ran a pipeline job on the ring\n", stderr);
        exit(1);
    }
    mtx_lock(&gate);
    mtx_unlock(&gate);
    return NULL;
}

static void destroy(struct npt_async_create *job)
{
    (void)job;
}

int main(void)
{
    struct npt_context *ctx = npt_context_create(1, NULL, 0, NULL);
    if (!ctx || mtx_init(&gate, mtx_plain) != thrd_success)
        return 1;

    /* Hold every worker so the last job must still be queued at Release. */
    ring = thrd_current();
    mtx_lock(&gate);
    struct npt_async_create replacement = {
        .type = NPT_OBJECT_TYPE_ID3D12PIPELINESTATE,
        .run = create,
        .destroy = destroy,
    };
    struct npt_async_create jobs[NPT_ASYNC_CREATE_THREADS + 1];
    for (unsigned i = 0; i < NPT_ASYNC_CREATE_THREADS + 1; ++i) {
        replacement.guest_id = i + 1;
        jobs[i] = replacement;
        if (!npt_context_create_async(ctx, &jobs[i]))
            return 1;
    }
    npt_context_release_object(ctx, replacement.guest_id);
    bool reused = npt_context_create_async(ctx, &replacement);
    mtx_unlock(&gate);
    npt_context_destroy(ctx);
    mtx_destroy(&gate);
    if (!reused)
        fputs("Release kept the pending pipeline's ID\n", stderr);
    return !reused;
}
