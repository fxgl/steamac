#!/usr/bin/env bash
# Generate the app's complete host and guest third-party license inventory from the
# pinned source trees, binary Go build metadata and target-specific Cargo graphs.
# licenses.sh [staged Resources directory]; standalone output goes to work/out/licenses.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
export STEAMAC_ROOT="$ROOT"
python3 - "$@" <<'PY'
import atexit
import configparser
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile

root = Path(os.environ['STEAMAC_ROOT'])
if len(sys.argv) > 1:
    resources = bindir = Path(sys.argv[1])
else:
    resources = root / 'work/out'
    bindir = resources / 'host/bin'
out = resources / 'licenses'
cache = root / 'work/cache/licenses/go-modcache'
cache.mkdir(parents=True, exist_ok=True)
stage = Path(tempfile.mkdtemp(prefix='.licenses.', dir=out.parent))
atexit.register(lambda: shutil.rmtree(stage) if stage.exists() else None)
entries = []
counts = {}

def run(*args, env=None, cwd=None):
    return subprocess.check_output(args, text=True, env=env, cwd=cwd).strip()

def require(path):
    if not path.is_file():
        raise RuntimeError(f'missing license input: {path}')
    return path
def pinned_text(filename, url):
    path = root / 'work/cache/licenses' / filename
    if not path.is_file():
        path.write_bytes(subprocess.check_output(['curl', '-fsSL', '--retry', '3', url]))
    return require(path).read_bytes()


def spdx(text):
    lower = text.lower()
    if 'cc0 1.0 universal' in lower:
        return 'CC0-1.0'
    if 'gnu general public license' in lower:
        return 'GPL-3.0-or-later' if 'version 3' in lower else 'GPL-2.0-only'
    if 'apache license' in lower or 'apache software license' in lower:
        return 'Apache-2.0'
    if 'redistribution and use in source and binary forms' in lower:
        return 'BSD-3-Clause' if 'neither the name' in lower or 'names of its contributors' in lower else 'BSD-2-Clause'
    if 'permission is hereby granted, free of charge' in lower:
        return 'MIT'
    if 'mozilla public license' in lower:
        return 'MPL-2.0'
    if 'isc license' in lower or 'permission to use, copy, modify, and/or distribute' in lower:
        return 'ISC'
    return 'LicenseRef-See-Included-Text'

def add(name, version, license_id, location, url, documents):
    # documents: sequence of (relative output filename, bytes). Missing notices are fatal.
    if not documents or any(not data or not data.strip() for _, data in documents):
        raise RuntimeError(f'{name} {version}: missing or empty license text')
    dest = stage / name
    dest.mkdir(parents=True)
    for filename, data in documents:
        target = dest / filename
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(data)
    entries.append((name, version, license_id or 'LicenseRef-See-Included-Text', location, url))

def top_docs(path):
    return [(f.name, f.read_bytes()) for f in sorted(path.iterdir())
            if f.is_file() and re.match(r'(?i)^(LICENSE|LICENCE|COPYING|NOTICE)([.\-_].*)?$', f.name)]

def source(name, version, license_id, location, url, path, extra=()):
    docs = top_docs(path)
    docs += [(str(p), require(path / p).read_bytes()) for p in extra]
    add(name, version, license_id or spdx(b'\n'.join(data for _, data in docs).decode('utf-8', 'replace')), location, url, docs)

def archive(name, version, license_id, location, url, filename, prefixes):
    docs = []
    with tarfile.open(require(filename), 'r:*') as tar:
        for member in tar:
            parts = Path(member.name).parts
            if not member.isfile() or len(parts) < 2:
                continue
            relative = '/'.join(parts[1:])
            if any(relative == p or relative.startswith(p + '/') for p in prefixes):
                data = tar.extractfile(member).read()
                if data:
                    docs.append((relative, data))
    add(name, version, license_id, location, url, docs)

