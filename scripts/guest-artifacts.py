#!/usr/bin/env python3
"""Content-based build receipts of everything prebuilt that goes into the app, guest and Mac side.

Called by the builds and the release packagers.

Only selected Git inputs are hashed, using working-tree bytes (not HEAD/index).
A receipt is published only after a successful build with unchanged inputs, and
binds those inputs to the output bytes. Never adopt an unproven existing output.
"""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parent.parent
OUT = ROOT / "work/out"
HOST = Path(os.environ.get("KRUN_PREFIX") or OUT / "host")
DXMT_SOURCE = ROOT / "work/src/dxmt"
MESA_INPUTS = (
    "guest/mesa/build.sh", "guest/mesa/versions.env", "guest/mesa/container", "guest/mesa/patches",
    "host/virglrenderer/patches/venus-protocol-dgc.diff",
    "scripts/config.env", "scripts/steps/10-rootfs.sh",
    "scripts/keys/steamdeck-images.pem",
)
DXMT_INPUTS = ("host/dxmt/build.sh", "host/dxmt/pin.env", "host/dxmt/patches")
WMTR_CLIENT_INPUTS = DXMT_INPUTS + (
    "wmtr/Makefile", "wmtr/include", "wmtr/src/wmtr_client.c", "wmtr/src/transport_virtgpu.c",
    "wmtr/src/wmtr_calls.inc", "wmtr/src/wmtr_cmds.inc")
