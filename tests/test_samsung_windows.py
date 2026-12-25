"""Use fake receiver and display data. No Windows APIs are called."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
POWERSHELL = shutil.which('pwsh') or shutil.which('powershell.exe')


@unittest.skipUnless(POWERSHELL, 'PowerShell is required')
class WindowsTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix='Samsung test ')
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.script = self.root / 'switch-to-mac-now.ps1'
        shutil.copyfile(ROOT / 'scripts' / self.script.name, self.script)
        (self.root / 'logi-hidpp-probe.ps1').write_text("""
param([switch]$Library)
Add-Type -TypeDefinition @'
public static class LogiHidppProbe {
    public static string HostsInfo(string path, int slot, int ms) { return "read only"; }
    public static string ChangeHost(string path, int slot, int target, int ms) {
        if (System.Environment.GetEnvironmentVariable("MOCK_FAILURE") == "1") return "failed";
        return "sent CHANGE_HOST target=" + target;
    }
    public static string Ping(string path, int slot, int ms) { return "online"; }
}
'@
""")
        self.log = self.root / 'switch.log'

    def run_switch(self, *args, fail=False):
        command = [POWERSHELL, '-NoProfile', '-NonInteractive', '-File', str(self.script),
                   '-HidppPath', 'fake', '-LogPath', str(self.log), '-DelayAfterEachDeviceMs', '0',
                   '-SamsungG80SD', *args]
        result = subprocess.run(command, capture_output=True, env=dict(os.environ, MOCK_FAILURE=str(int(fail))))
        self.assertEqual(result.returncode, int(fail), result.stdout+result.stderr)
        return self.log.read_text(encoding='utf-8-sig')

    def test_channels(self):
        log = self.run_switch()
        self.assertIn('slot 3 sent CHANGE_HOST target=1', log)
        self.assertIn('slot 5 sent CHANGE_HOST target=2', log)
        self.assertNotIn('writeValueToDisplay', log)
        self.assertNotIn('0xF4', log)

    def test_explicit_channel(self):
        self.assertIn('slot 5 sent CHANGE_HOST target=1', self.run_switch('-MouseTargetChannel', '2'))

    def test_dry_run(self):
        log = self.run_switch('-DryRun', '-IdleDP')
        self.assertNotIn('CHANGE_HOST', log)
        self.assertEqual(log.count('read only'), 2)

    def test_no_monitor_action_if_hid_fails(self):
        self.assertNotIn('HDMI 2', self.run_switch('-IdleDP', fail=True))


if __name__ == '__main__':
    unittest.main()