host = 'Contents/Frameworks'
res = 'Contents/Resources'
launcher = 'Contents/MacOS/steamac-vm'
krun = root / 'work/build/host-libkrun/src'
krun_build = (root / 'host/libkrun/build.sh').read_text()
krun_pin = dict(re.findall(r'^(TAG|RUTABAGA_VERSION|FEATURES)=([\w.,-]+)$', krun_build, re.M))
krun_location = host + '/libkrun.2.dylib'
source('libkrun', krun_pin['TAG'].removeprefix('v'), 'Apache-2.0', krun_location,
       'https://github.com/libkrun/libkrun/tree/' + krun_pin['TAG'], krun)
source('libkrun-rutabaga-gfx', krun_pin['RUTABAGA_VERSION'], 'BSD-3-Clause', krun_location,
       'https://crates.io/crates/rutabaga_gfx/' + krun_pin['RUTABAGA_VERSION'], krun / 'src/rutabaga_gfx')
virgl = root / 'work/build/host-virglrenderer/src'
virgl_location = f'{host}/libvirglrenderer.1.dylib, {res}/virgl_render_server'
source('virglrenderer', '5d26f605+aafa9bd2', 'MIT', virgl_location,
       'https://github.com/utmapp/virglrenderer', virgl)

# Ordinary app builds ship both Intel components and the matching guest payload.
# The Neptune source files are MIT; the generated protocol code is Apache-2.0.
neptune = dict(re.findall(r'^([A-Z][A-Z0-9_]*)=(.*)$',
                          require(root / 'guest/neptune/source.env').read_text(), re.M))
server_pin = neptune['NEPTUNE_SERVER_COMMIT']
client_pin = neptune['NEPTUNE_CLIENT_COMMIT']
client_repo = neptune['NEPTUNE_CLIENT_REPO'].removesuffix('.git')
adapter_location = host + '/libd3dmetal-native.dylib'
protocol_license_pin = 'b0152e59f068f04138520fe471a96263c8888860'
neptune_docs = [
    ('LICENSE-neptune-protocol', pinned_text('neptune-protocol-' + protocol_license_pin + '-LICENSE',
        'https://raw.githubusercontent.com/osy/neptune-protocol/' + protocol_license_pin + '/LICENSE')),
    ('NOTICE', b'Neptune and its generated protocol: Copyright 2026 Turing Software LLC\n'),
]
add('virglrenderer-Neptune', server_pin, 'MIT AND Apache-2.0', virgl_location,
    'https://github.com/utmapp/virglrenderer/tree/' + server_pin,
    [('COPYING', subprocess.check_output(['git', '-C', str(virgl), 'show', server_pin + ':COPYING']))] + neptune_docs)

adapter_work = root / 'work/build/host-neptune-d3dmetal'
adapter_script = require(root / 'host/virglrenderer/build-neptune-d3dmetal.sh').read_text()
adapter_match = re.search(r'^commit=([0-9a-f]{40})$', adapter_script, re.M)
if not adapter_match:
    raise RuntimeError('missing pinned d3dmetal-native commit')
adapter_pin = adapter_match.group(1)
adapter_repo = 'https://github.com/utmapp/d3dmetal-native'
archive('d3dmetal-native', adapter_pin, 'MIT', adapter_location, adapter_repo + '/tree/' + adapter_pin,
        adapter_work / (adapter_pin + '.tar.gz'), ('LICENSE',))

# virglrenderer consumes the DirectX contract headers; the adapter statically
# links directx-native. The two checkouts can be at different wrap revisions.
for name, path, location in (
    ('virglrenderer-Neptune-directx-native', virgl, virgl_location),
    ('d3dmetal-native-directx-native', adapter_work / 'src', adapter_location),
):
    wrap = configparser.ConfigParser()
    wrap.read_string(require(path / 'subprojects/directx-native.wrap').read_text())
    wrap_git = wrap['wrap-git']
    version = wrap_git['revision']
    repo = wrap_git['url'].removesuffix('.git')
    dependency = path / 'subprojects/directx-native'
    if run('git', '-C', str(dependency), 'rev-parse', 'HEAD') != version:
        raise RuntimeError(f'{name}: expected {repo} at {version}')
    source(name, version, 'Apache-2.0', location, repo + '/tree/' + version, dependency)