INPUTS = {
    "kernel": ("guest/kernel/build.sh", "guest/kernel/container-build.sh",
               "docker/steamac.kernel.Dockerfile", "guest/kernel/check-config.sh",
               "guest/kernel/config", "guest/kernel/patches"),
    "initramfs": ("guest/initramfs/init", "scripts/build-image.sh",
                  "scripts/steps/20-initramfs.sh", "scripts/config.env",
                  "docker/steamac.disk-builder.Dockerfile"),
    "mesa": MESA_INPUTS,
    "mesa-aarch64": MESA_INPUTS,
    "mesa-x86": MESA_INPUTS,
    "neptune": ("guest/neptune", ":(exclude)guest/neptune/dozen",
                "scripts/config.env", "docker/steamac.disk-builder.Dockerfile"),
    "layer": ("guest/layer/usr", "guest/progress-agent", "scripts/build-image.sh",
              "docker/steamac.disk-builder.Dockerfile",
              "scripts/steps/25-progress-agent.sh", "scripts/steps/30-layer.sh") + MESA_INPUTS,
}
INPUTS |= {
    "fossilize": ("guest/fossilize/build.sh", "guest/fossilize/patches"),
    # host/dxmt/build.sh checks each part before the next one takes it, so an old part cannot be built in
    "dxmt-source": DXMT_INPUTS,
    "dxmt-native": DXMT_INPUTS,
    "dxmt-pe": DXMT_INPUTS,
    "dxmt-client": WMTR_CLIENT_INPUTS,
    "dxmt": WMTR_CLIENT_INPUTS,
    "dxmt-pe-arm64ec": DXMT_INPUTS,
    "dxmt-client-arm64": WMTR_CLIENT_INPUTS,
    "dxmt-arm64ec": WMTR_CLIENT_INPUTS,
    "wmtr-host": DXMT_INPUTS + ("wmtr/Makefile", "wmtr/include", "wmtr/src",
                                "host/launcher/Sources/CFrameGeneration/include",
                                "host/vrhost/include/vrlink.h", "guest/vr/include/steamac_vr_guest.h"),
    "moltenvk": ("host/moltenvk/build.sh", "host/moltenvk/patches"),
    "kosmickrisp": ("host/kosmickrisp/build.sh", "host/kosmickrisp/patches", "host/kosmickrisp/PATCHES.txt"),
    "libepoxy": ("host/libepoxy/build.sh",),
    "virglrenderer": ("host/virglrenderer/build.sh", "host/virglrenderer/merge-resolve.py",
                      "host/virglrenderer/patches", "host/virglrenderer/neptune-patches",
                      "host/virglrenderer/neptune-x86_64.ini", "guest/neptune/source.env"),
    "d3dmetal-adapter": ("host/virglrenderer/build-neptune-d3dmetal.sh", "host/virglrenderer/d3dmetal-patches"),
    "libkrun": ("host/libkrun/build.sh", "host/libkrun/patches"),
    "shader-store": ("host/shader-store/build.sh", "host/shader-store/Cargo.toml", "host/shader-store/Cargo.lock",
                     "host/shader-store/src", "host/shader-store/include",
                     "host/libkrun/build.sh"),  # its RUST_TOOLCHAIN
    "gvproxy": ("host/launcher/fetch-gvproxy.sh",),
    "desync": ("host/launcher/fetch-desync.sh",),
    "launcher": ("host/launcher/Sources", "host/launcher/Package.swift", "host/launcher/Package.resolved",
                 "host/launcher/Info.plist", "host/launcher/voucher-guard", "host/launcher/build.sh",
                 "host/launcher/bundle.sh", "host/launcher/sign-identity.sh", "host/launcher/licenses.sh",
                 "host/launcher/fetch-zstd.sh",
                 "host/launcher/fetch-enet.sh", "host/launcher/fetch-nanors.sh", "host/launcher/AppIcon.icon",
                 "host/launcher/ShortcutBadge.png", "host/launcher/steamac-vm.entitlements",
                 "scripts/keys/steamdeck-images.pem"),
    "strings": ("host/launcher/Localizable.xcstrings", "host/launcher/InfoPlist.xcstrings", "host/launcher/l10n.py"),
}
# Environment that changes what a build makes
OVERRIDES = {"neptune": ("LLVM_MINGW", "STEAMAC_AARCH64_SYSROOT"), "libkrun": ("RUST_TOOLCHAIN",)}
OUTPUTS = {
    "kernel": (OUT / "Image",),
    "initramfs": (OUT / "initramfs.cpio.gz", OUT / "initramfs.cpio.gz.busybox-version",
                  OUT / "initramfs.cpio.gz.busybox-copyright"),
    "mesa": (OUT / "mesa-venus",),
    # A '*' in the last component matches one or more files (libgallium-<version>.so)
    "mesa-aarch64": tuple(OUT / "mesa-venus" / p for p in (
        "usr/lib/libvulkan_virtio.so", "usr/share/vulkan", "usr/lib/libgallium-*.so", "usr/lib/libGLX_mesa.so*",
        "usr/lib/libEGL_mesa.so*", "usr/lib/libgbm.so*", "usr/lib/dri", "usr/lib/gbm", "usr/share/glvnd",
        "usr/share/drirc.d")),
    "mesa-x86": (OUT / "mesa-venus/usr/share/guestos", OUT / "mesa-venus/usr/lib/steamac"),
    "neptune": tuple(OUT / "neptune-payload" / p for p in (
        *(f"aarch64-windows/{dll}.dll" for dll in ("d3d11", "dxgi", "d3d12", "npt-arm64-d3d11", "npt-arm64-dxgi",
                                                   "npt-arm64-d3d12", "nptunix", "nptunix-arm64")),
        *(f"x86_64-windows/{dll}.dll" for dll in ("npt-x64-d3d11", "npt-x64-dxgi", "npt-x64-d3d12", "nptunix")),
        "aarch64-unix/nptunix.so", "aarch64-unix/nptunix-arm64.so")),
    "layer": (OUT / "steamac-layer.img", OUT / "steamac-layer.img.rustc-version"),
}
OUTPUTS |= {
    "fossilize": (OUT / "fossilize",),
    "dxmt-source": tuple(DXMT_SOURCE / p for p in ("meson.build", "meson.options", "include", "libs", "src")),
    "dxmt-native": tuple(ROOT / "work/build/dxmt-native" / p for p in (
        "src/airconv/darwin/libairconv.a", "libs/DXBCParser/libDXBCParserNative.a")),
    "dxmt-pe": (OUT / "dxmt-pe",),
    "dxmt-client": (ROOT / "wmtr/build/x86_64-linux/winemetal.so",),
    "dxmt": (OUT / "dxmt/x86_64-windows", OUT / "dxmt/x86_64-unix"),
    "dxmt-pe-arm64ec": (OUT / "dxmt-arm64ec/aarch64-windows",),
    "dxmt-client-arm64": (ROOT / "wmtr/build/aarch64-linux/winemetal.so",),
    "dxmt-arm64ec": (OUT / "dxmt/aarch64-windows", OUT / "dxmt/aarch64-unix"),
    "wmtr-host": (HOST / "lib/libwmtr_host.dylib",),
    "moltenvk": (HOST / "lib/libMoltenVK.dylib", HOST / "MOLTENVK.txt"),
    "kosmickrisp": (HOST / "lib/libvulkan_kosmickrisp.dylib", HOST / "KOSMICKRISP.txt"),
    "libepoxy": (HOST / "lib/libepoxy.0.dylib",),
    "virglrenderer": (HOST / "lib/libvirglrenderer.1.dylib", HOST / "libexec/virgl_render_server"),
    "d3dmetal-adapter": (HOST / "lib/libd3dmetal-native.dylib",),
    "libkrun": tuple(HOST / p for p in ("lib/libkrun.2.dylib", "include/libkrun.h", "include/libkrun_steamac_gpu.h")),
    "shader-store": (HOST / "lib/libsteamac_shader_store.dylib", HOST / "include/steamac_shader_store.h"),
    "gvproxy": (OUT / "host/bin/gvproxy",),
    "desync": (OUT / "host/bin/desync", OUT / "host/share/desync/LICENSE"),
    "launcher": (OUT / "steamac-vm", OUT / "Frameworks"),
    "strings": (OUT / "*.lproj",),
}
# What host/launcher/bundle.sh puts into the app. Of these the app holds the bytes the build made; it rewrites
# and signs the rest, whose receipts it carries.
VERBATIM = ("kernel", "initramfs", "layer")
APP = VERBATIM + ("moltenvk", "libepoxy", "virglrenderer", "d3dmetal-adapter", "libkrun", "gvproxy", "desync",
                  "strings", "launcher")
