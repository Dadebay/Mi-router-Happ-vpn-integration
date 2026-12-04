import io
import base64
import json
import sys
import tarfile
import time
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'Scripts'))
import routerctl  # noqa: E402


SAMPLE = ('ss://aes-128-gcm:pass123@example.com:443#France\n'
          'ss://aes-128-gcm:pass456@example.net:443#Finland')


class ProfileMigrationTests(unittest.TestCase):
    def setUp(self):
        self.calls = []

    def fake_ssh(self, command, stdin=None, timeout=60):
        self.calls.append((command, stdin))
        if command.startswith('cat /etc/happvpn/selection-mode'):
            return b'auto'
        if command.startswith('cat /etc/happvpn/mode'):
            return b'vpn'
        return b''

    def test_stages_every_profile_before_switching(self):
        with patch.object(routerctl, 'ssh', side_effect=self.fake_ssh), \
             patch.object(routerctl, 'active_test', return_value='203.0.113.1') as test_exit, \
             patch.object(routerctl, '_cleanup_candidate'), \
             patch.object(routerctl, 'emit') as emit:
            routerctl.install_profile(SAMPLE, int(time.time()) + 3600, 'ss-00')

        archive = next(data for command, data in self.calls if 'tar -xf -' in command)
        with tarfile.open(fileobj=io.BytesIO(archive)) as bundle:
            self.assertEqual(bundle.getnames(), ['ss-00.json', 'ss-01.json'])
            self.assertEqual([member.mode for member in bundle.getmembers()], [0o600, 0o600])
            self.assertEqual(json.load(bundle.extractfile('ss-01.json'))['server'], 'example.net')
        commands = '\n'.join(command for command, _ in self.calls)
        self.assertNotIn('pass123', commands)
        self.assertNotIn('pass456', commands)
        self.assertIn('printf auto > /etc/happvpn/selection-mode', commands)
        self.assertEqual(test_exit.call_count, 2)
        self.assertTrue(emit.call_args.args[0]['ok'])

    def test_restart_failure_restores_the_previous_profile(self):
        failed = False

        def fail_first_restart(command, stdin=None, timeout=60):
            nonlocal failed
            result = self.fake_ssh(command, stdin, timeout)
            if command == '/etc/init.d/happ-ss restart' and not failed:
                failed = True
                raise RuntimeError('restart failed')
            return result

        with patch.object(routerctl, 'ssh', side_effect=fail_first_restart), \
             patch.object(routerctl, 'active_test', return_value='203.0.113.1'), \
             patch.object(routerctl, '_cleanup_candidate'):
            with self.assertRaisesRegex(RuntimeError, 'restart failed'):
                routerctl.install_profile(SAMPLE, int(time.time()) + 3600, 'ss-00')

        commands = '\n'.join(command for command, _ in self.calls)
        self.assertIn('cp /etc/happvpn/ss-client.json.last-good /etc/happvpn/ss-client.json', commands)
        self.assertIn('printf auto > /etc/happvpn/selection-mode', commands)

    def test_transient_exit_reset_after_restart_is_retried(self):
        with patch.object(routerctl, 'ssh', side_effect=self.fake_ssh), \
             patch.object(routerctl, 'active_test', side_effect=[
                 '203.0.113.1', RuntimeError('TLS reset'), '203.0.113.1']) as test_exit, \
             patch.object(routerctl.time, 'sleep') as sleep, \
             patch.object(routerctl, '_cleanup_candidate'), \
             patch.object(routerctl, 'emit') as emit:
            routerctl.install_profile(SAMPLE.splitlines()[0], int(time.time()) + 3600)

        self.assertEqual(test_exit.call_count, 3)
        sleep.assert_called_once_with(2)
        self.assertTrue(emit.call_args.args[0]['ok'])
        self.assertIn('/etc/happvpn/mode.sh vpn', [command for command, _ in self.calls])

    def test_auto_install_tries_next_server_when_fastest_fails_vpn_check(self):
        profiles = routerctl.parse_profiles(SAMPLE)
        with patch.object(routerctl, 'ssh', side_effect=self.fake_ssh), \
             patch.object(routerctl, 'profile_candidates', return_value=list(reversed(profiles))), \
             patch.object(routerctl, 'active_test', side_effect=[
                 RuntimeError('fastest server rejected VPN'), '203.0.113.2', '203.0.113.2']), \
             patch.object(routerctl, '_cleanup_candidate'), \
             patch.object(routerctl, 'emit') as emit:
            routerctl.install_profile(SAMPLE, int(time.time()) + 3600)

        commands = '\n'.join(command for command, _ in self.calls)
        self.assertIn('profiles.stage/ss-01.json', commands)
        self.assertIn('profiles.stage/ss-00.json', commands)
        self.assertEqual(emit.call_args.args[0]['count'], 2)
        self.assertEqual(emit.call_args.args[0]['tag'], 'ss-00')
        self.assertIn('printf auto > /etc/happvpn/selection-mode', commands)


