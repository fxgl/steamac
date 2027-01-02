#!/usr/bin/env python3
"""guest/layer/usr/lib/steamac/steam-gpu-features with a stub vulkaninfo.

Run with: python3 scripts/test/steam-gpu-features.py
"""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "guest/layer/usr/lib/steamac/steam-gpu-features"
ALL = "rootwait steamac.sm66=1 steamac.fl12_1=1 steamac.discrete_gpu=1"
ATOMICS = ["shaderBufferInt64Atomics", "shaderImageInt64Atomics", "shaderInt8"]
LEVEL = ["logicOp", "sparseBinding", "sparseResidencyAliased", "sparseResidencyBuffer", "sparseResidencyImage2D",
         "shaderResourceResidency", "shaderResourceMinLod", "fragmentShaderPixelInterlock", "fragmentShaderSampleInterlock"]
SM66 = ["VKD3D_SHADER_MODEL=6_6", "VKD3D_DISABLE_EXTENSIONS="]
FL121 = ["VKD3D_FEATURE_LEVEL=12_1"]
DISCRETE = ["STEAMAC_DISCRETE_GPU=1"]


class GpuFeaturesTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="steamac-gpu-test-")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        (self.root / "bin").mkdir()
        self.stub("timeout", 'shift 3\nexec "$@"')

    def stub(self, name, body):
        path = self.root / "bin" / name
        path.write_text("#!/bin/sh\n" + body + "\n")
        path.chmod(0o755)

    def run_script(self, cmdline, features):
        """features None: vulkaninfo fails. The software device always has everything."""
        def device(index, driver, present):
            return [f"GPU{index}:", f"  driverID = {driver}"] + [
                f"  {name} = {'true' if name in present else 'false'}" for name in ATOMICS + LEVEL]
        if features is None:
            self.stub("vulkaninfo", "exit 1")
        else:
            out = self.root / "out"
            out.write_text("\n".join(device(0, "DRIVER_ID_MESA_LLVMPIPE", ATOMICS + LEVEL)
                                     + device(1, "DRIVER_ID_MESA_VENUS", features)) + "\n")
            self.stub("vulkaninfo", f'echo x >> "{self.root}/calls"\ncat "{out}"')
        (self.root / "cmdline").write_text(cmdline + "\n")
        env = dict(os.environ, PATH=f"{self.root}/bin:{os.environ['PATH']}", XDG_RUNTIME_DIR=str(self.root / "run"),
                   STEAMAC_CMDLINE=str(self.root / "cmdline"))
        subprocess.run([sys.executable, "-B", str(SCRIPT)], env=env, check=True, capture_output=True)
        return (self.root / "run/steamac/gpu-features.env").read_text().split("\n")[:-1]

    def test_each_claim_needs_its_features(self):
        self.assertEqual(self.run_script(ALL, ATOMICS + LEVEL), SM66 + FL121 + DISCRETE)
        # M1: no 64-bit atomics
        self.assertEqual(self.run_script(ALL, LEVEL), FL121 + DISCRETE)
        # MoltenVK: no sparse resources or interlock. The override would claim tiled resources.
        self.assertEqual(self.run_script(ALL, ["logicOp"]), DISCRETE)
        for name in LEVEL:
            self.assertNotIn(FL121[0], self.run_script(ALL, [f for f in LEVEL if f != name]))

    def test_switches(self):
        everything = ATOMICS + LEVEL
        self.assertEqual(self.run_script("steamac.sm66=1 steamac.fl12_1=0 steamac.discrete_gpu=0", everything), SM66)
        self.assertEqual(self.run_script("steamac.sm66=0 steamac.fl12_1=1 steamac.discrete_gpu=0", everything), FL121)
        (self.root / "calls").unlink()
        self.assertEqual(self.run_script("steamac.discrete_gpu=1 xsteamac.sm66=1 steamac.sm66=10", everything), DISCRETE)
        self.assertEqual(self.run_script("rootwait", everything), [])
        self.assertFalse((self.root / "calls").exists(), "no probe without a claim that needs one")

    def test_failed_probe_claims_nothing_it_cannot_check(self):
        self.assertEqual(self.run_script(ALL, None), DISCRETE)

    def test_service_reads_the_file(self):
        unit = (ROOT / "guest/layer/usr/lib/systemd/user/steam.service.d/50-steamac.conf").read_text()
        self.assertIn("\nEnvironmentFile=-%t/steamac/gpu-features.env\n", unit)
        self.assertIn("\nExecStartPre=-/usr/lib/steamac/steam-gpu-features\n", unit)


if __name__ == "__main__":
    unittest.main()