mvk = root / 'work/build/host-moltenvk/src'
source('MoltenVK', '05604465', 'Apache-2.0', host + '/libMoltenVK.dylib',
       'https://github.com/utmapp/MoltenVK', mvk)
revisions = mvk / 'ExternalRevisions'
external = mvk / 'External'
for name in ('SPIRV-Cross', 'Vulkan-Headers', 'SPIRV-Tools', 'cereal', 'Volk'):
    path = root / 'work/build/host-moltenvk/SPIRV-Cross' if name == 'SPIRV-Cross' else external / name
    version = require(revisions / (name + '_repo_revision')).read_text().strip()
    extras = [str(p.relative_to(path)) for p in (path / 'LICENSES').rglob('*') if p.is_file()]
    source('MoltenVK-' + name, version, 'Apache-2.0 OR MIT' if name == 'Vulkan-Headers' else None,
           host + '/libMoltenVK.dylib',
           'https://github.com/' + ('utmapp' if name == 'SPIRV-Cross' else 'KhronosGroup' if name != 'cereal' else 'USCiLab') + '/' + name,
           path, extras)
# SPIRV-Headers is checked out within SPIRV-Tools rather than External's top level.
spv_headers = external / 'SPIRV-Tools/external/spirv-headers'
source('MoltenVK-SPIRV-Headers', require(revisions / 'SPIRV-Headers_repo_revision').read_text().strip(),
       'Apache-2.0', host + '/libMoltenVK.dylib', 'https://github.com/KhronosGroup/SPIRV-Headers', spv_headers,
       [str(p.relative_to(spv_headers)) for p in (spv_headers / 'LICENSES').rglob('*') if p.is_file()])
# Vulkan-Tools is fetched by MoltenVK for SDK tooling, not linked into the dylib.
# KosmicKrisp (Mesa), bundled when host/kosmickrisp built it (macOS 26+ build hosts).
if (root / 'work/out/host/lib/libvulkan_kosmickrisp.dylib').is_file():
    mesa = root / 'work/build/host-kosmickrisp/src'
    mesa_commit = re.search(r'^MESA_COMMIT=([0-9a-f]{40})$', (root / 'host/kosmickrisp/build.sh').read_text(), re.M)
    if not mesa_commit:
        raise RuntimeError('missing pinned KosmicKrisp Mesa commit')
    source('KosmicKrisp-Mesa', mesa_commit.group(1)[:10], 'MIT', host + '/libvulkan_kosmickrisp.dylib',
           'https://gitlab.freedesktop.org/mesa/mesa/-/tree/' + mesa_commit.group(1), mesa,
           ['docs/license.rst'] + [str(p.relative_to(mesa)) for p in sorted((mesa / 'licenses').rglob('*')) if p.is_file()])