class MultipleSubscriptionTests(unittest.TestCase):
    def test_subscription_uses_https_only_download(self):
        source = b'ss://aes-128-gcm:pass@example.com:443#Working'
        result = routerctl.subprocess.CompletedProcess([], 0, source, b'')
        with patch.object(routerctl.subprocess, 'run', return_value=result) as fetch:
            self.assertEqual(routerctl.fetch_subscription('https://example.com/sub'), source.decode())
        args = fetch.call_args.args[0]
        self.assertIn('--proto-redir', args)
        self.assertEqual(args[-1], 'https://example.com/sub')

    def test_hysteria_only_subscription_explains_incompatibility(self):
        with patch.object(routerctl, 'fetch_subscription', return_value=(
            'hysteria2://secret@example.com:443#One\n'
            'hy2://secret@example.net:443#Two')):
            with self.assertRaisesRegex(ValueError, '2 Hysteria2.*Shadowsocks \\(ss://\\) yok') as error:
                routerctl.parse_profiles('https://example.com/sub/private-token')
        self.assertIn('Sağlayıcıdan Shadowsocks', str(error.exception))
        self.assertNotIn('private-token', str(error.exception))

    def test_two_https_subscriptions_form_one_server_list(self):
        first = 'https://first.example/sub/private-token'
        second = 'https://second.example/sub/another-token'
        with patch.object(routerctl, 'fetch_subscription', side_effect=[
            'ss://aes-128-gcm:pass123@example.com:443#France',
            'ss://aes-128-gcm:pass456@example.net:443#Finland',
        ]) as fetch:
            profiles = routerctl.parse_profiles(first + '\n' + second)

        self.assertEqual([node['tag'] for node, _ in profiles], ['ss-00', 'ss-01'])
        self.assertEqual([node['name'] for node, _ in profiles],
                         ['first.example · France', 'second.example · Finland'])
        self.assertEqual([config['server'] for _, config in profiles],
                         ['example.com', 'example.net'])
        self.assertNotIn('private-token', json.dumps([node for node, _ in profiles]))
        self.assertNotIn('another-token', json.dumps([node for node, _ in profiles]))
        self.assertEqual(fetch.call_count, 2)

    def test_rejects_more_than_two_or_mixed_https_sources(self):
        with patch.object(routerctl, 'fetch_subscription') as fetch:
            with self.assertRaisesRegex(ValueError, 'En fazla iki HTTPS'):
                routerctl.parse_profiles('https://a.example/sub\nhttps://b.example/sub\nhttps://c.example/sub')
            with self.assertRaisesRegex(ValueError, 'En fazla iki HTTPS'):
                routerctl.parse_profiles('https://a.example/sub\nss://aes-128-gcm:pass@example.com:443')
        fetch.assert_not_called()


class ServerSelectionTests(unittest.TestCase):
    def test_rejects_invalid_tag_before_ssh(self):
        with patch.object(routerctl, 'ssh') as ssh:
            with self.assertRaises(ValueError):
                routerctl.select_node('ss-00;reboot')
        ssh.assert_not_called()


