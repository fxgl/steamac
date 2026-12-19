// libkrun v2 C API, found via -Xcc -I<libkrun include dir> (see build.sh).
#ifndef STEAMAC_CKRUN_SHIM_H
#define STEAMAC_CKRUN_SHIM_H

#include <libkrun.h>
#include <libkrun_steamac_gpu.h>
#include <util.h>     // openpty
#include <termios.h>

// The cast-based result constants are not imported by Swift.
static const KrunResult STEAMAC_KRUN_DISPLAY_INVALID_SCANOUT_ID = KRUN_ERROR_DISPLAY_BACKEND_INVALID_SCANOUT_ID;
static const KrunResult STEAMAC_KRUN_DISPLAY_INVALID_PARAM = KRUN_ERROR_DISPLAY_BACKEND_INVALID_PARAM;
static const KrunResult STEAMAC_KRUN_DISPLAY_OUT_OF_BUFFERS = KRUN_ERROR_DISPLAY_BACKEND_OUT_OF_BUFFERS;

#endif