# DXMT also ships in the guest layer; do not key its inventory only on the host dylib.
wmtr_host = (root / 'work/out/host/lib/libwmtr_host.dylib').is_file()
dxmt_payload = root / 'work/out/dxmt'
dxmt_arches = [a for a in ('x86_64', 'aarch64') if (dxmt_payload / f'{a}-unix/winemetal.so').is_file()]
dxmt_guest = bool(dxmt_arches)
if wmtr_host or dxmt_guest:
    dxmt_pin = dict(re.findall(r'^([A-Z][A-Z0-9_]*)=(.*)$',
                              require(root / 'host/dxmt/pin.env').read_text(), re.M))
    dxmt_commit = dxmt_pin['DXMT_COMMIT']
    dxmt_tar = root / f'work/cache/dxmt/dxmt-{dxmt_commit}.tar.gz'
    dxmt_url = dxmt_pin['DXMT_REPO'] + '/tree/' + dxmt_commit
    wmtr_docs = [('LICENSE', require(root / 'LICENSES/BSD-3-Clause.txt').read_bytes()),
                 ('NOTICE', require(root / 'NOTICE').read_bytes())]
    if wmtr_host:
        archive('DXMT', dxmt_pin['DXMT_FORK_COMMIT'], 'LGPL-2.1-or-later',
                host + '/libwmtr_host.dylib', dxmt_url, dxmt_tar, ('COPYING.LIB', 'LICENSE', 'LICENSE.OLD'))
        add('LLVM', dxmt_pin['LLVM_VERSION'], 'Apache-2.0 WITH LLVM-exception',
            host + '/libwmtr_host.dylib', 'https://github.com/llvm/llvm-project/tree/llvmorg-' + dxmt_pin['LLVM_VERSION'],
            [('LICENSE', require(root / 'LICENSES/LLVM-15-Apache-2.0-WITH-LLVM-exception.txt').read_bytes())])
        add('wmtr', '2026', 'BSD-3-Clause', host + '/libwmtr_host.dylib',
            'https://github.com/StonkGuy/steamac/tree/fex-eac/wmtr', wmtr_docs)
epoxy_script = (root / 'host/libepoxy/build.sh').read_text()
epoxy_version = re.search(r'^VERSION=([0-9.]+)$', epoxy_script, re.M)
epoxy_url = re.search(r'^URL=(https://\S+)$', epoxy_script, re.M)
if not epoxy_version or not epoxy_url:
    raise RuntimeError('missing pinned libepoxy version or source URL')
source('libepoxy', epoxy_version.group(1), 'MIT', host + '/libepoxy.0.dylib',
       epoxy_url.group(1), root / 'work/build/host-libepoxy/src')
sentry = root / 'host/launcher/.build/checkouts/sentry-cocoa'
source('sentry-cocoa', '9.30.0', None, launcher,
       'https://github.com/getsentry/sentry-cocoa/tree/9.30.0', sentry)
# MIT, plus the notices of the code it includes (bsdiff, sais-lite, ed25519, SUSignatureVerifier).
source('Sparkle', '2.10.1', 'MIT AND BSD-2-Clause AND Zlib', host + '/Sparkle.framework',
       'https://github.com/sparkle-project/Sparkle/tree/2.10.1', root / 'host/launcher/.build/checkouts/Sparkle')
zstd = root / 'host/launcher/Sources/CZstd/zstd'
zstd_version = require(zstd / 'VERSION').read_text().split()[0]
source('zstd', zstd_version, 'BSD-3-Clause', launcher,
       'https://github.com/facebook/zstd/tree/v' + zstd_version, zstd)
enet = root / 'host/launcher/Sources/CEnet/enet'
enet_commit = require(enet / 'VERSION').read_text().split()[0]
source('enet', enet_commit[:10], 'MIT', launcher,
       'https://github.com/cgutman/enet/tree/' + enet_commit, enet)
nanors = root / 'host/launcher/Sources/CNanors/nanors'
nanors_commit = require(nanors / 'VERSION').read_text().split()[0]
source('nanors', nanors_commit[:10], 'MIT', launcher,
       'https://github.com/sleepybishop/nanors/tree/' + nanors_commit, nanors)

