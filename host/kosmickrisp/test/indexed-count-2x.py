#!/usr/bin/env python3
"""Usage: indexed-count-2x.py <private KosmicKrisp dylib>"""
import json
import os
from pathlib import Path
import resource
import subprocess
import sys
import tempfile

if len(sys.argv) != 2:
    sys.exit(__doc__)
driver = Path(sys.argv[1]).resolve(strict=True)
loader = Path(subprocess.check_output(["brew", "--prefix", "vulkan-loader"], text=True).strip())
headers = Path(subprocess.check_output(["brew", "--prefix", "vulkan-headers"], text=True).strip())
resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
with tempfile.TemporaryDirectory(prefix="kk-indexed-count-2x-") as directory:
    scratch = Path(directory)
    shaders = {
        "vert": """#version 450
const vec2 positions[3] = vec2[](vec2(-1, -1), vec2(1, -1), vec2(-1, 1));
void main() { gl_Position = vec4(positions[gl_VertexIndex], 0, 1); }
""",
        "frag": """#version 450
layout(location = 0) out vec4 color;
void main() { color = vec4(1); }
""",
    }
    for stage, source in shaders.items():
        shader = scratch / f"indexed_count_2x.{stage}"
        shader.write_text(source)
        subprocess.run(["glslangValidator", "-V", "--quiet", "-x", str(shader),
                        "-o", str(shader.with_suffix(f".{stage}.inc"))], check=True)
    binary = scratch / "indexed_count_2x"
    subprocess.run(["xcrun", "clang", "-std=c11", "-Wall", "-Wextra", "-Werror",
                    "-Wno-missing-field-initializers", "-O1", f"-I{headers / 'include'}",
                    f"-I{scratch}", str(Path(__file__).with_name("indexed_count_2x.c")),
                    f"-L{loader / 'lib'}", "-lvulkan", f"-Wl,-rpath,{loader / 'lib'}",
                    "-o", str(binary)], check=True)
    icd = scratch / "kosmickrisp_icd.json"
    icd.write_text(json.dumps({"file_format_version": "1.0.1", "ICD": {
        "library_path": str(driver), "api_version": "1.4.0"}}))
    environment = dict(os.environ, VK_DRIVER_FILES=str(icd), VK_INSTANCE_LAYERS="",
                       VK_LOADER_LAYERS_DISABLE="~all~", MTL_DEBUG_LAYER="1",
                       MTL_DEBUG_LAYER_ERROR_MODE="assert", MESA_KK_ASYNC_DRAWS="0")
    subprocess.run([str(binary)], env=environment, timeout=30, check=True)