# Only in an app built with them
APP_OPTIONAL = {"kosmickrisp": "libvulkan_kosmickrisp.dylib", "wmtr-host": "libwmtr_host.dylib",
                "shader-store": "libsteamac_shader_store.dylib"}
COMMANDS = {
    "fossilize": "guest/fossilize/build.sh",
    "dxmt-source": "host/dxmt/build.sh fetch",
    "dxmt-native": "host/dxmt/build.sh fetch llvm native",
    "dxmt-pe": "host/dxmt/build.sh fetch pe",
    "dxmt-client": "host/dxmt/build.sh fetch client",
    "dxmt": "host/dxmt/build.sh fetch pe client payload",
    "dxmt-pe-arm64ec": "host/dxmt/build.sh fetch pe-arm64ec",
    "dxmt-client-arm64": "host/dxmt/build.sh fetch client-arm64",
    "dxmt-arm64ec": "host/dxmt/build.sh fetch pe-arm64ec client-arm64 payload-arm64ec",
    "wmtr-host": "host/dxmt/build.sh fetch llvm native host",
    "moltenvk": "host/moltenvk/build.sh",
    "kosmickrisp": "host/kosmickrisp/build.sh",
    "libepoxy": "host/libepoxy/build.sh",
    "virglrenderer": "host/virglrenderer/build.sh --neptune",
    "d3dmetal-adapter": "host/virglrenderer/build-neptune-d3dmetal.sh",
    "libkrun": "host/libkrun/build.sh",
    "shader-store": "host/shader-store/build.sh",
    "gvproxy": "host/launcher/fetch-gvproxy.sh",
    "desync": "host/launcher/fetch-desync.sh",
    "launcher": "host/launcher/build.sh",
    "strings": "host/launcher/build.sh",
    "kernel": "guest/kernel/build.sh",
    "initramfs": "scripts/build-image.sh builder initramfs",
    "mesa": "scripts/build-image.sh builder rootfs && guest/mesa/build.sh",
    "mesa-aarch64": "guest/mesa/build.sh fetch aarch64",
    "mesa-x86": "guest/mesa/build.sh fetch x86",
    "neptune": "guest/neptune/build.sh",
    "layer": "scripts/build-image.sh builder layer",
}


