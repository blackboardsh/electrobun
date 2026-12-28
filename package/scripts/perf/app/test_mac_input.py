"""Opt-in AppKit integration check using a trusted native macOS devkit."""
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

import studio


@unittest.skipUnless(sys.platform == "darwin" and os.environ.get("STUDIO_MAC_ROUTING_KIT"),
                     "requires a macOS desktop and STUDIO_MAC_ROUTING_KIT")
class TestMacInput(unittest.TestCase):
    def test_click_after_input_view_parked(self):
        kit = Path(os.environ["STUDIO_MAC_ROUTING_KIT"]).expanduser().resolve()
        with tempfile.TemporaryDirectory(prefix="studio-routing-") as folder:
            work = Path(folder).resolve()
            resources = studio.compile_fixture(kit, work, studio.INPUT, os.environ.copy())
            hashes = {f.name: studio.digest(f) for f in resources.iterdir() if f.is_file()}
            apps = studio.build(kit, work / "app", ("releaseSmall",), resources,
                                hashes, os.environ.copy(), None)
            app = apps["releaseSmall"]
            source = (studio.INPUT / "driver.m").read_text()
            (work / "driver.m").write_text("#define STUDIO_TEST_PARK 1\n" + source)
            with patch.object(studio, "INPUT", work):
                studio.install_input_driver(app)
            durations = []
            studio.run(app, studio.Sampler(), cpu=True, seconds=0, input_ms=durations)
            self.assertEqual(len(durations), 20)


if __name__ == "__main__":
    unittest.main()
