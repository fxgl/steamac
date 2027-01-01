#!/usr/bin/env python3
"""Check the timeouts of the acquire loop that guest/mesa/patches/0004 adds to Venus.

The function is taken from the patch and compiled against a small stand-in for Mesa, whose
acquire looks for a free image before it looks at the timeout, as Mesa's Wayland and X11 ones do.
Needs a C compiler (CC, default cc).

Run with: python3 scripts/test/venus-acquire-timeout.py
"""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

PATCH = next((Path(__file__).resolve().parents[2] / "guest/mesa/patches").glob("0004-*.patch"))

STAND_IN = r"""
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define MIN2(a, b) ((a) < (b) ? (a) : (b))
#define MAX2(a, b) ((a) > (b) ? (a) : (b))
#define OS_TIMEOUT_INFINITE 0xffffffffffffffffull
#define VN_PERF(x) false
typedef enum { VK_SUCCESS = 0, VK_NOT_READY = 1, VK_TIMEOUT = 2 } VkResult;
typedef void *VkDevice;
typedef struct { uint64_t timeout; } VkAcquireNextImageInfoKHR;
typedef pthread_mutex_t simple_mtx_t;
#define simple_mtx_lock pthread_mutex_lock
#define simple_mtx_unlock pthread_mutex_unlock
struct wsi_device { int unused; };
struct vn_physical_device { struct wsi_device wsi_device; };
struct vn_renderer { struct { bool has_implicit_fencing; } info; };
struct vn_device { struct vn_physical_device *physical_device; struct vn_renderer *renderer; };
struct vn_swapchain { simple_mtx_t mutex, acquire_mutex; };

static int64_t os_time_get_nano(void)
{
   struct timespec ts;
   clock_gettime(CLOCK_MONOTONIC, &ts);
   return ts.tv_sec * 1000000000ll + ts.tv_nsec;
}

static int64_t os_time_get_absolute_timeout(uint64_t timeout)
{
   if (timeout > INT64_MAX)
      return (int64_t)OS_TIMEOUT_INFINITE;
   const int64_t deadline = os_time_get_nano() + (int64_t)timeout;
   usleep(100); /* the clock has always moved on when the caller looks again */
   return deadline;
}

static volatile bool image_free;
static int calls;

static VkResult wsi_common_acquire_next_image2(const struct wsi_device *wsi, VkDevice device,
                                               const VkAcquireNextImageInfoKHR *info, uint32_t *index)
{
   calls++;
   const int64_t end = info->timeout > INT64_MAX ? INT64_MAX : os_time_get_nano() + (int64_t)info->timeout;
   while (!image_free) {
      if (os_time_get_nano() >= end)
         return info->timeout ? VK_TIMEOUT : VK_NOT_READY;
      usleep(100);
   }
   *index = 0;
   return VK_SUCCESS;
}
"""

MAIN = r"""
static struct vn_swapchain chain = { PTHREAD_MUTEX_INITIALIZER, PTHREAD_MUTEX_INITIALIZER };
static int present_ms;

/* The async present: owns chain->mutex, needs acquire_mutex, and its frame frees an image. */
static void *present(void *arg)
{
   usleep(present_ms * 1000);
   simple_mtx_lock(&chain.acquire_mutex);
   image_free = true;
   simple_mtx_unlock(&chain.acquire_mutex);
   simple_mtx_unlock(&chain.mutex);
   return NULL;
}

int main(int argc, char **argv)
{
   struct vn_physical_device physical_device = { { 0 } };
   struct vn_renderer renderer = { { false } };
   struct vn_device dev = { &physical_device, &renderer };
   VkAcquireNextImageInfoKHR info = { strtoull(argv[1], NULL, 0) };
   uint32_t index = 99;
   pthread_t thread;
   image_free = !strcmp(argv[2], "free");
   present_ms = atoi(argv[3]);
   alarm(5);
   if (present_ms) { /* handed over locked; default mutexes do not track their owner */
      simple_mtx_lock(&chain.mutex);
      pthread_create(&thread, NULL, present, NULL);
   }
   const int64_t start = os_time_get_nano();
   const VkResult result = vn_wsi_acquire_next_image(&dev, &chain, NULL, &info, &index);
   printf("%d %d %d\n", result, (int)((os_time_get_nano() - start) / 1000000), calls);
   return 0;
}
"""

SUCCESS, NOT_READY, TIMEOUT = 0, 1, 2
MS = 1_000_000
FOREVER = 2**64 - 1


class AcquireTimeout(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.folder = tempfile.TemporaryDirectory()
        cls.addClassCleanup(cls.folder.cleanup)
        added = "\n".join(line[1:] for line in PATCH.read_text().splitlines()
                          if line[:1] in ("+", " "))
        start = added.index("#define VN_WSI_ACQUIRE_SLICE_NS")
        function = added[start:added.index("VKAPI_ATTR", start)]
        source = Path(cls.folder.name, "acquire.c")
        source.write_text(STAND_IN + function + MAIN)
        cls.program = str(Path(cls.folder.name, "acquire"))
        subprocess.run([os.environ.get("CC", "cc"), "-std=gnu11", "-pthread", "-o", cls.program,
                        str(source)], check=True)

    def acquire(self, timeout, images, present_ms=0):
        """Returns the VkResult, how long it took in ms, and the number of attempts."""
        run = subprocess.run([self.program, str(timeout), images, str(present_ms)],
                             capture_output=True, text=True)
        self.assertEqual(run.returncode, 0, "the acquire hung")
        return tuple(map(int, run.stdout.split()))

    def test_a_free_image_is_returned_however_short_the_timeout(self):
        for timeout in (0, 1, 1000, 20 * MS, FOREVER):
            with self.subTest(timeout=timeout):
                result, _, calls = self.acquire(timeout, "free")
                self.assertEqual((result, calls), (SUCCESS, 1))

    def test_zero_timeout_without_a_free_image_is_not_ready(self):
        self.assertEqual(self.acquire(0, "busy")[0], NOT_READY)

    def test_short_timeout_does_not_wait_for_a_present(self):
        result, took, _ = self.acquire(1, "busy", present_ms=300)
        self.assertEqual(result, TIMEOUT)
        self.assertLess(took, 200)

    def test_a_longer_timeout_is_waited_out(self):
        result, took, calls = self.acquire(30 * MS, "busy")
        self.assertEqual(result, TIMEOUT)
        self.assertGreaterEqual(took, 30)
        self.assertGreater(calls, 1)

    def test_an_image_freed_by_a_present_that_outlasts_the_timeout_is_returned(self):
        self.assertEqual(self.acquire(20 * MS, "busy", present_ms=100)[0], SUCCESS)

    def test_endless_acquire_lets_the_present_finish(self):
        """The Noita freeze: the present needs acquire_mutex before an image becomes free."""
        self.assertEqual(self.acquire(FOREVER, "busy", present_ms=50)[0], SUCCESS)


if __name__ == "__main__":
    unittest.main()