# Only resolved target-specific packages count; build dependencies and proc macros are
# included since their license conditions may apply to generated/embedded code. runtime_only
# leaves out what only the crate's own tests use (dev-dependencies are in the resolve of a
# workspace member).
def rust_graph(manifest, features, target, prefix, location, runtime_only=False):
    env = dict(os.environ, CARGO_HOME=str(root / 'work/cache/cargo-home')) if prefix == 'progress-agent-crate-' else None
    metadata = json.loads(run('cargo', 'metadata', '--locked', '--offline', '--format-version', '1',
                              '--manifest-path', str(manifest), '--filter-platform', target,
                              *(['--features', features] if features else []), env=env))
    resolved = {node['id'] for node in metadata['resolve']['nodes']}
    if runtime_only:
        nodes = {node['id']: node for node in metadata['resolve']['nodes']}
        resolved, pending = set(), [metadata['resolve']['root']]
        while pending:
            node = nodes[pending.pop()]
            if node['id'] in resolved:
                continue
            resolved.add(node['id'])
            pending += [d['pkg'] for d in node['deps']
                        if any(k['kind'] in (None, 'build') for k in d['dep_kinds'])]
    packages = [p for p in metadata['packages'] if p['id'] in resolved and (p.get('source') or '').startswith('registry+')]
    for pkg in sorted(packages, key=lambda p: (p['name'], p['version'])):
        path = Path(pkg['manifest_path']).parent
        name = prefix + pkg['name'] + '-' + pkg['version']
        url = pkg['homepage'] or pkg['repository'] or f"https://crates.io/crates/{pkg['name']}/{pkg['version']}"
        # These crates omit the parent project's license from their registry archives.
        if pkg['repository'] == 'https://github.com/mtjhrc/ffier' and pkg['version'] == '0.4.1':
            # Byte-identical to ffier ef1bfd4c's workspace LICENSE.
            add(name, pkg['version'], 'Apache-2.0', location, url, [('LICENSE', require(root / 'LICENSE').read_bytes())])
        elif (pkg['name'], pkg['version']) == ('magma-gpu', '0.1.90'):
            notices = sorted({line[3:] for f in path.rglob('*.rs') for line in f.read_bytes().splitlines()
                              if line.startswith(b'// Copyright ')})
            add(name, pkg['version'], 'MIT', location, url,
                [('NOTICE', b'\n'.join(notices) + b'\n'), ('LICENSE', require(root / 'LICENSES/MIT.txt').read_bytes())])
        else:
            source(name, pkg['version'], pkg.get('license'), location, url, path)
    counts[prefix] = len(packages)
    print(f'{prefix}: {len(packages)} registry crates / {len(packages)} resolved registry crates')

rust_graph(krun / 'src/libkrun/Cargo.toml', krun_pin['FEATURES'], 'aarch64-apple-darwin',
           'libkrun-crate-', krun_location, runtime_only=True)
rust_graph(root / 'guest/progress-agent/Cargo.toml', '', 'aarch64-unknown-linux-musl',
           'progress-agent-crate-', res + '/steamac-layer.img:/usr/lib/steamac/fx-progress-agent')
rust_graph(root / 'host/shader-store/Cargo.toml', '', 'aarch64-apple-darwin', 'shader-store-crate-',
           host + '/libsteamac_shader_store.dylib', runtime_only=True)

# go version -m describes the exact binary (including versions other than the current
# module graph). Download each module to an isolated, persistent cache, never a guess.
goenv = dict(os.environ, GOMODCACHE=str(cache), GOWORK='off')
for binary in ('gvproxy', 'desync'):
    location = res + '/' + binary
    lines = run('go', 'version', '-m', str(bindir / binary)).splitlines()
    go_version = lines[0].split()[-1]
    if not re.fullmatch(r'go[0-9]+\.[0-9]+(?:\.[0-9]+)?', go_version):
        raise RuntimeError(f'{binary}: unknown embedded Go toolchain version: {go_version}')
    add('go-runtime-' + binary, go_version, 'BSD-3-Clause', location,
        'https://github.com/golang/go/tree/' + go_version,
        [('LICENSE', pinned_text('go-' + go_version + '-LICENSE',
          'https://raw.githubusercontent.com/golang/go/' + go_version + '/LICENSE'))])
    modules = [line.strip().split() for line in lines if line.strip().startswith(('mod\t', 'dep\t'))]
    for kind, module, version, *remainder in modules:
        info = json.loads(run('go', 'mod', 'download', '-json', module + '@' + version, env=goenv, cwd=root))
        if info.get('Error'):
            raise RuntimeError(f'{module}@{version}: {info["Error"]}')
        path = Path(info['Dir'])
        docs = top_docs(path)
        # Some Go submodules inherit the parent repository's license. Go modules
        # omit parent files from their zip, so fetch the repository at the same
        # revision using the module source origin when there is no root license.
        if not docs:
            candidate = path.parent / 'LICENSE'
            if candidate.is_file():
                docs = [('LICENSE', candidate.read_bytes())]
        add('go-' + binary + '-' + module.replace('/', '__') + '-' + version,
            version, spdx(b'\n'.join(data for _, data in docs).decode('utf-8', 'replace')),
            location, (info.get('Origin') or {}).get('URL', 'https://' + module) +
            '/tree/' + (info.get('Origin') or {}).get('Hash', version), docs)
    counts[binary] = len(modules)
    print(f'{binary}: {len(modules)} modules / {len(modules)} go version -m modules')

