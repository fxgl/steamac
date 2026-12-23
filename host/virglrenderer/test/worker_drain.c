// SPDX-License-Identifier: Apache-2.0
// macOS Neptune only. Run in a private empty directory with an absolute argv[0].
// Build with the same include paths as virglrenderer and link its dylib.
#include "virglrenderer.h"
#include "virtgpu_drm.h"
#include <errno.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/event.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define CHECK(test) do { if (!(test)) { fprintf(stderr, "failed at line %d: %s\n", __LINE__, #test); exit(1); } } while (0)

enum { DRAIN_CTX = 22, SECOND_STALLED_CTX, RESPONSIVE_CTX };

static unsigned elapsed_ms(uint64_t start)
{
    return (clock_gettime_nsec_np(CLOCK_MONOTONIC) - start) / 1000000;
}

static int peer(int fd, unsigned ctx_id)
{
    char buf[1024];
    ssize_t n;
    CHECK(read(fd, buf, sizeof(buf)) > 0);
    char tmp[32], ready[32];
    snprintf(tmp, sizeof(tmp), "%u.tmp", ctx_id);
    snprintf(ready, sizeof(ready), "%u.ready", ctx_id);
    FILE *out = fopen(tmp, "wx");
    CHECK(out && fprintf(out, "%d\n", getpid()) > 0 && !fclose(out));
    CHECK(!rename(tmp, ready));
    do {
        n = read(fd, buf, sizeof(buf));
    } while (n > 0 || (n < 0 && errno == EINTR));
    CHECK(n == 0);
    if (ctx_id != RESPONSIVE_CTX && getenv("STALL"))
        sleep(8);
    // Exercise the interval after EOF while the peer is still cleaning up.
    usleep(80000);
    return 0;
}

static int create_worker(int q, unsigned ctx_id, const char *name)
{
    char ready[32];
    snprintf(ready, sizeof(ready), "%u.ready", ctx_id);
    CHECK(access(ready, F_OK) < 0 && errno == ENOENT);
    CHECK(!virgl_renderer_context_create_with_flags(ctx_id, VIRTGPU_DRM_CAPSET_NEPTUNE,
                                                    strlen(name), name));
    for (int i = 0; i < 400 && access(ready, F_OK); ++i)
        usleep(5000);
    int pid;
    FILE *in = fopen(ready, "r");
    CHECK(in && fscanf(in, "%d", &pid) == 1 && pid > 0 && !fclose(in));
    CHECK(!unlink(ready));

    // Observe status without competing with the renderer's waitpid.
    struct kevent change;
    EV_SET(&change, pid, EVFILT_PROC, EV_ADD | EV_ONESHOT, NOTE_EXIT | NOTE_EXITSTATUS, 0, NULL);
    CHECK(!kevent(q, &change, 1, NULL, 0, NULL));
    return pid;
}

static int await_exit(int q, uintptr_t *pid, uint64_t start)
{
    struct kevent ev;
    struct timespec limit = {.tv_sec = 5};
    int count;
    do {
        count = kevent(q, NULL, 0, &ev, 1, &limit);
    } while (count < 0 && errno == EINTR);
    CHECK(count == 1 && (ev.fflags & NOTE_EXITSTATUS));
    *pid = ev.ident;
    int status = (int)ev.data;
    printf("worker %d status %d after %u ms\n", (int)*pid, status, elapsed_ms(start));
    return status;
}

int main(int argc, char **argv)
{
    if (argc >= 5 && !strcmp(argv[1], "--worker-context-fd")) {
        CHECK(!strcmp(argv[3], "--worker-context-id"));
        return peer(atoi(argv[2]), atoi(argv[4]));
    }

    CHECK(argc == 1 && argv[0][0] == '/');
    CHECK(!setenv("RENDER_SERVER_EXEC_PATH", argv[0], 1));
    alarm(12);
    struct virgl_renderer_callbacks cb = {.version = VIRGL_RENDERER_CALLBACKS_VERSION};
    CHECK(!virgl_renderer_init(&cb, VIRGL_RENDERER_NO_VIRGL | VIRGL_RENDERER_NEPTUNE |
                              VIRGL_RENDERER_RENDER_SERVER, &cb));
    int q = kqueue();
    CHECK(q >= 0);
    const int first = create_worker(q, DRAIN_CTX, "drain");
    uintptr_t pid;
    if (getenv("STALL")) {
        const int second = create_worker(q, SECOND_STALLED_CTX, "second");
        const uint64_t start = clock_gettime_nsec_np(CLOCK_MONOTONIC);
        virgl_renderer_context_destroy(DRAIN_CTX);
        virgl_renderer_context_destroy(SECOND_STALLED_CTX);

        // Create has to get a reply on the same control stream as the two
        // destroys. It must not be queued behind either worker's grace period.
        const int responsive = create_worker(q, RESPONSIVE_CTX, "responsive");
        virgl_renderer_context_destroy(RESPONSIVE_CTX);
        int status = await_exit(q, &pid, start);
        CHECK(pid == (uintptr_t)responsive && WIFEXITED(status) && !WEXITSTATUS(status));
        CHECK(elapsed_ms(start) < 1500);

        status = await_exit(q, &pid, start);
        CHECK(WIFSIGNALED(status) && WTERMSIG(status) == SIGKILL && elapsed_ms(start) >= 2000);
        const uintptr_t first_exit = pid;
        status = await_exit(q, &pid, start);
        CHECK(WIFSIGNALED(status) && WTERMSIG(status) == SIGKILL && elapsed_ms(start) < 3500);
        CHECK((first_exit == (uintptr_t)first && pid == (uintptr_t)second) ||
              (first_exit == (uintptr_t)second && pid == (uintptr_t)first));
        virgl_renderer_cleanup(&cb);
    } else {
        // Closing the server must preserve graceful drains, too.
        const uint64_t start = clock_gettime_nsec_np(CLOCK_MONOTONIC);
        virgl_renderer_cleanup(&cb);
        const int status = await_exit(q, &pid, start);
        CHECK(pid == (uintptr_t)first && WIFEXITED(status) && !WEXITSTATUS(status));
    }
    close(q);
    return 0;
}
