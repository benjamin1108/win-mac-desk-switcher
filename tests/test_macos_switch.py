"""Safety regressions using fake HID/DDC tools; never switch real hardware."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]


class MacSwitchTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix='desk switch tests ')
        self.root = Path(self.tmp.name)
        shutil.copytree(ROOT / 'scripts', self.root / 'scripts')
        self.calls = self.root / 'calls.jsonl'
        fake = self.root / 'fake-hid'
        fake.write_text('''#!/usr/bin/env python3
import json, os, sys, time
args = sys.argv[1:]
if args == ['--help']:
    print('--expect-name --bluetooth-change-host'); sys.exit(0)
with open(os.environ['CALLS'], 'a') as f:
    f.write(json.dumps(args) + '\\n')
slot = args[args.index('--device') + 1] if '--device' in args else ''
if '--receiver-info' in args and slot == os.environ.get('FAIL_INFO'):
    sys.exit(1)
if os.environ.get('EXPECT_PARALLEL') and args[0].endswith('-change-host'):
    # Both writes must start before either simulated device will reply.
    own = 'keyboard' if args[0].startswith('--receiver-') else 'mouse'
    other = 'mouse' if own == 'keyboard' else 'keyboard'
    path = os.environ['CALLS'] + '.'
    open(path + own, 'w').close()
    for _ in range(200):
        if os.path.exists(path + other):
            break
        time.sleep(.01)
    else:
        sys.exit(9)
if '--receiver-change-host' in args and slot == os.environ.get('FAIL_SWITCH'):
    sys.exit(1)
if args[0].startswith('--bluetooth-'):
    if args[args.index('--vidpid') + 1] != os.environ.get('BT_DEVICE'):
        sys.exit(1)
    if args[0] == '--bluetooth-change-host' and os.environ.get('FAIL_BT_SWITCH'):
        sys.exit(1)
sys.exit(0)
''')
        fake.chmod(0o755)
        ddc = self.root / 'm1ddc'
        ddc.write_text("""#!/bin/zsh
if [[ "$*" == "display list" ]]; then
    print -r -- "$MONITORS"
    exit 0
fi
print -r -- "$*" >> "$CALLS"
if [[ "$3" == "get" ]]; then
    [[ -n "$DDC_CURRENT" ]] || exit 1
    print -r -- "$DDC_CURRENT"
fi
""")
        ddc.chmod(0o755)
        self.env = dict(os.environ, HID_SEND=str(fake), CALLS=str(self.calls),
                        PATH=str(self.root)+os.pathsep+os.environ['PATH'],
                        MONITORS='[1] LG ULTRAGEAR+ (uuid)', DDC_CURRENT='',
                        INTER_DEVICE_DELAY='0', LOG_PATH=str(self.root / 'run.log'),
                        DDC_COMMAND="printf 'display\\n' >> \"$CALLS\"")
        for key in ['LOGI_TRANSPORT', 'DRY_RUN', 'KEYBOARD_SLOT', 'MOUSE_SLOT',
                    'MOUSE_VIDPID', 'KEYBOARD_VIDPID', 'LOGI_COMMAND',
                    'FAIL_INFO', 'FAIL_SWITCH', 'BT_DEVICE', 'FAIL_BT_SWITCH',
                    'DDC_METHOD', 'DDC_BACKEND', 'DISPLAY_INDEX', 'DISPLAY_FIRST',
                    'INPUT_SOURCE', 'LOGI_ENABLED', 'DESK_SWITCHER_GUI', 'NETWORK_RESULT',
                    'EXPECT_PARALLEL', 'LOGI_PARALLEL']:
            self.env.pop(key, None)

    def tearDown(self):
        self.tmp.cleanup()

    def run_script(self, *args, outer=False):
        name = 'switch-to-windows-now.sh' if outer else 'switch-logitech-to-windows-macos.sh'
        return subprocess.run(['/bin/zsh', str(self.root / 'scripts' / name), *args],
                              env=self.env, capture_output=True, text=True)

    def recorded(self):
        return self.calls.read_text().splitlines() if self.calls.exists() else []

    def test_dry_run_has_new_mouse_and_no_io(self):
        self.env.pop('DDC_COMMAND')
        self.env['DDC_BACKEND'] = 'm1ddc'
        result = self.run_script('--dry-run', outer=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('MX\\ Master\\ 4', result.stdout)
        self.assertIn('--device 3', result.stdout)
        self.assertIn('input-alt 208', result.stdout)
        self.assertNotIn('B034', result.stdout)
        self.assertEqual(self.recorded(), [])

    def test_check_only_queries_two_devices(self):
        self.assertEqual(self.run_script('--check').returncode, 0)
        calls = [json.loads(x) for x in self.recorded()]
        self.assertEqual(len(calls), 2)
        self.assertTrue(all('--receiver-info' in c for c in calls))

    def samsung(self):
        self.env.pop('DDC_COMMAND')
        self.env['MONITORS'] = '[1] Odyssey G80SD (abc)\n[2] LG ULTRAGEAR+ (def)'

        (self.root / 'bin').mkdir()
        for name in ('samsung-input', 'samsung-cec'):
            tool = self.root / 'bin' / name
            tool.write_text("""#!/bin/zsh