config = {}
for line in (root / 'scripts/config.env').read_text().splitlines():
    match = re.match(r'^([A-Z][A-Z0-9_]*)=(.*)$', line)
    if match:
        config[match[1]] = match[2]
host_rust = re.search(r'^RUST_TOOLCHAIN=\$\{RUST_TOOLCHAIN:-([0-9.]+)\}',
                      krun_build, re.M)
if not host_rust:
    raise RuntimeError('missing pinned host libkrun Rust toolchain')
guest_rust = require(resources / 'steamac-layer.img.rustc-version').read_text().strip()
if not re.fullmatch(r'[0-9]+\.[0-9]+\.[0-9]+', guest_rust):
    raise RuntimeError(f'invalid guest Rust toolchain version: {guest_rust}')
for kind, version, location in (
    ('host', host_rust.group(1), krun_location),
    ('guest', guest_rust, res + '/steamac-layer.img:/usr/lib/steamac/fx-progress-agent')):
    url = 'https://github.com/rust-lang/rust/tree/' + version
    add('rust-runtime-' + kind, version, 'Apache-2.0 OR MIT', location, url,
        [(license, pinned_text('rust-' + version + '-' + license,
          'https://raw.githubusercontent.com/rust-lang/rust/' + version + '/' + license))
         for license in ('LICENSE-APACHE', 'LICENSE-MIT')])
image = res + '/Image'
init = res + '/initramfs.cpio.gz'
layer = res + '/steamac-layer.img'
kernel_version = '7.2.9'
archive('linux-kernel', kernel_version, 'GPL-2.0-only WITH Linux-syscall-note', image,
        'https://cdn.kernel.org/pub/linux/kernel/v7.x/linux-' + kernel_version + '.tar.xz',
        root / f'work/cache/kernel/linux-{kernel_version}.tar.xz', ('COPYING', 'LICENSES/exceptions/Linux-syscall-note', 'LICENSES/preferred/GPL-2.0'))
# Use the package metadata recorded when the BusyBox binary was copied into the initramfs.
busybox_version = require(resources / 'initramfs.cpio.gz.busybox-version').read_text().strip()
if not busybox_version:
    raise RuntimeError('missing BusyBox package version in initramfs.cpio.gz.busybox-version')
busybox_copyright = require(resources / 'initramfs.cpio.gz.busybox-copyright')
add('busybox-static', busybox_version, 'GPL-2.0-only', init + ':/bin/busybox',
    'https://sources.debian.org/src/busybox/',
    [('copyright', busybox_copyright.read_bytes()),
     ('GPL-2.0', require(stage / 'linux-kernel/LICENSES/preferred/GPL-2.0').read_bytes())])
archive('dosfstools', config['DOSFSTOOLS_VERSION'], 'GPL-3.0-or-later', init + ':/bin/{fsck.fat,mkfs.fat}',
        config['DOSFSTOOLS_URL'], root / f"work/cache/dosfstools/{config['DOSFSTOOLS_VERSION']}/dosfstools-{config['DOSFSTOOLS_VERSION']}.tar.gz",
        ('COPYING', 'LICENSE'))
