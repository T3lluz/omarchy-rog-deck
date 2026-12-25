"""bin/rog-deck's GPU switch: the MUX through asusd, and Integrated through
Cardwire, set up only for the next boot.

Run with: python3 -B -m unittest discover tests
"""

import glob
import importlib.util
import io
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from importlib.machinery import SourceFileLoader
from unittest import mock

BIN = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "bin")

loader = SourceFileLoader("rog_deck_gpu", os.path.join(BIN, "rog-deck"))
spec = importlib.util.spec_from_loader("rog_deck_gpu", loader)
backend = importlib.util.module_from_spec(spec)
loader.exec_module(backend)

NVIDIA = "/sys/bus/pci/devices/0000:01:00.0"
HELPER = os.path.join(BIN, "rog-deck-integrated")
LDCONF = "/etc/ld.so.conf.d/00-rog-deck-integrated.conf"
VULKAN = "/etc/vulkan/loader_settings.d/vk_loader_settings.json"


class Laptop:
    """asusd's armoury settings with its shutdown queue, and Cardwire's unit."""

    def __init__(self, mux=1, disable=0, disable_queued=None, gfx="Hybrid", running="hybrid",
                 cardwire=None, installed=True, cancel=False, bpf=True):
        self.values = {"gpu_mux_mode": [mux, None], "dgpu_disable": [disable, disable_queued]}
        self.gfx = gfx
        self.running = running
        self.installed = installed
        self.cancel = cancel
        self.bpf = bpf
        self.cardwire = {"installed": installed, "next": False, "failed": False, **(cardwire or {})}
        self.commands = []

    def attr(self, name):
        return tuple(self.values[name])

    def act(self, cmd, timeout=10):
        self.commands.append(cmd)
        name, value = cmd[3], int(cmd[4])
        current = self.values[name][0]
        self.values[name][1] = None if value == current else value
        return ""

    def root(self, script, args, what):
        if self.cancel:
            backend.fail("%s cancelled: no permission" % what)
        self.commands.append(["root", args[0], args[2]])
        self.cardwire.update(next=args[0] == "on", failed=False)

    def __enter__(self):
        self._patches = [
            mock.patch.object(backend, "armoury_attr", self.attr),
            mock.patch.object(backend, "act", self.act),
            mock.patch.object(backend, "root_script", self.root),
            mock.patch.object(backend, "supergfx_mode", lambda: self.gfx),
            mock.patch.object(backend, "running_gpu_mode", lambda: self.running),
            mock.patch.object(backend, "nvidia_device", lambda: None if self.running == "integrated" else NVIDIA),
            mock.patch.object(backend, "nvidia_ports", lambda: (["HDMI"], [])),
            mock.patch.object(backend, "cardwire_state", lambda: dict(self.cardwire)),
            mock.patch.object(backend, "cardwire_supported", lambda: self.bpf),
            mock.patch.object(backend, "other_gpu", lambda: True),
        ]
        for p in self._patches:
            p.start()
        return self

    def __exit__(self, *exc):
        for p in self._patches:
            p.stop()


def quiet(fn, *args, **kwargs):
    with redirect_stdout(io.StringIO()):
        return fn(*args, **kwargs)


class Mux(unittest.TestCase):
    def test_dedicated_queues_the_mux_and_nothing_else(self):
        with Laptop() as fw:
            quiet(backend.gpu_set, "dedicated")
            self.assertEqual(fw.commands, [["asusctl", "armoury", "set", "gpu_mux_mode", "0"]])
            info = backend.gpu_status()
            self.assertEqual((info["mode"], info["next"], info["restart"]), ("hybrid", "dedicated", True))

    def test_picking_the_running_mode_cancels_a_queued_switch(self):
        with Laptop() as fw:
            quiet(backend.gpu_set, "dedicated")
            quiet(backend.gpu_set, "hybrid")
            self.assertEqual(fw.values["gpu_mux_mode"], [1, None])
            self.assertFalse(backend.gpu_status()["restart"])

    def test_no_mux_leaves_integrated_and_hybrid(self):
        with Laptop(mux=None) as fw:
            self.assertEqual(backend.gpu_status()["modes"], ["integrated", "hybrid"])
            quiet(backend.gpu_set, "integrated")
            self.assertEqual(fw.commands, [["root", "on", ""]])

    def test_restart_goes_through_omarchy(self):
        with Laptop(), mock.patch.object(backend.subprocess, "Popen") as popen, \
                mock.patch.object(backend.os, "access", return_value=True):
            quiet(backend.gpu_set, "dedicated", restart=True)
            cmd = popen.call_args[0][0]
            self.assertEqual(cmd[1:], ["reboot"])
            self.assertTrue(cmd[0].endswith("/bin/omarchy-system"))


