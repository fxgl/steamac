// SPDX-License-Identifier: Apache-2.0
// macOS Neptune only. Run in a private empty directory with an absolute argv[0].
// Build with the same include paths as virglrenderer and link its dylib.
#include "virglrenderer.h"
#include "virtgpu_drm.h"
#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/event.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define CHECK(test) do { if (!(test)) { fprintf(stderr, "failed at line %d: %s\n", __LINE__, #test); exit(1); } } while (0)

static int peer(int fd)
{
    char buf[1024];
    ssize_t n;
    CHECK(read(fd, buf, sizeof(buf)) > 0);
    FILE *out = fopen("pid.tmp", "wx");
    CHECK(out && fprintf(out, "%d\n", getpid()) > 0 && !fclose(out));
    CHECK(!rename("pid.tmp", "ready"));
    do {
        n = read(fd, buf, sizeof(buf));
    } while (n > 0 || (n < 0 && errno == EINTR));
    CHECK(n == 0);
    if (getenv("STALL"))
        sleep(8);
    // Exercise the interval after EOF while the peer is still cleaning up.
    usleep(80000);
    return 0;
}

int main(int argc, char **argv)
{
    if (argc >= 3 && !strcmp(argv[1], "--worker-context-fd"))
        return peer(atoi(argv[2]));

    CHECK(argc == 1 && argv[0][0] == '/' && access("ready", F_OK) < 0 && errno == ENOENT);
    CHECK(!setenv("RENDER_SERVER_EXEC_PATH", argv[0], 1));
    alarm(12);
    struct virgl_renderer_callbacks cb = {.version = VIRGL_RENDERER_CALLBACKS_VERSION};
    CHECK(!virgl_renderer_init(&cb, VIRGL_RENDERER_NO_VIRGL | VIRGL_RENDERER_NEPTUNE |
                              VIRGL_RENDERER_RENDER_SERVER, &cb));
    CHECK(!virgl_renderer_context_create_with_flags(22, VIRTGPU_DRM_CAPSET_NEPTUNE, 5, "drain"));
    for (int i = 0; i < 400 && access("ready", F_OK); ++i)
        usleep(5000);
    int pid;
    FILE *in = fopen("ready", "r");
    CHECK(in && fscanf(in, "%d", &pid) == 1 && pid > 0 && !fclose(in));
    CHECK(!unlink("ready"));
    // Observe status without competing with the renderer's waitpid.
    int q = kqueue();
    struct kevent change, ev;
    EV_SET(&change, pid, EVFILT_PROC, EV_ADD | EV_ONESHOT, NOTE_EXIT | NOTE_EXITSTATUS, 0, NULL);
    CHECK(q >= 0 && !kevent(q, &change, 1, NULL, 0, NULL));
    uint64_t start = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    virgl_renderer_context_destroy(22);
    struct timespec limit = {.tv_sec = 5};
    int count;
    do {
        count = kevent(q, NULL, 0, &ev, 1, &limit);
    } while (count < 0 && errno == EINTR);
    CHECK(count == 1 && ev.ident == (uintptr_t)pid && (ev.fflags & NOTE_EXITSTATUS));
    int status = (int)ev.data;
    unsigned elapsed = (clock_gettime_nsec_np(CLOCK_MONOTONIC) - start) / 1000000;
    printf("status %d after %u ms\n", status, elapsed);
    close(q);
    virgl_renderer_cleanup(&cb);
    if (getenv("STALL")) {
        CHECK(WIFSIGNALED(status) && WTERMSIG(status) == SIGKILL && elapsed >= 2000 && elapsed < 5000);
    } else {
        CHECK(WIFEXITED(status) && !WEXITSTATUS(status));
    }
    return 0;
}