print -r -- "${0:t} $*" >> "$CALLS"
[[ "$1" != "--dp" ]] || exit "${NETWORK_RESULT:-0}"
""")
            tool.chmod(0o755)

    def test_samsung_dry_run(self):
        self.samsung()
        r = self.run_script('--dry-run', outer=True)
        self.assertEqual(r.returncode, 0, r.stdout+r.stderr)
        self.assertIn('verify current source before Logitech', r.stdout)
        self.assertNotIn('input-alt', r.stdout)
        self.assertEqual(self.recorded(), [])

    def test_samsung_check_only_reads(self):
        self.samsung()
        r = self.run_script('--check-display', outer=True)
        self.assertEqual(r.returncode, 0, r.stdout+r.stderr)
        self.assertEqual(self.recorded(), ['samsung-input --check', 'samsung-cec --check'])

    def test_signed_helper_delay_is_passed_through_launch_services(self):
        self.samsung()
        self.env.pop('INTER_DEVICE_DELAY')
        # Build a dummy bundle layout and capture the open arguments. The
        # signed child has its own 3-second default and cannot be edited.
        resources = self.root / 'Contents' / 'Resources'
        (resources.parent / 'Helpers' / 'Logitech.app').mkdir(parents=True)
        resources.mkdir()
        for folder in ('scripts', 'bin'):
            shutil.move(self.root / folder, resources / folder)
        wrapper = resources / 'scripts' / 'switch-logitech-to-windows-macos.sh'
        wrapper.write_text(wrapper.read_text().replace('/usr/bin/open', 'fake-open'))
        fake_open = self.root / 'fake-open'
        fake_open.write_text("""#!/usr/bin/env python3
import os, sys
args = sys.argv[1:]
out = args[args.index('--stdout') + 1]
open(args[args.index('--stderr') + 1], 'w').close()
if '--check' in args:
    print('keyboard transport=receiver', file=open(out, 'w'))
    print('mouse transport=bluetooth', file=open(out, 'a'))
else:
    print(args[args.index('--env') + 1], file=open(os.environ['CALLS'], 'a'))
    if '--logi-command' in args:
        print(args[args.index('--logi-command') + 1], file=open(os.environ['CALLS'], 'a'))
    print('test manual switch to Windows finished', file=open(out, 'w'))
