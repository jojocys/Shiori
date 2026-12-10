#!/usr/bin/env python3
import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import measure_wine_power as m  # noqa: E402


class ClassifyTests(unittest.TestCase):
    def test_roles(self):
        cases = {
            "/Applications/Shiori.app/Contents/MacOS/Shiori": "shiori",
            "/x/wine/lib/wine/../../bin/wineserver": "wineserver",
            "/Users/u/.p/drive_c/Program Files (x86)/Steam/steam.exe": "wine-steam",
            "C:\\Program Files (x86)\\Steam\\bin\\cef\\cef.win64\\steamwebhelper.exe": "steamwebhelper",
            "C:\\Program Files (x86)\\Common Files\\Steam\\steamservice.exe": "steam-service",
            "C:\\windows\\system32\\winedevice.exe": "wine-runtime",
            "C:\\Games\\ATRI\\ATRI.exe": "game",
            "/Users/u/Library/Application Support/Steam/Steam.AppBundle/Steam/Contents/MacOS/steam_osx": "native-steam",
            "/usr/bin/top": None,
        }
        for command, role in cases.items():
            self.assertEqual(m.classify(command), role, command)

    def test_cputime(self):
        self.assertAlmostEqual(m.parse_cputime("1-02:03:04.50"), 86400 + 7384.5)
        self.assertAlmostEqual(m.parse_cputime("16:48.43"), 1008.43)


if __name__ == "__main__":
    unittest.main()
