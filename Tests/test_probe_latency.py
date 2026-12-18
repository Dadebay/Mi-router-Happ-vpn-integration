import os
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / 'Scripts' / 'probe-latency.sh'


class ProbeLatencyTests(unittest.TestCase):
    def scan(self, answering, during='', line='up'):
        """Run one scan over servers hy2-a (:11100) and hy2-b (:11101), both measured before."""
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            for name in ('base', 'tmp/happvpn', 'bin'):
                (root / name).mkdir(parents=True)
            (root / 'base/mode').write_text('vpn')
            (root / 'base/sing-box.json').write_text('{"inbounds":[' + ','.join(
                f'{{"type":"socks","tag":"probe:{tag}","listen":"127.0.0.1","listen_port":{port}}}'
                for tag, port in (('hy2-a', 11100), ('hy2-b', 11101))) + '],"outbounds":[{}]}')
            out = root / 'tmp/happvpn/hy2-latency.tsv'
            out.write_text('hy2-a\t500\t100\nhy2-b\t600\t100\nauto\t700\t100\nscan\t100\n')
            stubs = {'netstat': 'echo "tcp 0 0 127.0.0.1:11100 x"; echo "tcp 0 0 127.0.0.1:11101 x"',
                     'lua': f'{during.format(out=out)}\n[ "$2" = line ] && {{ [ {line} = up ]; exit; }}\ncase " {answering} " in *" $3 "*) printf "203.0.113.1\\t42\\n";; *) exit 1;; esac'}
            for name, body in stubs.items():
                (root / 'bin' / name).write_text(f'#!/bin/sh\n{body}\n')
                (root / 'bin' / name).chmod(0o755)
            script = (SCRIPT.read_text().replace('/etc/happvpn', str(root / 'base'))
                      .replace('/tmp/', f'{root}/tmp/').replace('/usr/bin/lua5.3', str(root / 'bin/lua')))
            subprocess.run(['sh', '-c', script], check=True, timeout=30,
                           env={**os.environ, 'PATH': f'{root / "bin"}:{os.environ["PATH"]}'})
            rows = [line.split('\t') for line in out.read_text().splitlines()]
            self.assertEqual(len(rows), len({row[0] for row in rows}))
            return {row[0]: row[1:] for row in rows}

    def test_failed_server_keeps_its_last_good_time(self):
        rows = self.scan('11100')
        self.assertEqual(rows['hy2-a'][0], '42')
        self.assertEqual(rows['hy2-b'], ['600', '100'])
        self.assertEqual(rows['auto'], ['700', '100'])

    def test_line_drop_does_not_empty_the_list(self):
        rows = self.scan('', line='down')
        # last scan was at 100, so their age stands still: they moved along with the scan time
        self.assertEqual(rows['hy2-a'], ['500', rows['scan'][0]])
        self.assertEqual(rows['hy2-b'], ['600', rows['scan'][0]])
        self.assertNotEqual(rows['scan'], ['100'])

    def test_failover_check_during_a_scan_does_not_wipe_results(self):
        failover = 'if [ "$3" = 11101 ]; then grep -v "^auto" {out} > {out}.new; mv {out}.new {out}; fi'
        rows = self.scan('11100 11101', failover)
        self.assertEqual((rows['hy2-a'][0], rows['hy2-b'][0]), ('42', '42'))


if __name__ == '__main__':
    unittest.main()