""")
        fake_open.chmod(0o755)
        for display, override, expected in [('1', None, '0'), ('1', '0.5', '0.5'), ('2', None, '3')]:
            with self.subTest(display=display, override=override):
                env = self.env.copy()
                if override is not None:
                    env['INTER_DEVICE_DELAY'] = override
                self.calls.write_text('')
                result = subprocess.run(['/bin/zsh', str(resources / 'scripts' / 'switch-to-windows-now.sh'),
                                         '--display', display], env=env, capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn('INTER_DEVICE_DELAY=' + expected, self.recorded())
                self.assertEqual(any('--parallel --target-channel 1' in s for s in self.recorded()),
                                 expected == '0')

    def test_samsung_mixed_preflight_screen_then_hid_then_watch(self):
        self.samsung()
        self.env.pop('INTER_DEVICE_DELAY')
        self.env.update(FAIL_INFO='3', BT_DEVICE='046D:B042', EXPECT_PARALLEL='1')
        r = self.run_script(outer=True)
        self.assertEqual(r.returncode, 0, r.stdout+r.stderr)
        self.assertIn('Host change results: keyboard=0 mouse=0', r.stdout)
        self.assertNotIn('for target host to wake', r.stdout)
        for _ in range(50):
            if 'samsung-cec --watch-return' in self.recorded():
                break
            time.sleep(.02)
        calls = self.recorded()
        self.assertEqual(calls[3], 'samsung-input --dp')
        self.assertEqual(calls[-1], 'samsung-cec --watch-return')
        self.assertEqual([json.loads(s)[0] for s in calls[:3] + calls[4:7]],
                         ['--receiver-info', '--receiver-info', '--bluetooth-info'] * 2)
        self.assertCountEqual([json.loads(s)[0] for s in calls[7:-1]],
                              ['--receiver-change-host', '--bluetooth-change-host'])

    def test_parallel_reports_either_failure_and_restores_display(self):
        self.samsung()
        self.env.update(FAIL_INFO='3', BT_DEVICE='046D:B042', EXPECT_PARALLEL='1')
        for fail, result in [('FAIL_SWITCH', 'keyboard=1 mouse=0'), ('FAIL_BT_SWITCH', 'keyboard=0 mouse=1')]:
            with self.subTest(fail=fail):
                for f in self.root.glob('calls.jsonl*'):
                    f.unlink()
                self.env[fail] = '2'
                r = self.run_script(outer=True)
                del self.env[fail]
                self.assertNotEqual(r.returncode, 0)
                self.assertIn(result, r.stdout)
                self.assertEqual(len([s for s in self.recorded() if 'change-host' in s]), 2)
                self.assertEqual(self.recorded()[-1], 'samsung-cec --restore-mac')
                self.assertNotIn('samsung-cec --watch-return', self.recorded())

    def test_same_bolt_stays_serial(self):
        self.samsung()
        self.env.update(FAIL_SWITCH='2')
        r = self.run_script(outer=True)
        self.assertNotEqual(r.returncode, 0)
        self.assertNotIn('Dispatching keyboard and mouse in parallel', r.stdout)
        self.assertEqual(len([s for s in self.recorded() if 'change-host' in s]), 1)

    def test_samsung_no_logi_only_switches_screen(self):
        self.samsung()
        r = self.run_script('--no-logi', outer=True)
        self.assertEqual(r.returncode, 0, r.stdout+r.stderr)
        self.assertEqual(self.recorded(), ['samsung-input --dp'])

    def test_samsung_unreachable_leaves_both_on_mac(self):
        self.samsung()
        self.env['NETWORK_RESULT'] = '20'
        r = self.run_script(outer=True)
        self.assertEqual(r.returncode, 20, r.stdout+r.stderr)
        self.assertEqual(len(self.recorded()), 3)
        self.assertEqual(self.recorded()[-1], 'samsung-input --dp')
        self.assertNotIn('change-host', str(self.recorded()))

    def test_samsung_unconfirmed_rolls_back_without_hid(self):
        self.samsung()
        self.env['NETWORK_RESULT'] = '21'
        r = self.run_script(outer=True)
        self.assertEqual(r.returncode, 21, r.stdout+r.stderr)
        self.assertNotIn('change-host', str(self.recorded()))
        self.assertEqual(self.recorded()[2:], ['samsung-input --dp', 'samsung-cec --restore-mac'])

    def test_samsung_hid_preflight_failure_keeps_screen(self):
        self.samsung()
        self.env['FAIL_INFO'] = '2'
        self.assertNotEqual(self.run_script(outer=True).returncode, 0)
        self.assertNotIn('samsung-input --dp', self.recorded())
        self.assertNotIn('change-host', str(self.recorded()))

    def test_samsung_explicit_standard_ddc(self):
        self.samsung()
        r = self.run_script('--no-logi', '--method', 'standard', outer=True)
        self.assertEqual(r.returncode, 0, r.stdout+r.stderr)
        self.assertEqual(self.recorded(), ['display 1 set input 15'])

    def test_samsung_missing_helper_is_failure(self):
        self.samsung()
        (self.root / 'bin' / 'samsung-input').unlink()
        self.assertEqual(self.run_script('--no-logi', outer=True).returncode, 20)
        self.assertEqual(self.recorded(), [])

    def test_setup_only_records_ip(self):
        self.samsung()
        r = self.run_script('--setup-samsung', '192.168.3.8', outer=True)
        self.assertEqual(r.returncode, 0, r.stdout+r.stderr)
        self.assertEqual(self.recorded(), ['samsung-input --setup 192.168.3.8'])

    def test_lg_second_display(self):
        self.samsung()
        r = self.run_script('--display', '2', '--no-logi', outer=True)
        self.assertEqual(r.returncode, 0, r.stdout+r.stderr)
        self.assertEqual(self.recorded(), ['display 2 set input-alt 208'])

    def test_missing_display_no_hid(self):
        self.samsung()
        r = self.run_script('--display', '3', outer=True)
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual(self.recorded(), [])

    def test_samsung_hid_failure_restores_screen(self):
        self.samsung()
        self.env.update(FAIL_SWITCH='2', DDC_CURRENT='18')
        self.assertNotEqual(self.run_script(outer=True).returncode, 0)
        self.assertIn('samsung-input --dp', self.recorded())
        self.assertEqual(self.recorded()[-1], 'samsung-cec --restore-mac')
        self.assertNotIn('samsung-cec --watch-return', self.recorded())

    def test_success_checks_both_then_switches_then_display(self):
        result = self.run_script(outer=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        lines = self.recorded()
        self.assertEqual(lines[-1], 'display')
        calls = [json.loads(x) for x in lines[:-1]]
        self.assertEqual([c[0] for c in calls], ['--receiver-info'] * 2 + ['--receiver-change-host'] * 2)
        self.assertEqual([c[c.index('--device') + 1] for c in calls], ['2', '3', '2', '3'])
        self.assertEqual(calls[-1][calls[-1].index('--expect-name') + 1], 'MX Master 4')

    def test_wrong_mouse_stops_before_any_switch(self):
        self.env['FAIL_INFO'] = '3'
        self.assertNotEqual(self.run_script(outer=True).returncode, 0)
        self.assertFalse(any('change-host' in x or x == 'display' for x in self.recorded()))

    def test_keyboard_switch_failure_stops_mouse_and_display(self):
        self.env['FAIL_SWITCH'] = '2'
        self.assertNotEqual(self.run_script(outer=True).returncode, 0)
        self.assertEqual(len(self.recorded()), 3)
        self.assertNotIn('display', self.recorded())

    def test_mouse_switch_failure_stops_display(self):
        self.env['FAIL_SWITCH'] = '3'
        self.assertNotEqual(self.run_script(outer=True).returncode, 0)
        self.assertNotIn('display', self.recorded())

    def test_missing_bluetooth_sends_no_change(self):
        self.assertNotEqual(self.run_script('--transport', 'bluetooth').returncode, 0)
        self.assertEqual([json.loads(x)[0] for x in self.recorded()], ['--bluetooth-info'])

    def test_auto_does_not_fall_back_to_old_mouse(self):
        self.env['FAIL_INFO'] = '3'
        self.assertNotEqual(self.run_script('--transport', 'auto').returncode, 0)
        self.assertTrue(all('B034' not in x and '--send' not in x and 'change-host' not in x
                            for x in self.recorded()))

    def test_mixed_check_only(self):
        self.env.update(FAIL_INFO='3', BT_DEVICE='046D:B042')
        result = self.run_script('--check')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('keyboard transport=receiver', result.stdout)
        self.assertIn('mouse transport=bluetooth', result.stdout)
        self.assertEqual([json.loads(x)[0] for x in self.recorded()],
                         ['--receiver-info', '--receiver-info', '--bluetooth-info'])

    def test_bolt_keyboard_and_direct_mouse(self):
        self.env.update(FAIL_INFO='3', BT_DEVICE='046D:B042')
        result = self.run_script(outer=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        lines = self.recorded()
        self.assertEqual(lines[-1], 'display')
        calls = [json.loads(x) for x in lines[:-1]]
        self.assertEqual([c[0] for c in calls],
                         ['--receiver-info', '--receiver-info', '--bluetooth-info',
                          '--receiver-change-host', '--bluetooth-change-host'])
        self.assertEqual(calls[3][calls[3].index('--device') + 1], '2')
        for c in (calls[2], calls[4]):
            self.assertEqual(c[c.index('--vidpid') + 1], '046D:B042')
            self.assertEqual(c[c.index('--expect-name') + 1], 'MX Master 4')
            self.assertNotIn('--device', c)
        for c in calls[3:]:
            self.assertEqual(c[c.index('--target-host-index') + 1], '0')

    def test_failed_direct_mouse_no_retry_or_display(self):
        self.env.update(FAIL_INFO='3', BT_DEVICE='046D:B042', FAIL_BT_SWITCH='1')
        self.assertNotEqual(self.run_script(outer=True).returncode, 0)
        self.assertNotIn('display', self.recorded())
        self.assertEqual([json.loads(x)[0] for x in self.recorded()][3:],
                         ['--receiver-change-host', '--bluetooth-change-host'])

    def test_receiver_only_rejects_missing_mouse(self):
        self.env.update(FAIL_INFO='3', BT_DEVICE='046D:B042')
        self.assertNotEqual(self.run_script('--transport', 'receiver').returncode, 0)
        self.assertTrue(all('--receiver-info' in x for x in self.recorded()))

    def test_probe_dry_run_sends_nothing(self):
        self.assertEqual(self.run_script('--probe-receiver', '--dry-run').returncode, 0)
        self.assertEqual(self.recorded(), [])

    def test_invalid_arguments_send_nothing(self):
        for args in [('--target-channel', '0'), ('--target-channel', 'foo'),
                     ('--keyboard-slot', '3'), ('--mouse-slot', '7'),
                     ('--hidpp-timeout-ms', '0'), ('--inter-delay', '-1'), ('--transport',)]:
            with self.subTest(args=args):
                self.assertEqual(self.run_script(*args).returncode, 2)
        self.assertEqual(self.recorded(), [])


if __name__ == '__main__':
    unittest.main()
