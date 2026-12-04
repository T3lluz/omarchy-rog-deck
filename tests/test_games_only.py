"""bin/rog-deck's games-only Hybrid: the session hides NVIDIA's Vulkan driver
and the game launchers unset that again.

Run with: python3 -B -m unittest discover tests
"""

import importlib.util
import os
import tempfile
import time
import unittest
from importlib.machinery import SourceFileLoader
from unittest import mock

BIN = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "bin")

loader = SourceFileLoader("rog_deck_games", os.path.join(BIN, "rog-deck"))
spec = importlib.util.spec_from_loader("rog_deck_games", loader)
backend = importlib.util.module_from_spec(spec)
loader.exec_module(backend)

STEAM = """[Desktop Entry]
Name=Steam
Exec=/usr/bin/steam %U
Type=Application

[Desktop Action Store]
Name=Store
Exec=/usr/bin/steam steam://store
"""


class GamesOnly(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        root = self.dir.name
        self.system = os.path.join(root, "usr", "share")
        os.makedirs(os.path.join(self.system, "applications"))
        self.apps = os.path.join(root, "home", "applications")
        self.env = os.path.join(root, "config", "environment.d", "60-rog-deck-games-only.conf")
        patches = [
            mock.patch.object(backend, "DATA_HOME", os.path.join(root, "home")),
            mock.patch.object(backend, "GAMES_ONLY_ENV", self.env),
            mock.patch.dict(os.environ, {"XDG_DATA_DIRS": self.system}),
        ]
        for p in patches:
            p.start()
            self.addCleanup(p.stop)

    def tearDown(self):
        self.dir.cleanup()

    def system_entry(self, name, text):
        path = os.path.join(self.system, "applications", name)
        with open(path, "w") as f:
            f.write(text)
        return path

    def user_entry(self, name):
        with open(os.path.join(self.apps, name)) as f:
            return f.read()

    def test_hybrid_writes_the_environment_and_frees_the_launchers(self):
        source = self.system_entry("steam.desktop", STEAM)
        self.assertEqual(backend.games_only("hybrid")["set"], True)
        with open(self.env) as f:
            self.assertIn("VK_LOADER_DRIVERS_DISABLE=*nvidia*\n", f.read())
        text = self.user_entry("steam.desktop")
        self.assertIn("Exec=env -u VK_LOADER_DRIVERS_DISABLE /usr/bin/steam %U\n", text)
        self.assertIn("Exec=env -u VK_LOADER_DRIVERS_DISABLE /usr/bin/steam steam://store\n", text)
        self.assertIn("[Desktop Entry]\nX-ROG-Deck-Source=%s\n" % source, text)

    def test_dedicated_removes_the_environment_only(self):
        self.system_entry("steam.desktop", STEAM)
        backend.games_only("hybrid")
        backend.games_only("dedicated")
        self.assertFalse(os.path.exists(self.env))
        self.assertIn("env -u VK_LOADER_DRIVERS_DISABLE", self.user_entry("steam.desktop"),
                      "unsetting a variable nobody set is harmless, so launchers stay as they are")

    def test_patches_the_users_own_entry_in_place(self):
        os.makedirs(self.apps)
        with open(os.path.join(self.apps, "steam.desktop"), "w") as f:
            f.write("[Desktop Entry]\nExec=env GDK_SCALE=1 /usr/bin/steam %U\n")
        self.system_entry("steam.desktop", STEAM)
        backend.games_only("hybrid")
        self.assertEqual(self.user_entry("steam.desktop"),
                         "[Desktop Entry]\nExec=env -u VK_LOADER_DRIVERS_DISABLE env GDK_SCALE=1 /usr/bin/steam %U\n")

    def test_runs_twice_without_stacking(self):
        self.system_entry("steam.desktop", STEAM)
        backend.games_only("hybrid")
        first = self.user_entry("steam.desktop")
        backend.games_only("hybrid")
        self.assertEqual(self.user_entry("steam.desktop"), first)

    def test_copies_again_when_the_package_updates_the_original(self):
        source = self.system_entry("steam.desktop", STEAM)
        backend.games_only("hybrid")
        later = time.time() + 10
        with open(source, "w") as f:
            f.write(STEAM.replace("Name=Steam", "Name=Steam (new)"))
        os.utime(source, (later, later))
        backend.games_only("hybrid")
        text = self.user_entry("steam.desktop")
        self.assertIn("Name=Steam (new)", text)
        self.assertEqual(text.count("X-ROG-Deck-Source="), 1)

    def test_drops_its_copy_when_the_launcher_is_removed(self):
        source = self.system_entry("heroic.desktop", "[Desktop Entry]\nExec=/opt/Heroic/heroic %U\n")
        backend.games_only("hybrid")
        os.remove(source)
        backend.games_only("hybrid")
        self.assertFalse(os.path.exists(os.path.join(self.apps, "heroic.desktop")))

    def test_skips_launchers_that_are_not_installed(self):
        backend.games_only("hybrid")
        self.assertFalse(os.path.exists(self.apps))

    def test_active_reads_the_session(self):
        with mock.patch.dict(os.environ, {"VK_LOADER_DRIVERS_DISABLE": "*nvidia*"}):
            self.assertTrue(backend.games_only("hybrid")["active"])
        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop("VK_LOADER_DRIVERS_DISABLE", None)
            self.assertFalse(backend.games_only("hybrid")["active"])


class DgpuSleep(unittest.TestCase):
    def test_reads_the_drivers_runtime_d3_line(self):
        for line, want in (("Enabled (fine-grained)", "on"), ("Disabled by default", "off"),
                           ("Disabled", "off"), ("Not supported", "unsupported")):
            text = "Runtime D3 status:          %s\nVideo Memory:               Active\n" % line
            with mock.patch.object(backend, "read", return_value=text):
                self.assertEqual(backend.dgpu_sleep("/sys/bus/pci/devices/0000:01:00.0"), want)
        with mock.patch.object(backend, "read", return_value=None):
            self.assertIsNone(backend.dgpu_sleep("/sys/bus/pci/devices/0000:01:00.0"))


class NvidiaReading(unittest.TestCase):
    def test_asks_nvidia_smi_at_most_every_15_seconds(self):
        with tempfile.TemporaryDirectory() as root, \
                mock.patch.object(backend, "NVIDIA_READING", os.path.join(root, "nvidia.json")), \
                mock.patch.object(backend.shutil, "which", return_value="/usr/bin/nvidia-smi"), \
                mock.patch.object(backend, "run", return_value="64, 7.72\n") as run:
            self.assertEqual(backend.nvidia_reading()["watts"], 7.72)
            self.assertEqual(backend.nvidia_reading()["temp"], 64.0)
            self.assertEqual(run.call_count, 1)
            with mock.patch.object(backend.time, "time", return_value=time.time() + 16):
                backend.nvidia_reading()
            self.assertEqual(run.call_count, 2)


if __name__ == "__main__":
    unittest.main()