class Hysteria2Tests(unittest.TestCase):
    SAMPLE_HY2 = ('hysteria2://secret@example.com:443?obfs=salamander&'
                  'obfs-password=obfskey&sni=cdn.example.com#Manchester')

    def test_profile_preserves_tls_and_obfuscation_without_exposing_secrets(self):
        profiles = routerctl.parse_hy2_profiles(self.SAMPLE_HY2)
        node, config = profiles[0]
        self.assertEqual(node['tag'], 'hy2-manual-0')
        self.assertNotIn('secret', json.dumps(node))
        self.assertNotIn('obfskey', json.dumps(node))
        self.assertEqual(config['outbounds'][0]['password'], 'secret')
        self.assertEqual(config['outbounds'][0]['obfs']['password'], 'obfskey')
        self.assertEqual(config['outbounds'][0]['tls']['server_name'], 'cdn.example.com')
        self.assertEqual(config['inbounds'][1]['listen_port'], 12345)

    def test_known_working_backup_precedes_unverified_subscription_nodes(self):
        source = 'https://fastly.example/sub\nhttps://hey.example/sub'
        with patch.object(routerctl, 'fetch_subscription', side_effect=[
            'hysteria2://a@fastly.example:443#Fastly',
            'hysteria2://b@hey.example:443#Hey',
        ]):
            profiles = routerctl.parse_hy2_profiles(source)
        ordered = routerctl._hy2_candidates(profiles, None, '', ['hy2-hey-0'])
        self.assertEqual([node['tag'] for node, _ in ordered],
                         ['hy2-hey-0', 'hy2-fastly-0'])

    def test_failed_import_restores_saved_router_configuration(self):
        calls = []
        saved = b'{"outbounds":[{"type":"hysteria2","tag":"saved"}]}'

        def fake_ssh(command, stdin=None, timeout=60):
            calls.append((command, stdin))
            if command.startswith('cat /etc/happvpn/mode'):
                return b'vpn'
            if command.startswith('cat /etc/happvpn/active-outbound'):
                return b'hy2-hey-0'
            if command == 'cat /etc/happvpn/sing-box.json':
                return saved
            return b''

        with patch.object(routerctl, 'ssh', side_effect=fake_ssh), \
             patch.object(routerctl, '_hy2_switch', side_effect=RuntimeError('unreachable')):
            with self.assertRaisesRegex(RuntimeError, 'önceki profil korundu'):
                routerctl.install_hy2_profile(self.SAMPLE_HY2, 0)

        self.assertTrue(any(stdin == saved and 'sing-box.json' in command
                            for command, stdin in calls))
        self.assertFalse(any('active-outbound' in command and 'printf' in command
                             for command, _ in calls))