def fail(kind, reason):
    raise ValueError(f"{kind}: {reason}; rerun `{COMMANDS[kind]}`")


def stamp_path(kind, resources=None):
    if resources is not None:
        return resources / stamp_path(kind).name
    if kind == "mesa" or kind in VERBATIM:
        return OUTPUTS[kind][0].with_name(OUTPUTS[kind][0].name + ".inputs.json")
    return OUT / (kind + ".inputs.json")


def add_record(digest, *fields):
    for field in fields:
        data = os.fsencode(field)
        digest.update(len(data).to_bytes(8, "big"))
        digest.update(data)


def file_digest(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def hash_entry(digest, path, name):
    if path.is_symlink():
        add_record(digest, name, "symlink", os.readlink(path))
    elif path.is_file():
        add_record(digest, name, "executable" if path.stat().st_mode & 0o111 else "file",
                   file_digest(path))
    else:
        raise ValueError(f"missing or unsupported input: {path}")


def hash_tree(digest, path, name):
    if path.is_dir() and not path.is_symlink():
        add_record(digest, name, "directory")
        for directory, dirs, files in os.walk(path, followlinks=False):
            # Include symlinked directories without following them.
            for entry_name in sorted(dirs + files):
                entry = Path(directory) / entry_name
                relative = entry.relative_to(path)
                if entry.is_dir() and not entry.is_symlink():
                    add_record(digest, name, str(relative), "directory")
                else:
                    hash_entry(digest, entry, f"{name}/{relative}")
            dirs.sort()
    else:
        hash_entry(digest, path, name)


def input_digest(kind):
    paths = subprocess.check_output(
        ["git", "-C", str(ROOT), "ls-files", "-z", "--cached", "--others",
         "--exclude-standard", "--", *INPUTS[kind]]).split(b"\0")
    digest = hashlib.sha256()
    add_record(digest, "steamac-guest-inputs-1", kind)
    for name in sorted(set(p for p in paths if p)):
        try:
            hash_entry(digest, ROOT / os.fsdecode(name), name)
        except (OSError, ValueError) as error:
            fail(kind, f"missing/invalid source input ({error})")
    if kind in ("initramfs", "layer"):
        add_record(digest, "SOURCE_DATE_EPOCH", os.environ.get("SOURCE_DATE_EPOCH", "1767225600"))
    for override in OVERRIDES.get(kind, ()):
        add_record(digest, override, os.environ.get(override, ""))
    if kind == "layer":
        check_layer_parts()
        for prerequisite in ("mesa", "neptune"):
            add_record(digest, f"{prerequisite}-receipt", file_digest(stamp_path(prerequisite)))
        # These optional build outputs are ignored by Git, so ls-files cannot
        # include them. Bind both their absence and their complete working-tree bytes.
        for optional in ("dxmt", "fossilize"):
            tree = OUT / optional
            if tree.exists() or tree.is_symlink():
                hash_tree(digest, tree, f"work/out/{optional}")
            else:
                add_record(digest, f"work/out/{optional}", "ABSENT")
    if kind == "mesa":
        for architecture in ("mesa-aarch64", "mesa-x86"):
            check(architecture)
            add_record(digest, architecture, file_digest(stamp_path(architecture)))
    return digest.hexdigest()


def check_layer_parts():
    """What scripts/steps/30-layer.sh takes from work/out; DXMT and Fossilize are optional."""
    for kind in ("mesa", "neptune"):
        check(kind)
    for kind, part in (("dxmt", "dxmt/x86_64-unix"), ("dxmt-arm64ec", "dxmt/aarch64-unix"),
                       ("fossilize", "fossilize")):
        if (OUT / part).exists():
            check(kind)


def app_kinds(resources=None):
    libraries = HOST / "lib" if resources is None else resources.parent / "Frameworks"
    return APP + tuple(kind for kind, name in APP_OPTIONAL.items() if (libraries / name).exists())


def output_paths(path):
    if "*" not in path.name:
        return [path]
    matches = sorted(path.parent.glob(path.name))
    if not matches:
        raise ValueError(f"missing artifact: {path}")
    return matches


def output_digest(kind, resources=None):
    digest = hashlib.sha256()
    paths = OUTPUTS[kind] if resources is None else tuple(resources / path.name for path in OUTPUTS[kind])
    for index, pattern in enumerate(paths):
        for path in output_paths(pattern):
            if kind == "neptune" and (path.is_symlink() or not path.is_file() or not path.stat().st_size):
                raise ValueError(f"missing or invalid Neptune payload file: {path}")
            hash_tree(digest, path, f"{index}" if path == pattern else f"{index}/{path.name}")
    return digest.hexdigest()


def check(kind, resources=None):
    try:
        receipt = json.loads(stamp_path(kind, resources).read_text())
    except (OSError, ValueError) as error:
        fail(kind, f"missing/invalid input stamp ({error})")
    if not isinstance(receipt, dict) or receipt.get("version") != 1 or receipt.get("kind") != kind:
        fail(kind, "invalid input stamp")
    if receipt.get("inputs") != input_digest(kind):
        fail(kind, "stale source inputs")
    if resources is not None and kind not in VERBATIM:
        return
    try:
        output = output_digest(kind, resources)
    except (OSError, ValueError) as error:
        fail(kind, f"missing/invalid artifact ({error})")
    if receipt.get("output") != output:
        fail(kind, "artifact bytes differ from successful build")


def main():
    action = sys.argv[1]
    if action in ("check-release", "check-bundle"):
        resources = Path(sys.argv[2]) if action == "check-bundle" else None
        for kind in app_kinds(resources):
            try:
                check(kind, resources)
            except ValueError as error:
                if resources is not None and COMMANDS[kind] != COMMANDS["launcher"]:
                    raise ValueError(f"{error}; then rerun `host/launcher/build.sh` to refresh the app") from error
                raise
        return
    if action == "copy-receipts":
        for kind in app_kinds():
            shutil.copyfile(stamp_path(kind), stamp_path(kind, Path(sys.argv[2])))
        return
    if action == "check-layer-parts":
        check_layer_parts()
        return
    kind = sys.argv[2]
    stamp = stamp_path(kind)
    if action in ("begin", "invalidate"):
        stamp.unlink(missing_ok=True)
        if action == "begin":
            print(input_digest(kind))
    elif action == "finish":
        inputs = input_digest(kind)
        if inputs != sys.argv[3]:
            fail(kind, "inputs changed during build")
        receipt = {"version": 1, "kind": kind, "inputs": inputs,
                   "output": output_digest(kind)}
        temporary = stamp.with_name(stamp.name + f".tmp.{os.getpid()}")
        try:
            temporary.write_text(json.dumps(receipt, sort_keys=True) + "\n")
            temporary.replace(stamp)
        finally:
            temporary.unlink(missing_ok=True)
    elif action == "check":
        check(kind)
    else:
        raise ValueError(f"unknown action: {action}")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f"guest artifacts: {error}")