class Integrated(unittest.TestCase):
    def test_hybrid_to_integrated_only_sets_up_cardwire(self):
        with Laptop() as fw:
            self.assertEqual(backend.gpu_status()["modes"], ["integrated", "hybrid", "dedicated"])
            quiet(backend.gpu_set, "integrated")
            self.assertEqual(fw.commands, [["root", "on", ""]])
            info = backend.gpu_status()
            self.assertEqual((info["mode"], info["next"], info["restart"]), ("hybrid", "integrated", True))

    def test_picking_it_twice_asks_for_the_password_once(self):
        with Laptop() as fw:
            quiet(backend.gpu_set, "integrated")
            quiet(backend.gpu_set, "integrated")
            self.assertEqual(len(fw.commands), 1)

    def test_picking_hybrid_cancels_it(self):
        with Laptop() as fw:
            quiet(backend.gpu_set, "integrated")
            quiet(backend.gpu_set, "hybrid")
            self.assertEqual(fw.commands[-1], ["root", "off", ""])
            self.assertFalse(backend.gpu_status()["restart"])

    def test_dedicated_and_integrated_switch_straight_across(self):
        with Laptop(mux=0, running="dedicated") as fw:
            quiet(backend.gpu_set, "integrated")
            self.assertEqual(fw.commands, [["root", "on", ""], ["asusctl", "armoury", "set", "gpu_mux_mode", "1"]])
        with Laptop(running="integrated", cardwire={"next": True}) as fw:
            quiet(backend.gpu_set, "dedicated")
            self.assertEqual(fw.commands, [["root", "off", ""], ["asusctl", "armoury", "set", "gpu_mux_mode", "0"]])

    def test_a_cancelled_password_changes_nothing_and_never_restarts(self):
        with Laptop(mux=0, running="dedicated", cancel=True) as fw, \
                mock.patch.object(backend, "gpu_restart") as restart:
            with self.assertRaises(backend.Failure):
                quiet(backend.gpu_set, "integrated", restart=True)
            self.assertEqual(fw.commands, [])
            self.assertEqual(fw.values["gpu_mux_mode"], [0, None])
            restart.assert_not_called()

    def test_it_says_what_is_missing(self):
        with Laptop(installed=False) as fw:
            info = backend.gpu_status()
            self.assertIn("integrated", info["modes"])
            self.assertTrue(info["needsSetup"])
            with self.assertRaises(backend.Failure) as caught:
                quiet(backend.gpu_set, "integrated")
            self.assertIn("cardwire-bin", str(caught.exception))
            self.assertEqual(fw.commands, [])

    def test_not_offered_where_cardwire_cannot_run(self):
        with Laptop(installed=False, bpf=False):
            self.assertEqual(backend.gpu_status()["modes"], ["hybrid", "dedicated"])

    def test_a_failed_start_is_hybrid_and_can_be_cleared_or_tried_again(self):
        with Laptop(cardwire={"failed": True}) as fw:
            info = backend.gpu_status()
            self.assertEqual((info["mode"], info["next"], info["failed"]), ("hybrid", "hybrid", True))
            quiet(backend.gpu_set, "hybrid")
            self.assertEqual(fw.commands, [["root", "off", "reset"]])
        with Laptop(cardwire={"failed": True}) as fw:
            quiet(backend.gpu_set, "integrated")
            self.assertEqual(fw.commands, [["root", "on", "reset"]])

    def test_a_queued_firmware_switch_off_is_dropped(self):
        # asusd would write it with the NVIDIA driver loaded and hang the restart.
        for target in backend.GPU_MODES:
            with Laptop(disable_queued=1) as fw:
                quiet(backend.gpu_set, target)
                self.assertIn(["asusctl", "armoury", "set", "dgpu_disable", "0"], fw.commands)
                self.assertEqual(fw.values["dgpu_disable"], [0, None])

    def test_never_switches_the_card_off_itself(self):
        with open(os.path.join(BIN, "rog-deck")) as f:
            source = f.read()
        self.assertNotRegex(source, r'"dgpu_disable", "1"')
        self.assertNotRegex(source, r"rmmod|modprobe -r|/remove\b")

    def test_someone_elses_integrated_is_left_alone(self):
        for laptop, says in ((Laptop(gfx="Integrated", running="integrated"), "Omarchy menu"),
                             (Laptop(disable=1, running="integrated"), "dgpu_disable 0")):
            with laptop as fw:
                self.assertEqual(backend.gpu_status()["modes"], [])
                with self.assertRaises(backend.Failure) as caught:
                    quiet(backend.gpu_set, "dedicated")
                self.assertIn(says, str(caught.exception))
                self.assertEqual(fw.commands, [])