class BackupSubscriptionTests(unittest.TestCase):
    def test_same_host_hysteria_is_checked_after_existing_shadowsocks(self):
        calls = []

        def fake_ssh(command, stdin=None, timeout=60):
            calls.append(command)
            if command == 'cat /etc/happvpn/sing-box.json':
                return b'{"outbounds":[]}'
            if command == 'cat /etc/happvpn/nodes.json':
                return b'[{"tag":"ss-new-0","address":"same.example","protocol":"Shadowsocks"}]'
            if command == 'cat /etc/happvpn/hy2-priority':
                return b'ss-new-0\n'
            if command == 'cat /etc/happvpn/selection-mode':
                return b'auto'
            return b''

        candidates = [
            ({'tag': 'ss-new-0', 'address': 'same.example', 'protocol': 'Shadowsocks'},
             {'outbounds': [{'tag': 'ss-new-0'}]}),
            ({'tag': 'hy2-new-0', 'address': 'same.example', 'protocol': 'Hysteria2'},
             {'outbounds': [{'tag': 'hy2-new-0'}]}),
        ]
        with patch.object(routerctl, 'sing_backend', return_value=True), \
             patch.object(routerctl, 'parse_backup_candidates', return_value=candidates), \
             patch.object(routerctl, 'ssh', side_effect=fake_ssh), \
             patch.object(routerctl, '_sing_exit_probe', return_value='203.0.113.1'), \
             patch.object(routerctl, '_hy2_switch', return_value=('203.0.113.2', 900)) as switch, \
             patch.object(routerctl, '_wait_sing_ready'), \
             patch.object(routerctl, 'emit') as emit:
            routerctl.append_backup('https://new.example/sub/token')

        switch.assert_called_once()
        self.assertIn('hy2-new-0', emit.call_args.args[0]['nodes'][0]['tag'])
        self.assertTrue(any('hy2-priority.new' in command for command in calls))

    def test_backup_can_be_added_when_saved_exit_is_already_down(self):
        calls = []
        old_config = b'{"outbounds":[{"tag":"hy2-hey-0"}]}'

        def fake_ssh(command, stdin=None, timeout=60):
            calls.append((command, stdin))
            if command == 'cat /etc/happvpn/sing-box.json':
                return old_config
            if command == 'cat /etc/happvpn/nodes.json':
                return b'[{"tag":"hy2-hey-0","address":"old.example"}]'
            if command == 'cat /etc/happvpn/hy2-priority':
                return b'hy2-hey-0\n'
            if command == 'cat /etc/happvpn/selection-mode':
                return b'auto'
            return b''

        candidates = [({'tag': 'ss-new-0', 'address': 'new.example',
                        'protocol': 'Shadowsocks'},
                       {'outbounds': [{'tag': 'ss-new-0'}]})]
        with patch.object(routerctl, 'sing_backend', return_value=True), \
             patch.object(routerctl, 'parse_backup_candidates', return_value=candidates), \
             patch.object(routerctl, 'ssh', side_effect=fake_ssh), \
             patch.object(routerctl, '_sing_exit_probe', side_effect=RuntimeError('down')) as probe, \
             patch.object(routerctl, '_hy2_switch', return_value=('203.0.113.4', 800)), \
             patch.object(routerctl, '_wait_sing_ready'), \
             patch.object(routerctl, 'emit') as emit:
            routerctl.append_backup('https://new.example/sub/token')

        self.assertEqual(probe.call_count, 1)
        self.assertTrue(any(stdin == old_config and 'sing-box.json' in command
                            for command, stdin in calls))
        self.assertTrue(any('hy2-priority.new' in command for command, _ in calls))
        self.assertEqual(emit.call_args.args[0]['count'], 1)
        self.assertIn('çalışmıyordu', emit.call_args.args[0]['note'])

    def test_shadowsocks_2022_works_only_for_sing_box_backups(self):
        server_key = base64.b64encode(b'a' * 16).decode('ascii')
        user_key = base64.b64encode(b'b' * 16).decode('ascii')
        uri = (f'ss://2022-blake3-aes-128-gcm:{server_key}:{user_key}'
               '@example.org:443#Seattle')
        with patch.object(routerctl, 'fetch_subscription', return_value=uri):
            candidates = routerctl.parse_backup_candidates('https://hey.ferdinand.help/sub/token')
        node, config = candidates[0]
        self.assertEqual(node['tag'], 'ss-ferdinand-0')
        self.assertEqual(config['outbounds'][0]['method'], '2022-blake3-aes-128-gcm')
        self.assertEqual(config['outbounds'][0]['password'], server_key + ':' + user_key)
        with self.assertRaisesRegex(ValueError, 'desteklenmiyor'):
            routerctl.parse_profiles(uri)

    def test_mixed_subscription_keeps_credentials_out_of_node_metadata(self):
        source = ('ss://aes-128-gcm:backup-secret@ss.example:443#Seattle\n'
                  'hysteria2://hy-secret@hy.example:443#Manchester')
        with patch.object(routerctl, 'fetch_subscription', return_value=source):
            candidates = routerctl.parse_backup_candidates('https://subs.globalxm.website/x/sub/token')
        self.assertEqual([node['tag'] for node, _ in candidates],
                         ['ss-globalxm-0', 'hy2-globalxm-0'])
        self.assertEqual(candidates[0][1]['outbounds'][0]['type'], 'shadowsocks')
        self.assertNotIn('backup-secret', json.dumps([node for node, _ in candidates]))
        self.assertNotIn('hy-secret', json.dumps([node for node, _ in candidates]))

    def test_failed_candidate_does_not_replace_existing_priority(self):
        calls = []
        old_config = b'{"outbounds":[{"tag":"hy2-hey-0"}]}'
        def fake_ssh(command, stdin=None, timeout=60):
            calls.append((command, stdin))
            if command == 'cat /etc/happvpn/sing-box.json':
                return old_config
            if command == 'cat /etc/happvpn/nodes.json':
                return b'[{"tag":"hy2-hey-0"}]'
            if command == 'cat /etc/happvpn/hy2-priority':
                return b'hy2-hey-0\n'
            if command == 'cat /etc/happvpn/selection-mode':
                return b'auto'
            return b''
        candidates = [({'tag': 'ss-globalxm-0', 'address': 'ss.example',
                        'protocol': 'Shadowsocks'},
                       {'outbounds': [{'tag': 'ss-globalxm-0'}]})]
        with patch.object(routerctl, 'sing_backend', return_value=True), \
             patch.object(routerctl, 'parse_backup_candidates', return_value=candidates), \
             patch.object(routerctl, 'ssh', side_effect=fake_ssh), \
             patch.object(routerctl, '_hy2_switch', side_effect=RuntimeError('failed')), \
             patch.object(routerctl, '_wait_sing_ready'), \
             patch.object(routerctl, '_sing_exit_probe'):
            with self.assertRaisesRegex(RuntimeError, 'mevcut VPN korundu'):
                routerctl.append_backup('https://subs.example/sub/token')
        self.assertTrue(any(stdin == old_config and 'sing-box.json' in command
                            for command, stdin in calls))
        self.assertFalse(any('hy2-priority.new' in command for command, _ in calls))
        self.assertIn('printf auto > /etc/happvpn/selection-mode',
                      [command for command, _ in calls])