archive('e2fsprogs', config['E2FSPROGS_VERSION'], 'GPL-2.0-only AND LGPL-2.0-only AND BSD-3-Clause AND LicenseRef-MIT-SIPB',
        init + ':/bin/mke2fs (static libext2fs/libuuid/libblkid/libcom_err)', config['E2FSPROGS_URL'],
        root / f"work/cache/e2fsprogs/{config['E2FSPROGS_VERSION']}/e2fsprogs-{config['E2FSPROGS_VERSION']}.tar.xz",
        ('NOTICE', 'debian/copyright', 'lib/uuid/COPYING'))
archive('btrfs-progs', config['BTRFSPROGS_VERSION'], 'GPL-2.0-only', init + ':/bin/btrfstune',
        config['BTRFSPROGS_URL'], root / f"work/cache/btrfs-progs/{config['BTRFSPROGS_VERSION']}/btrfs-progs-v{config['BTRFSPROGS_VERSION']}.tar.xz",
        ('COPYING', 'LICENSE'))
versions = {}
for line in (root / 'guest/mesa/versions.env').read_text().splitlines():
    match = re.match(r'^([A-Z][A-Z0-9_]*)=(.*)$', line)
    if match:
        versions[match[1]] = match[2]
add('Mesa', versions['MESA_COMMIT'], 'MIT', layer + ':/usr/lib and /usr/share/guestos/fex-mesa',
    versions['MESA_URL'], [('license.rst', pinned_text(
        'mesa-' + versions['MESA_COMMIT'] + '-license.rst',
        'https://gitlab.freedesktop.org/mesa/mesa/-/raw/' + versions['MESA_COMMIT'] + '/docs/license.rst'))])
client_raw = client_repo.replace('https://github.com/', 'https://raw.githubusercontent.com/', 1)
neptune_layer = layer + ':/usr/lib/steamac/neptune-payload'
add('Neptune-guest', client_pin, 'MIT AND Apache-2.0', neptune_layer,
    client_repo + '/tree/' + client_pin,
    neptune_docs + [(p, pinned_text(f'neptune-client-{client_pin}-{Path(p).name}', f'{client_raw}/{client_pin}/{p}'))
                    for p in ('docs/license.rst', 'licenses/MIT', 'licenses/Apache-2.0')])

# The guest Windows DLLs include CRT startup and compiler runtime code. Read the
# actual toolchain's notices, including when a local build chose an override.
toolchain = require(root / 'guest/neptune/toolchains.sh').read_text()
mingw_match = re.search(r'^LLVM_MINGW_VERSION=([0-9]+)$', toolchain, re.M)
if not mingw_match:
    raise RuntimeError('missing pinned Neptune LLVM-MinGW release')
mingw_version = mingw_match.group(1)
mingw_name = f'llvm-mingw-{mingw_version}-ucrt-macos-universal'
default_mingw = root / 'work/cache/toolchains' / mingw_name
mingw = Path(os.environ.get('LLVM_MINGW') or default_mingw)
mingw_url = f'https://github.com/mstorsjo/llvm-mingw/releases/download/{mingw_version}/{mingw_name}.tar.xz'
llvm_version, llvm_url = mingw_version, mingw_url
if mingw.resolve() != default_mingw.resolve():
    llvm_version = run(str(mingw / 'bin/x86_64-w64-mingw32-clang'), '--version').splitlines()[0]
    llvm_url = 'https://github.com/llvm/llvm-project'
    mingw_version = 'toolchain override: ' + llvm_version
    mingw_url = 'https://github.com/mingw-w64/mingw-w64'
pe_location = f'{neptune_layer}/x86_64-windows/*.dll, {neptune_layer}/aarch64-windows/nptunix.dll'
add('Neptune-guest-LLVM', llvm_version, 'Apache-2.0 WITH LLVM-exception', pe_location, llvm_url,
    [('LICENSE.TXT', require(mingw / 'LICENSE.TXT').read_bytes())])