class CardwireState(unittest.TestCase):
    """What `next` and `failed` read from systemd and Cardwire's D-Bus."""

    def state(self, active="inactive", mode=None, enabled=True, ours=True, installed=True):
        exists = {backend.CARDWIRE_BIN: installed, backend.CARDWIRE_DROPIN: ours}
        reply = None if mode is None else {"type": "u", "data": mode}
        with mock.patch.object(backend.os.path, "exists", lambda p: exists[p]), \
                mock.patch.object(backend.os.path, "lexists", lambda p: enabled), \
                mock.patch.object(backend, "run", lambda cmd, timeout=3: active + "\n"), \
                mock.patch.object(backend, "busctl", lambda *a: reply):
            got = backend.cardwire_state()
        return got["next"], got["failed"]

    def test_states(self):
        self.assertEqual(self.state(enabled=False), (False, False))
        self.assertEqual(self.state(installed=False), (False, False))
        self.assertEqual(self.state(), (True, False), "set up, waiting on the restart")
        self.assertEqual(self.state("active", 0), (True, False), "running")
        self.assertEqual(self.state("active", 3), (True, False), "Smart hides the card too")
        self.assertEqual(self.state("failed"), (False, True))
        self.assertEqual(self.state("active", 1), (False, True), "Cardwire fell back to Hybrid")
        self.assertEqual(self.state("active", 1, ours=False), (False, False), "the user's own Hybrid")


class HiddenCard(unittest.TestCase):
    """On a locked-down kernel (Omarchy's) Cardwire can't take the card's name
    out of a folder listing; it is still there, with nothing readable in it."""

    AMD = "/sys/bus/pci/devices/0000:75:00.0"

    def look(self, power):
        files = {self.AMD + "/vendor": "0x1002", self.AMD + "/class": "0x030000"}
        with mock.patch.object(backend.glob, "glob", lambda p: [NVIDIA, self.AMD] if "/pci/" in p else []), \
                mock.patch.object(backend, "read", files.get), \
                mock.patch.object(backend.os.path, "lexists", lambda p: True), \
                mock.patch.object(backend, "cardwire_power", lambda: power):
            return backend.running_gpu_mode(), backend.dgpu_status()["state"], backend.nvidia_ports()

    def test_a_name_with_nothing_behind_it_is_integrated(self):
        self.assertEqual(self.look("D3cold"), ("integrated", "absent", ([], [])))

    def test_a_card_that_stays_powered_is_not_called_off(self):
        self.assertEqual(self.look("D0")[1], "active")