class CandidateProbeTests(unittest.TestCase):
    def test_ranks_all_reachable_profiles_by_router_latency(self):
        profiles = routerctl.parse_profiles(SAMPLE)
        def fake_ssh(command, stdin=None, timeout=60):
            if command.startswith('cat /tmp/happ-profile-rank-'):
                return b'ss-00\t1\t350\t1\nss-01\t1\t90\t1\n'
            return b''
        with patch.object(routerctl, 'ssh', side_effect=fake_ssh):
            ranked = routerctl.profile_candidates(profiles)
        self.assertEqual([node['tag'] for node, _ in ranked], ['ss-01', 'ss-00'])

    def test_exit_probe_connects_to_ipv4_destination(self):
        answer = [(routerctl.socket.AF_INET, routerctl.socket.SOCK_STREAM, 6,
                   '', ('34.160.111.145', 443))]
        with patch.object(routerctl.socket, 'getaddrinfo', return_value=answer) as lookup:
            request = routerctl.socks_ipv4_request('ifconfig.me', 443)
        lookup.assert_called_once_with('ifconfig.me', 443, routerctl.socket.AF_INET,
                                       routerctl.socket.SOCK_STREAM)
        self.assertEqual(request, b'\x05\x01\x00\x01\x22\xa0\x6f\x91\x01\xbb')

    def test_exit_ip_accepts_ipv4_and_ipv6_but_rejects_non_ip_response(self):
        self.assertEqual(routerctl.validated_exit_ip('65.109.188.233'), '65.109.188.233')
        self.assertEqual(routerctl.validated_exit_ip('2a01:4f9:c010:2f23::1'),
                         '2a01:4f9:c010:2f23::1')
        with self.assertRaisesRegex(RuntimeError, 'IP yanıtı geçersiz'):
            routerctl.validated_exit_ip('2a01:4f9:c010:2f23::1', version=4)
        with self.assertRaisesRegex(RuntimeError, 'IP yanıtı geçersiz'):
            routerctl.validated_exit_ip('<html>error</html>')

    def test_probe_checks_selected_server_without_changing_live_profile(self):
        with patch.object(routerctl, 'ssh', return_value=b'') as ssh, \
             patch.object(routerctl, 'active_test', return_value='203.0.113.1') as test_exit, \
             patch.object(routerctl, 'emit') as emit:
            routerctl.probe_profile(SAMPLE, 'ss-01')
        config = json.loads(ssh.call_args_list[0].kwargs['stdin'])
        self.assertEqual(config['server'], 'example.net')
        commands = '\n'.join(call.args[0] for call in ssh.call_args_list)
        self.assertNotIn('/etc/happvpn/', commands)
        self.assertNotIn('pass456', commands)
        self.assertIn('rm -f /tmp/happ-ss-probe.pid', commands)
        test_exit.assert_called_once_with(emit_result=False, remote_port=11083)
        self.assertEqual(emit.call_args.args[0]['exitIP'], '203.0.113.1')

    def test_auto_probe_falls_back_to_next_verified_server(self):
        profiles = routerctl.parse_profiles(SAMPLE)
        with patch.object(routerctl, 'profile_candidates', return_value=list(reversed(profiles))), \
             patch.object(routerctl, 'ssh', return_value=b''), \
             patch.object(routerctl, 'active_test', side_effect=[
                 RuntimeError('first server failed'), '203.0.113.2']) as test_exit, \
             patch.object(routerctl, 'emit') as emit:
            routerctl.probe_profile(SAMPLE)
        self.assertEqual(test_exit.call_count, 2)
        self.assertEqual(emit.call_args.args[0]['tag'], 'ss-00')

    def test_probe_failure_cleans_temporary_profile(self):
        with patch.object(routerctl, 'ssh', return_value=b'') as ssh, \
             patch.object(routerctl, 'active_test', side_effect=RuntimeError('TLS closed')):
            with self.assertRaisesRegex(RuntimeError, 'TLS closed'):
                routerctl.probe_profile(SAMPLE, 'ss-00')
        self.assertIn('rm -f /tmp/happ-ss-probe.pid', ssh.call_args_list[-1].args[0])


