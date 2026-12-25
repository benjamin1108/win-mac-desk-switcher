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
        # Isolate the default Tizen config path even on a Windows developer's PC.
        self.env = dict(os.environ, LOCALAPPDATA=str(self.root))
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
        result = subprocess.run(command, capture_output=True, env=dict(self.env, MOCK_FAILURE=str(int(fail))))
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

    def test_lg_override_runs_ddc_and_channel_2(self):
        if os.name == 'nt':
            fake_ddc = self.root / 'fake-ddc.cmd'
            fake_ddc.write_text('@echo off\r\nexit /b 0\r\n')
        else:
            fake_ddc = self.root / 'fake-ddc.sh'
            fake_ddc.write_text('#!/bin/sh\nexit 0\n')
            fake_ddc.chmod(0o700)
        command = [POWERSHELL, '-NoProfile', '-NonInteractive', '-File', str(self.script),
                   '-HidppPath', 'fake', '-LogPath', str(self.log), '-DelayAfterEachDeviceMs', '0',
                   '-LgDisplay', '-SwitchCommand', str(fake_ddc)]
        result = subprocess.run(command, capture_output=True, env=self.env)
        self.assertEqual(result.returncode, 0, result.stdout+result.stderr)
        log = self.log.read_text(encoding='utf-8-sig')
        self.assertIn('slot 3 sent CHANGE_HOST target=1', log)
        self.assertIn('slot 5 sent CHANGE_HOST target=1', log)
        self.assertIn(fake_ddc.name, log)

    def test_tizen_network_switch_and_sleeping_keyboard_tolerance(self):
        (self.root / 'logi-hidpp-probe.ps1').write_text("""
param([switch]$Library)
Add-Type -TypeDefinition @'
public static class LogiHidppProbe {
    public static string HostsInfo(string path, int slot, int ms) { return "read only"; }
    public static string ChangeHost(string path, int slot, int target, int ms) {
        if (slot == 3) return "no reply sleeping";
        return "sent CHANGE_HOST target=" + target;
    }
    public static string Ping(string path, int slot, int ms) { return "offline-or-unreachable error=0x04"; }
}
'@
""")
        (self.root / 'samsung-tizen-remote.ps1').write_text("""
param([switch]$Library)
Add-Type -TypeDefinition @'
public class SamsungTizenConfig { public string host = "127.0.0.1"; public int port = 8002; public string targetInput = "HDMI2"; }
public class SamsungSwitchResult { public bool Success; public string Method; public string Message; }
public static class SamsungTizenRemote {
    public static SamsungTizenConfig LoadConfig(string p) { return new SamsungTizenConfig(); }
    public static SamsungSwitchResult SwitchToInput(SamsungTizenConfig c, string p, string t, int ms) {
        return new SamsungSwitchResult { Success = true, Method = "mobilebff-direct", Message = "switched to " + t };
    }
}
'@
""")
        log = self.run_switch()
        self.assertIn('slot 5 sent CHANGE_HOST target=2', log)
        self.assertIn('[mobilebff-direct] switched to HDMI2', log)


if __name__ == '__main__':
    unittest.main()
