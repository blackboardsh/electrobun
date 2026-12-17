"""PTY integration tests: exercise prompts and fail closed on early exit."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


class WindowsPickerTests(unittest.TestCase):
    def test_grouped_spark_conpty(self):
        # Reproduce the split ConPTY prompt from Windows beta.26. The
        # Spark group comes first even if its first catalog entry doesn't.
        from unittest.mock import Mock, patch
        import picker

        terminal = Mock(exitstatus=0)
        terminal.isalive.return_value = False
        terminal.read.side_effect = [
            '\x1b[?9001h\x1b[?1004h\x1b[?25l\x1b[2J\x1b[m\x1b[HChoose a main pro',
            'cess (beta)\x1b[7m\x1b[4;1H> Spark  AssemblyScript\x1b[27m\r\r\n',
            'Selected Spark\r\nChoose a Spark template (Esc to go back)',
            'Selected Clouds\r\nProject name [spark-clouds]: ',
            'Downloading spark-clouds from Electrobun 2.0.9-beta.26 (beta)...\r\n',
            'Created Electrobun project at C:\\smoke-clouds\r\n',
            '',
        ]
        winpty = Mock()
        winpty.PtyProcess.spawn.return_value = terminal
        with tempfile.TemporaryDirectory() as work:
            plan = dict(hutch='hutch.exe', channel='beta', cwd=work, index=3,
                        processes=['bun', 'spark', 'zig', 'spark'], id='spark-clouds',
                        label='Clouds · Spark', projectName='smoke-clouds',
                        version='2.0.9-beta.26', log=str(Path(work) / 'picker.log'))
            with patch.dict(sys.modules, winpty=winpty), patch.object(sys, 'platform', 'win32'):
                picker.initialize(plan)
        self.assertEqual([args[0] for args, _ in terminal.write.call_args_list],
                         ['\r', '\x1b[B', '\r', 'smoke-clouds\r\n'])


@unittest.skipIf(sys.platform == 'win32', 'POSIX fake executable; real ConPTY is exercised in CI')
class PickerTests(unittest.TestCase):
    def run_picker(self, fail=False, channel="beta", grouped=False):
        expected_args = ["electrobun", "init"] + (["--beta"] if channel == "beta" else [])
        with tempfile.TemporaryDirectory() as work:
            root = Path(work)
            fake = root / 'hutch'
            fake.write_text('#!' + sys.executable + '\n' + 'expected_args = ' + repr(expected_args) + '\n' + 'channel = ' + repr(channel) + '\n' + 'grouped = ' + repr(grouped) + '\n' + '''import os, sys, termios, tty
assert sys.argv[1:] == expected_args
assert sys.stdin.isatty() and sys.stdout.isatty()
old = termios.tcgetattr(0)
tty.setraw(0)
if grouped:
    print(f'Choose a main process ({channel})', flush=True)
    keys = b''
    while not keys.endswith(b'\\r'):
        keys += os.read(0, 1)
    assert keys == b'\\x1b[B\\x1b[B\\r', repr(keys)
    print('Choose a Bun template (Esc to go back)', flush=True)
else:
    print(f'Choose an Electrobun {channel} template', flush=True)
keys = b''
while not keys.endswith(b'\\r'):
    keys += os.read(0, 1)
assert keys == b'\\x1b[B' * (1 if grouped else 2) + b'\\r', repr(keys)
termios.tcsetattr(0, termios.TCSANOW, old)
print('Selected Bunny', flush=True)
print('Project name [bunny]: ', end='', flush=True)
name = sys.stdin.readline().strip()
assert name == 'smoke-bunny', repr(name)
print('Downloading bunny from Electrobun 2.0.3-beta.25 (beta)...', flush=True)
''' + ("sys.exit(1)\n" if fail else "print('Created Electrobun project at /tmp/smoke-bunny', flush=True)\n"))
            fake.chmod(0o755)
            plan = dict(hutch=str(fake), channel=channel, cwd=work, index=3 if grouped else 2, processes=['bun','zig','spark','bun'], id='bunny', label='Bunny', projectName='smoke-bunny', version='2.0.3-beta.25', log=str(root / 'picker.log'))
            path = root / 'plan.json'
            path.write_text(json.dumps(plan))
            return subprocess.run([sys.executable, str(Path(__file__).with_name('picker.py')), str(path)], capture_output=True, text=True, timeout=15)

    def test_picker_uses_beta_arrows_and_name_prompt(self):
        result = self.run_picker()
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_grouped_picker(self):
        result = self.run_picker(grouped=True)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_stable_picker_omits_beta_flag(self):
        result = self.run_picker(channel="stable")
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_init_failure_is_not_accepted(self):
        result = self.run_picker(fail=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('did not finish successfully', result.stderr)


if __name__ == '__main__':
    unittest.main()