class DiagnosticBackupTests(unittest.TestCase):
    def test_archive_date_is_validated_before_ssh(self):
        with patch.object(routerctl, 'ssh') as ssh:
            with self.assertRaises(ValueError):
                routerctl.backup_read('2026-10-13;reboot')
        ssh.assert_not_called()

    def test_archive_listing_keeps_only_dated_files(self):
        listing = b'2026-10-13 2048\ninvalid 100\n2026-10-12 1024\n'
        with patch.object(routerctl, 'ssh', return_value=listing):
            self.assertEqual(routerctl.list_backups(), [
                {'date': '2026-10-13', 'size': 2048},
                {'date': '2026-10-12', 'size': 1024},
            ])


class RouterDiagnosticsTests(unittest.TestCase):
    def test_unreachable_router_still_produces_shareable_report(self):
        route = type('Route', (), {'stdout': 'gateway: 192.168.1.1\ninterface: en7\n'})()
        with patch.object(routerctl, 'ssh', side_effect=RuntimeError('No route to host')), \
             patch.object(routerctl.subprocess, 'run', return_value=route), \
             patch.object(routerctl, 'emit') as emit:
            routerctl.diagnostics()
        result = emit.call_args.args[0]
        self.assertTrue(result['ok'])
        self.assertFalse(result['routerReachable'])
        self.assertIn('No route to host', result['logs'])
        self.assertIn('interface: en7', result['logs'])

    def test_diagnostics_hide_subscription_credentials(self):
        report = routerctl._redact_report(
            'hysteria2://password@example.com:443 password=secret token: abc123')
        self.assertNotIn('password@example.com', report)
        self.assertNotIn('secret', report)
        self.assertNotIn('abc123', report)


if __name__ == '__main__':
    unittest.main()