class RootScript(unittest.TestCase):
    """The script itself, against a scratch root with a systemctl that only logs."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = self.tmp.name
        self.log = os.path.join(self.root, "log")
        tools = os.path.join(self.root, "tools")
        os.makedirs(tools)
        for name, prefix in (("systemctl", ""), ("ldconfig", "ldconfig ")):
            with open(os.path.join(tools, name), "w") as f:
                f.write('#!/bin/sh\necho "%s$*" >> "%s"\n' % (prefix, self.log))
            os.chmod(os.path.join(tools, name), 0o755)
        self.env = {"PATH": tools + ":" + os.environ["PATH"]}
        self.script = re.sub(r"(?<![\w$\"/])/(etc|var|usr/local)/", self.root + r"/\1/", backend.CARDWIRE_SCRIPT)

    def tearDown(self):
        self.tmp.cleanup()

    def go(self, *args):
        args += (HELPER,) if args[0] == "on" else ()
        subprocess.run(["/bin/sh", "-c", self.script, "rog-deck", *args], check=True, env=self.env)
        with open(self.log) as f:
            lines = f.read().splitlines()
        os.remove(self.log)
        return lines

    def read(self, path):
        with open(self.root + path) as f:
            return f.read()

    def test_on_prepares_the_next_boot_without_starting_anything(self):
        calls = self.go("on", backend.CARDWIRE_DROPIN_TEXT, "")
        self.assertEqual(calls, ["daemon-reload", "enable cardwired.service"])
        self.assertEqual(json.loads(self.read("/var/lib/cardwire/mode.json")), {"mode": "integrated"})
        self.assertEqual(self.read("/etc/cardwire/cardwire.toml"), "experimental_nvidia_block = true\n")
        self.assertEqual(self.read(backend.CARDWIRE_DROPIN), backend.CARDWIRE_DROPIN_TEXT)

    def test_off_leaves_hybrid_as_it_was(self):
        self.go("on", backend.CARDWIRE_DROPIN_TEXT, "")
        calls = self.go("off", "", "")
        self.assertEqual(calls, ["disable cardwired.service", "ldconfig -X", "daemon-reload"], "a running Cardwire is never stopped mid-session")
        for path in ("/usr/local/libexec/rog-deck-integrated", LDCONF, VULKAN):
            self.assertFalse(os.path.lexists(self.root + path), path)
        self.assertFalse(os.path.exists(os.path.dirname(self.root + backend.CARDWIRE_DROPIN)))
        self.assertEqual(json.loads(self.read("/var/lib/cardwire/mode.json")), {"mode": "hybrid"})

    def test_it_keeps_a_cardwire_config_already_there(self):
        os.makedirs(self.root + "/etc/cardwire")
        with open(self.root + "/etc/cardwire/cardwire.toml", "w") as f:
            f.write("battery_auto_switch = true\n")
        self.go("on", backend.CARDWIRE_DROPIN_TEXT, "")
        self.assertEqual(self.read("/etc/cardwire/cardwire.toml"), "battery_auto_switch = true\n")

    def test_the_aliases_only_ever_point_into_run(self):
        # /run is empty after a restart, so a crash can't carry them into Hybrid.
        self.go("on", backend.CARDWIRE_DROPIN_TEXT, "")
        self.assertEqual(self.read(LDCONF), "/run/rog-deck-integrated/lib\n/run/rog-deck-integrated/lib32\n")
        self.assertEqual(os.readlink(self.root + VULKAN), "/run/rog-deck-integrated/vk_loader_settings.json")
        self.assertTrue(os.access(self.root + "/usr/local/libexec/rog-deck-integrated", os.X_OK))
        self.assertIn("ExecStartPost=-+/usr/local/libexec/rog-deck-integrated", backend.CARDWIRE_DROPIN_TEXT)

    def test_someones_own_vulkan_settings_stay(self):
        os.makedirs(os.path.dirname(self.root + VULKAN))
        with open(self.root + VULKAN, "w") as f:
            f.write("{}")
        self.go("on", backend.CARDWIRE_DROPIN_TEXT, "")
        self.go("off", "", "")
        self.assertEqual(self.read(VULKAN), "{}")

    def test_reset_clears_a_failed_start(self):
        self.assertIn("reset-failed cardwired.service", self.go("on", backend.CARDWIRE_DROPIN_TEXT, "reset"))

    def test_the_dropin_hides_the_card_before_the_desktop_or_not_at_all(self):
        text = backend.CARDWIRE_DROPIN_TEXT
        self.assertIn("Before=display-manager.service greetd.service", text)
        self.assertIn("Restart=no", text)


class Aliases(unittest.TestCase):
    """bin/rog-deck-integrated against a scratch /run, with Cardwire's answer faked."""

    def go(self, mode):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root, tools = self.tmp.name, os.path.join(self.tmp.name, "tools")
        os.makedirs(tools)
        for name, body in (("busctl", 'echo "%s"' % mode if mode else "exit 1"), ("sleep", ":"),
                           ("ldconfig", 'echo "$*" > "%s/ldconfig"' % root)):
            with open(os.path.join(tools, name), "w") as f:
                f.write("#!/bin/sh\n%s\n" % body)
            os.chmod(os.path.join(tools, name), 0o755)
        with open(HELPER) as f:
            script = f.read().replace("run=/run/", "run=%s/run/" % root)
        subprocess.run(["/bin/sh", "-c", script], check=True, env={"PATH": tools + ":" + os.environ["PATH"]})
        return os.path.join(root, "run", "rog-deck-integrated")

    def test_nothing_happens_outside_integrated(self):
        for mode in ("u 1", "u 3", ""):
            self.assertFalse(os.path.exists(self.go(mode)), mode)
            self.assertFalse(os.path.exists(self.tmp.name + "/ldconfig"), mode)

    @unittest.skipUnless(shutil.which("ld") and os.path.exists("/usr/lib/libGLX_mesa.so.0"), "needs ld and Mesa")
    def test_the_nvidia_names_lead_to_mesa(self):
        run = self.go("u 0")
        for name, entry in (("libGLX_nvidia.so.0", "__glx_Main"), ("libEGL_nvidia.so.0", "__egl_Main")):
            code = "import ctypes; getattr(ctypes.CDLL(%r), %r); print(open('/proc/self/maps').read())" % (run + "/lib/" + name, entry)
            maps = subprocess.run([sys.executable, "-c", code], capture_output=True, text=True, check=True).stdout
            self.assertIn(name[:6] + "_mesa", maps)
        self.assertTrue(os.path.exists(self.tmp.name + "/ldconfig"))

    @unittest.skipUnless(glob.glob("/usr/share/vulkan/icd.d/*.json"), "needs a Vulkan driver")
    def test_vulkan_gets_every_driver_but_nvidias(self):
        with open(self.go("u 0") + "/vk_loader_settings.json") as f:
            settings = json.load(f)["settings"]
        paths = [d["path"] for d in settings["additional_drivers"]]
        self.assertTrue(paths and settings["additional_drivers_use_exclusively"])
        self.assertFalse([p for p in paths if "nvidia" in p])


if __name__ == "__main__":
    unittest.main()