mingw_docs = mingw / 'x86_64-w64-mingw32/share/mingw32'
add('Neptune-guest-MinGW-w64', mingw_version, None, pe_location, mingw_url,
    [(p, require(mingw_docs / p).read_bytes())
     for p in ('COPYING', 'COPYING.MinGW-w64.txt', 'COPYING.MinGW-w64-runtime.txt')])
if dxmt_guest:
    dxmt_location = layer + ':/usr/lib/steamac/dxmt/'
    dlls = ', '.join(f'{dxmt_location}{a}-windows/{{d3d11,dxgi,d3d10core,winemetal}}.dll' for a in dxmt_arches)
    for a in dxmt_arches:
        for dll in ('d3d11', 'dxgi', 'd3d10core', 'winemetal'):
            require(dxmt_payload / f'{a}-windows' / (dll + '.dll'))
    archive('DXMT-guest', dxmt_pin['DXMT_FORK_COMMIT'], 'LGPL-2.1-or-later',
            dlls, dxmt_url, dxmt_tar, ('COPYING.LIB', 'LICENSE', 'LICENSE.OLD'))
    add('wmtr-guest', '2026', 'BSD-3-Clause AND LGPL-2.1-or-later',
        ', '.join(f'{dxmt_location}{a}-unix/winemetal.so' for a in dxmt_arches),
        'https://github.com/StonkGuy/steamac/tree/fex-eac/wmtr',
        wmtr_docs + [('COPYING.LIB', require(root / 'LICENSES/LGPL-2.1-only.txt').read_bytes())])
    dxmt_build = require(root / 'host/dxmt/build.sh').read_text()
    headers_commit = re.search(r'^DXHEADERS_COMMIT=([0-9a-f]{40})$', dxmt_build, re.M).group(1)
    archive('DXMT-mingw-directx-headers', headers_commit, 'LGPL-2.1-or-later', dlls,
            'https://github.com/misyltoad/mingw-directx-headers/tree/' + headers_commit,
            root / f'work/cache/dxmt/mingw-directx-headers-{headers_commit}.tar.gz',
            ('COPYING.MinGW-w64.txt',))
    if 'aarch64' in dxmt_arches:
        wine_url = re.search(r'^WINE_ARM64EC_SOURCE_URL=(https://\S+)$', dxmt_build, re.M).group(1)
        archive('Wine-winecrt0', '11.2', 'LGPL-2.1-or-later',
                dxmt_location + 'aarch64-windows/winemetal.dll', wine_url,
                root / 'work/cache/dxmt/wine-11.2.tar.xz', ('COPYING.LIB', 'LICENSE'))
own_docs = []
for filename in ('LICENSE', 'NOTICE'):
    path = root / filename
    if path.is_file():
        own_docs.append((filename, path.read_bytes()))
    else:
        print(f'warning: {path} not yet present; skipping', file=sys.stderr)
if own_docs:
    add('steamac', '2026', 'Apache-2.0', res + '/licenses',
        'https://github.com/fxgl/steamac', own_docs)

index = ['Third-party license notices for FX Steam Launcher',
         'Each listed directory contains the upstream license, copyright and notice files for this component.',
         'The SteamOS root filesystem acquired by the launcher is distributed separately by Valve.', '']
for name, version, license_id, location, url in sorted(entries):
    index += [f'{name} | {version} | {license_id}', f'  In bundle: {location}', f'  Source: {url}', f'  License texts: {name}/', '']
index += [f"Totals: {len(entries)} components; " + ', '.join(f'{k}{v}' for k, v in sorted(counts.items())), '']
(stage / 'THIRD-PARTY-NOTICES.txt').write_text('\n'.join(index))
old = out.with_name(out.name + '.previous')
if old.exists():
    shutil.rmtree(old)
if out.exists():
    out.rename(old)
stage.rename(out)
if old.exists():
    shutil.rmtree(old)
print(f'licenses: {len(entries)} components -> {out}')
PY
