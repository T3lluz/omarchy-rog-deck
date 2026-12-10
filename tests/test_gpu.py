"""bin/rog-deck's GPU switch: Hybrid and Dedicated through asusd's MUX only.

Run with: python3 -B -m unittest discover tests
"""

import importlib.util
import io
import os
import unittest
from contextlib import redirect_stdout
from importlib.machinery import SourceFileLoader
from unittest import mock

BIN = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "bin")

loader = SourceFileLoader("rog_deck_gpu", os.path.join(BIN, "rog-deck"))
spec = importlib.util.spec_from_loader("rog_deck_gpu", loader)
backend = importlib.util.module_from_spec(spec)
loader.exec_module(backend)


class Firmware:
    """asusd's armoury settings, with its shutdown queue."""

    def __init__(self, mux=1, disable=0, gfx="Hybrid", running="hybrid"):
        self.values = {"gpu_mux_mode": [mux, None], "dgpu_disable": [disable, None]}
        self.gfx = gfx
        self.running = running
        self.commands = []

    def attr(self, name):
        return tuple(self.values[name])

    def act(self, cmd, timeout=10):
        self.commands.append(cmd)
        name, value = cmd[3], int(cmd[4])
        current = self.values[name][0]
        self.values[name][1] = None if value == current else value
        return ""

    def patches(self):
        return [
            mock.patch.object(backend, "armoury_attr", self.attr),
            mock.patch.object(backend, "act", self.act),
            mock.patch.object(backend, "supergfx_mode", lambda: self.gfx),
            mock.patch.object(backend, "running_gpu_mode", lambda: self.running),
            mock.patch.object(backend, "nvidia_device", lambda: "/sys/bus/pci/devices/0000:01:00.0"),
        ]

    def __enter__(self):
        self._patches = self.patches()
        for p in self._patches:
            p.start()
        return self

    def __exit__(self, *exc):
        for p in self._patches:
            p.stop()


def quiet(fn, *args, **kwargs):
    with redirect_stdout(io.StringIO()):
        return fn(*args, **kwargs)


class GpuSwitch(unittest.TestCase):
    def test_offers_only_hybrid_and_dedicated(self):
        with Firmware():
            self.assertEqual(backend.gpu_status()["modes"], ["hybrid", "dedicated"])

    def test_dedicated_queues_the_mux_and_nothing_else(self):
        with Firmware() as fw:
            quiet(backend.gpu_set, "dedicated")
            self.assertEqual(fw.commands, [["asusctl", "armoury", "set", "gpu_mux_mode", "0"]])
            info = backend.gpu_status()
            self.assertEqual((info["mode"], info["next"], info["restart"]), ("hybrid", "dedicated", True))

    def test_picking_the_running_mode_cancels_a_queued_switch(self):
        with Firmware() as fw:
            quiet(backend.gpu_set, "dedicated")
            quiet(backend.gpu_set, "hybrid")
            self.assertEqual(fw.values["gpu_mux_mode"], [1, None])
            self.assertFalse(backend.gpu_status()["restart"])

    def test_integrated_is_never_offered_or_written(self):
        with Firmware(gfx="Integrated", running="integrated") as fw:
            self.assertEqual(backend.gpu_status()["modes"], [])
            with self.assertRaises(backend.Failure) as caught:
                quiet(backend.gpu_set, "dedicated")
            self.assertIn("Omarchy menu", str(caught.exception))
            self.assertEqual(fw.commands, [])
        self.assertNotIn("integrated", backend.GPU_MODES)

    def test_no_mux_no_switch(self):
        with Firmware() as fw:
            fw.values["gpu_mux_mode"] = [None, None]
            self.assertEqual(backend.gpu_status()["modes"], [])

    def test_restart_goes_through_omarchy(self):
        with Firmware(), mock.patch.object(backend.subprocess, "Popen") as popen, \
                mock.patch.object(backend.os, "access", return_value=True):
            quiet(backend.gpu_set, "dedicated", restart=True)
            cmd = popen.call_args[0][0]
            self.assertEqual(cmd[1:], ["reboot"])
            self.assertTrue(cmd[0].endswith("/bin/omarchy-system"))


if __name__ == "__main__":
    unittest.main()
