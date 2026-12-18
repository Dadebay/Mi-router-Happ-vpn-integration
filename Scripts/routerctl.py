#!/usr/bin/env python3
"""Local SSH controller for the Xiaomi 4C VPN gateway.

Subscription URLs and proxy credentials are never printed. Working router
profiles are restored when a candidate fails its exit check.
"""
import argparse
import base64
import hashlib
import hmac
from collections import Counter
import ipaddress
import io
import json
import os
import platform
import re
import shutil
import socket
import ssl
import subprocess
import sys
import tarfile
import time
import urllib.parse
import uuid
from pathlib import Path

HOME = Path.home() / '.happ-router'
MOVED_HOST = '10.77.77.1'  # lan-conflict.sh moves the router here when the modem uses 192.168.1.x


def _router_host():
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as probe:
        try:
            probe.connect((MOVED_HOST, 22))  # UDP: only picks the local address, sends nothing
            if probe.getsockname()[0].startswith('10.77.77.'):
                return MOVED_HOST
        except OSError:
            pass
    return '192.168.1.1'


HOST = _router_host()
SSH_KEY = HOME / 'router_rsa'
KNOWN_HOSTS = HOME / 'known_hosts'
ROUTER_SCRIPTS = ('mode.sh', 'expiry-check.sh', 'probe-nodes.lua', 'usage-sample.lua',
                  'dns-relay.lua', 'node-helper.lua', 'switch-node.sh',
                  'diagnostic-backup.sh')
SUPPORTED_CIPHERS = frozenset({
    'aes-128-gcm', 'aes-192-gcm', 'aes-256-gcm', 'chacha20-ietf-poly1305',
    'xchacha20-ietf-poly1305', 'aes-128-cfb', 'aes-192-cfb', 'aes-256-cfb',
    'aes-128-ctr', 'aes-192-ctr', 'aes-256-ctr', 'chacha20-ietf', 'salsa20',
})
SING_2022_CIPHERS = {'2022-blake3-aes-128-gcm': 16,
                     '2022-blake3-aes-256-gcm': 32,
                     '2022-blake3-chacha20-poly1305': 32}
CRON_ENTRIES = (
    '*/5 * * * * /etc/happvpn/expiry-check.sh',
    '* * * * * /etc/happvpn/usage-sample.lua',
    '*/30 * * * * /etc/happvpn/switch-node.sh auto',
    '5 0 * * * /etc/happvpn/diagnostic-backup.sh',
)
MAC_PATTERN = re.compile(r'[0-9a-f]{2}(?::[0-9a-f]{2}){5}')
BLOCKED_FILE = '/etc/happvpn/blocked-macs'
BLOCKED_NFT = '/etc/nftables.d/20-happ-router-block.nft'


def setup():
    HOME.mkdir(parents=True, exist_ok=True)
    os.chmod(HOME, 0o700)
    legacy = Path('/private/tmp/ferdinand-router')
    for source, target in ((legacy / 'router_rsa', SSH_KEY), (legacy / 'known_hosts', KNOWN_HOSTS)):
        if not target.exists() and source.exists():
            shutil.copy2(source, target)
            os.chmod(target, 0o600)
    if not SSH_KEY.exists() or not KNOWN_HOSTS.exists():
        raise RuntimeError('Router SSH anahtarı bulunamadı. Kurulum dosyalarını kontrol edin.')


def ssh(command, stdin=None, timeout=60):
    setup()
    args = ['/usr/bin/ssh', '-i', str(SSH_KEY), '-o', 'BatchMode=yes',
            '-o', 'ConnectTimeout=15', '-o', 'StrictHostKeyChecking=yes',
            '-o', f'UserKnownHostsFile={KNOWN_HOSTS}', '-o', 'HostKeyAlias=192.168.1.1',
            f'root@{HOST}', command]
    result = subprocess.run(args, input=stdin, capture_output=True, timeout=timeout)
    if result.returncode:
        message = result.stderr.decode('utf-8', 'replace').strip()
        raise RuntimeError(message or f'Router komutu başarısız ({result.returncode})')
    return result.stdout


def emit(value):
    print(json.dumps(value, ensure_ascii=False, separators=(',', ':')))


def script_directory():
    bundled = Path(__file__).parent / 'RouterScripts'
    return bundled if bundled.is_dir() else Path(__file__).parent


def sing_backend():
    return ssh('test -x /usr/bin/sing-box && test -d /etc/happvpn/hy2-profiles '
               '&& echo yes || true', timeout=15).strip() == b'yes'


def install_sing_helpers():
    board = json.loads(ssh('ubus call system board').decode('utf-8'))
    if board.get('board_name') != 'xiaomi,mi-router-4c':
        raise RuntimeError('Bu kurulum yalnızca Xiaomi Mi Router 4C için hazırlanmıştır.')
    source = script_directory()
    scripts = ('router-event.sh', 'mode.sh', 'dns-relay.lua', 'node-helper.lua',
               'happ-sing-failover.sh', 'happ-sing-delayed-start.sh',
               'expiry-check.sh', 'usage-sample.lua', 'diagnostic-backup.sh',
               'probe-latency.sh', 'lan-conflict.sh')
    for name in scripts:
        content = (source / name).read_bytes()
        ssh(f'umask 077; cat > /etc/happvpn/{name} && chmod 700 /etc/happvpn/{name}',
            stdin=content, timeout=20)
    ssh('umask 077; cat > /etc/init.d/happ-sing && chmod 755 /etc/init.d/happ-sing',
        stdin=(source / 'happ-sing.init').read_bytes(), timeout=20)
    ssh('umask 077; cat > /etc/hotplug.d/iface/95-happvpn && chmod 755 /etc/hotplug.d/iface/95-happvpn',
        stdin=(source / 'happ-wan-hotplug.sh').read_bytes(), timeout=20)
    rc = ('#!/bin/sh\n/etc/happvpn/happ-sing-delayed-start.sh '
          '>/dev/null 2>&1 &\nexit 0\n')
    ssh('umask 077; cat > /etc/rc.local && chmod 700 /etc/rc.local',
        stdin=rc.encode('ascii'), timeout=20)
    existing = ssh('crontab -l 2>/dev/null || true', timeout=20).decode().splitlines()
    retained = [line for line in existing if not any(item in line for item in (
        '/etc/happvpn/happ-sing-failover.sh', '/etc/happvpn/expiry-check.sh',
        '/etc/happvpn/sing-box-failover.sh', '/etc/happvpn/switch-node.sh',
        '/etc/happvpn/usage-sample.lua', '/etc/happvpn/diagnostic-backup.sh',
        '/etc/happvpn/probe-latency.sh'))]
    cron = '\n'.join(retained + [
        '* * * * * /etc/happvpn/happ-sing-failover.sh',
        '*/5 * * * * /etc/happvpn/expiry-check.sh',
        '* * * * * /etc/happvpn/usage-sample.lua',
        '*/5 * * * * /etc/happvpn/probe-latency.sh',
        '5 0 * * * /etc/happvpn/diagnostic-backup.sh']) + '\n'
    ssh('umask 077; cat > /etc/crontabs/root && /etc/init.d/cron restart',
        stdin=cron.encode('utf-8'), timeout=20)
    emit({'ok': True, 'note': 'Hysteria2 yardımcıları güncellendi; VPN profili korundu.'})


def install_helpers():
    board = json.loads(ssh('ubus call system board').decode('utf-8'))
    if board.get('board_name') != 'xiaomi,mi-router-4c':
        raise RuntimeError('Bu kurulum yalnızca Xiaomi Mi Router 4C için hazırlanmıştır.')
    requirements = ssh("for cmd in ss-local ss-redir lua5.3 nft iw uci; do command -v \"$cmd\" >/dev/null || echo \"$cmd\"; done; "
                       "lua5.3 -e 'require(\"socket\")' >/dev/null 2>&1 || echo lua-socket; "
                       "test -s /etc/happvpn/ss-client.json || echo ss-client-config; "
                       "test -s /etc/nftables.d/happvpn.nft || echo vpn-firewall",
                       timeout=20).decode('utf-8').splitlines()
    if requirements:
        raise RuntimeError('Router hazırlığı eksik: ' + ', '.join(requirements) +
                           '. OpenWrt/Shadowsocks temel kurulumu gerekli; çalışan ağ ayarları değiştirilmedi.')
    source = script_directory()
    missing = [name for name in (*ROUTER_SCRIPTS, 'happ-ss.init', 'happ-ss.nft')
               if not (source / name).is_file()]
    if missing:
        raise RuntimeError('Uygulama kurulum dosyaları eksik: ' + ', '.join(missing))
    ssh('umask 077; mkdir -p /etc/happvpn/profiles; '
        'active=$(cat /etc/happvpn/active-outbound 2>/dev/null || true); '
        'case "$active" in ss-*) suffix=${active#ss-}; '
        'case "$suffix" in ""|*[!0-9]*) ;; *) '
        'test -s "/etc/happvpn/profiles/$active.json" || '
        'cp /etc/happvpn/ss-client.json "/etc/happvpn/profiles/$active.json";; esac;; esac; '
        'test -s /etc/happvpn/selection-mode || printf auto > /etc/happvpn/selection-mode',
        timeout=20)
    for name in ROUTER_SCRIPTS:
        content = (source / name).read_bytes()
        staged = f'/etc/happvpn/.{name}.new'
        if name.endswith('.sh'):
            validate = f'sh -n {staged}'
        elif name.endswith('.lua'):
            validate = f'''lua5.3 -e 'assert(loadfile("{staged}"))' '''
        else:
            validate = f'test -s {staged}'
        ssh(f'umask 077; cat > /etc/happvpn/.{name}.new && '
            f'chmod 755 /etc/happvpn/.{name}.new && '
            f'{validate} && '
            f'mv /etc/happvpn/.{name}.new /etc/happvpn/{name}',
            stdin=content, timeout=20)
    ssh('umask 077; cat > /etc/happvpn/happvpn.nft.vpn.ss && '
        'chmod 600 /etc/happvpn/happvpn.nft.vpn.ss',
        stdin=(source / 'happ-ss.nft').read_bytes(), timeout=20)
    ssh('umask 077; cat > /etc/init.d/happ-ss && chmod 755 /etc/init.d/happ-ss && '
        '/etc/init.d/happ-ss enable',
        stdin=(source / 'happ-ss.init').read_bytes(), timeout=20)
    # Keep user-defined cron jobs and replace only the entries owned by HappRouter.
    existing = ssh('crontab -l 2>/dev/null || true', timeout=20).decode('utf-8').splitlines()
    retained = [line for line in existing if not any('/etc/happvpn/' + name in line
                for name in ROUTER_SCRIPTS)]
    cron = '\n'.join(retained + list(CRON_ENTRIES)) + '\n'
    ssh('umask 077; cat > /tmp/happvpn-cron.new && '
        'crontab /tmp/happvpn-cron.new && rm /tmp/happvpn-cron.new && '
        '/etc/init.d/cron enable && /etc/init.d/cron restart',
        stdin=cron.encode('utf-8'), timeout=30)
    # Direct mode stays active until a real VPN exit test succeeds.
    emit({'ok': True, 'note': 'Router yardımcıları ve ölçüm görevleri kuruldu. '
          'Yeni sunucuyu eklemeden önce profili kontrol edin.'})


def diagnostics():
    header = 'HappRouter tanı raporu · ' + time.strftime('%Y-%m-%d %H:%M:%S UTC', time.gmtime())
    command = r'''printf '__BOARD__\n'; ubus call system board 2>/dev/null
printf '\n__WAN__\n'; ifstatus wan 2>/dev/null
printf '\n__ROUTES__\n'; ip -4 route show default 2>/dev/null
printf '\n__LAN__\n'; ip -4 addr show dev br-lan 2>/dev/null
printf '\n__VPN__\n'; cat /etc/happvpn/mode 2>/dev/null; printf '\n'
cat /etc/happvpn/active-outbound 2>/dev/null; printf '\n'
cat /etc/happvpn/selection-mode 2>/dev/null; printf '\n'
netstat -lnt 2>/dev/null | grep -E ':1080 |:12345 |:5354 ' || true
printf '\n__SYSTEM__\n'; cat /proc/uptime; grep -E 'MemTotal:|MemAvailable:' /proc/meminfo; df -k /overlay
printf '\n__EVENTS__\n'; tail -n 100 /etc/happvpn/events.log 2>/dev/null
printf '\n__RECENT__\n'; logread 2>/dev/null | grep -E 'happvpn|happ-sing|sing-box|dns-relay|netifd' | grep -v 'cron.err crond' | tail -n 30'''
    try:
        raw = ssh(command, timeout=35).decode('utf-8', 'replace')
    except Exception as exc:
        try:
            route = subprocess.run(['/sbin/route', '-n', 'get', HOST],
                                   capture_output=True, text=True, timeout=5)
            route_output = route.stdout
        except (OSError, subprocess.TimeoutExpired):
            route_output = ''
        route_info = '\n'.join(line.strip() for line in route_output.splitlines()
                               if line.strip().startswith(('gateway:', 'interface:')))
        output = (f'{header}\n\nROUTER ERİŞİLEMİYOR\n'
                  f'SSH: {exc}\n'
                  f'Mac yönlendirmesi:\n{route_info or "Bilinmiyor"}\n\n'
                  'Mac bilgisayarını HappVPN Wi-Fi ağına veya router LAN portuna bağlayın. '
                  f'Router açıldıktan sonra {HOST} adresini tekrar deneyin. '
                  'Router erişilemiyorsa içindeki olay kaydı okunamaz; bu rapor bağlantı hatasını saklar.')
        emit({'ok': True, 'logs': _redact_report(output), 'routerReachable': False})
        return
    sections = {}
    parts = re.split(r'__(BOARD|WAN|ROUTES|LAN|VPN|SYSTEM|EVENTS|RECENT)__\n', raw)
    for index in range(1, len(parts) - 1, 2):
        sections[parts[index]] = parts[index + 1].strip()
    try:
        wan = json.loads(sections.get('WAN', '') or '{}')
    except json.JSONDecodeError:
        wan = {}
    wan_up = wan.get('up') is True
    wan_ip = next((entry.get('address') for entry in wan.get('ipv4-address', [])
                   if entry.get('address')), None)
    vpn_lines = sections.get('VPN', '').splitlines()
    mode = vpn_lines[0] if vpn_lines else 'bilinmiyor'
    node = vpn_lines[1] if len(vpn_lines) > 1 else 'bilinmiyor'
    listeners = sections.get('VPN', '')
    vpn_ready = ':1080 ' in listeners and ':12345 ' in listeners
    issues = []
    if not wan_up or not wan_ip:
        issues.append('WAN IP yok: ofis internet kablosunu WAN portuna ve DHCP hizmetini kontrol edin.')
    try:
        if wan_ip and ipaddress.ip_address(wan_ip) in ipaddress.ip_network('192.168.1.0/24'):
            issues.append('WAN ve router LAN aynı 192.168.1.0/24 ağında: adres çakışması var.')
    except ValueError:
        pass
    if mode == 'vpn' and not vpn_ready:
        issues.append('VPN dinleyicileri kapalı: açılış sürebilir veya Sing-box başlatılamadı.')
    exit_result = 'Test edilmedi'
    if wan_up and vpn_ready and mode == 'vpn':
        try:
            exit_result = _sing_exit_probe()
        except Exception as exc:
            exit_result = 'HATA: ' + str(exc)
            issues.append('VPN çıkış testi başarısız; ayrıntı aşağıdaki olaylarda.')
    if not issues:
        issues.append('Belirgin hata yok. VPN çıkışı ve telefon erişimini kontrol edin.')
    output = (f'{header}\n\nDURUM\n'
              f'Router: erişilebilir\nWAN: {"hazır" if wan_up else "kapalı"} · '
              f'IP {wan_ip or "yok"} · protokol {wan.get("proto", "bilinmiyor")}\n'
              f'VPN modu: {mode} · sunucu: {node} · dinleyiciler: '
              f'{"hazır" if vpn_ready else "kapalı"}\n'
              f'VPN çıkışı: {exit_result}\n\n'
              'BULGULAR\n' + '\n'.join('- ' + issue for issue in issues) + '\n\n'
              'VARSAYILAN ROTA\n' + (sections.get('ROUTES') or 'Yok') + '\n\n'
              'LAN\n' + (sections.get('LAN') or 'Yok') + '\n\n'
              'SİSTEM\n' + (sections.get('SYSTEM') or 'Yok') + '\n\n'
              'KALICI OLAYLAR\n' + (sections.get('EVENTS') or 'Henüz olay yok') + '\n\n'
              'SON SİSTEM OLAYLARI\n' + (sections.get('RECENT') or 'Yok'))
    emit({'ok': True, 'logs': _redact_report(output)[:32000], 'routerReachable': True,
          'wanUp': wan_up, 'vpnReady': vpn_ready})


def _redact_report(value):
    value = re.sub(r'(?i)(?:https?|hysteria2|hy2|ss)://[^\s]+', '[adres gizlendi]', value)
    value = re.sub(r'(?i)\b(password|passwd|token|secret)\s*[:=]\s*[^\s,;]+',
                   r'\1=[gizlendi]', value)
    return re.sub(r'\b[0-9a-fA-F]{8}-[0-9a-fA-F-]{27,}\b', '[kimlik gizlendi]', value)


def list_backups():
    raw = ssh("for file in /etc/happvpn/backups/????-??-??.tar.gz; do "
              "[ -f \"$file\" ] || continue; "
              "name=${file##*/}; printf '%s %s\\n' \"${name%.tar.gz}\" \"$(wc -c < \"$file\")\"; "
              "done", timeout=20).decode('utf-8', 'replace')
    backups = []
    for line in raw.splitlines():
        match = re.fullmatch(r'(\d{4}-\d{2}-\d{2})\s+(\d+)', line.strip())
        if match:
            backups.append({'date': match.group(1), 'size': int(match.group(2))})
    return sorted(backups, key=lambda entry: entry['date'], reverse=True)


def backup_list():
    emit({'ok': True, 'backups': list_backups()})


def backup_now():
    ssh('/etc/happvpn/diagnostic-backup.sh', timeout=40)
    emit({'ok': True, 'note': 'Tanı yedeği router üzerinde oluşturuldu.',
          'backups': list_backups()})


def backup_read(day):
    if not day or not re.fullmatch(r'\d{4}-\d{2}-\d{2}', day):
        raise ValueError('Geçerli bir yedek günü seçin.')
    output = ssh(f'tar -xOzf /etc/happvpn/backups/{day}.tar.gz diagnostics.txt',
                 timeout=25).decode('utf-8', 'replace')[:32000]
    output = re.sub(r'(?:https?|ss)://[^\s]+', '[adres gizlendi]', output)
    output = re.sub(r'(?i)(password|passwd|token|secret)\s*[:=]\s*[^\s,;]+',
                    r'\1=[gizlendi]', output)
    emit({'ok': True, 'logs': output})


def device_hwid():
    # HAPP_HWID (the real Happ app's id, set in the UI) wins; else a stable per-Mac id.
    override = os.environ.get('HAPP_HWID', '').strip()
    if override:
        if not re.fullmatch(r'[0-9A-Za-z]{8,64}', override):
            raise ValueError('HWID geçersiz.')
        return override
    out = subprocess.run(['/usr/sbin/ioreg', '-rd1', '-c', 'IOPlatformExpertDevice'],
                         capture_output=True, text=True, timeout=10).stdout
    match = re.search(r'"IOPlatformUUID" = "([0-9A-Fa-f-]{36})"', out)
    if not match:
        raise RuntimeError('Mac cihaz kimliği okunamadı.')
    return hashlib.sha256(('happrouter:' + match.group(1)).encode()).hexdigest()[:16]


def _b64_lenient(value):
    value = ''.join(value.split()).rstrip('=')
    return base64.b64decode(value + '=' * (-len(value) % 4), altchars=b'-_', validate=True)


def _swap_pairs(data):
    out = bytearray(data)
    for i in range(0, len(out) - 1, 2):
        out[i], out[i + 1] = out[i + 1], out[i]
    return bytes(out)


def _der_items(data):
    items, i = [], 0
    while i < len(data):
        tag, length = data[i], data[i + 1]
        i += 2
        if length & 0x80:
            count = length & 0x7f
            length = int.from_bytes(data[i:i + count], 'big')
            i += count
        items.append((tag, data[i:i + length]))
        i += length
    return items


def _rsa_key(pkcs8):
    # PrivateKeyInfo { version, algorithm, OCTET STRING { RSAPrivateKey { 0, n, e, d, ... } } }
    info = _der_items(_der_items(pkcs8)[0][1])
    rsa = _der_items(_der_items(info[2][1])[0][1])
    return int.from_bytes(rsa[1][1], 'big'), int.from_bytes(rsa[3][1], 'big')


def _rsa_pkcs1_decrypt(key, ciphertext):
    n, d = key
    size = (n.bit_length() + 7) // 8
    block = pow(int.from_bytes(ciphertext, 'big'), d, n).to_bytes(size, 'big')
    if block[:2] != b'\x00\x02' or b'\x00' not in block[2:]:
        raise ValueError('crypt5 RSA çözümü geçersiz.')
    return block[block.index(b'\x00', 2) + 1:]


def _chacha_block(key, counter, nonce):
    def rotl(v, c):
        return ((v << c) & 0xffffffff) | (v >> (32 - c))
    state = [0x61707865, 0x3320646e, 0x79622d32, 0x6b206574]
    state += [int.from_bytes(key[i:i + 4], 'little') for i in range(0, 32, 4)]
    state += [counter] + [int.from_bytes(nonce[i:i + 4], 'little') for i in range(0, 12, 4)]
    x = state[:]
    def quarter(a, b, c, d):
        x[a] = (x[a] + x[b]) & 0xffffffff; x[d] = rotl(x[d] ^ x[a], 16)
        x[c] = (x[c] + x[d]) & 0xffffffff; x[b] = rotl(x[b] ^ x[c], 12)
        x[a] = (x[a] + x[b]) & 0xffffffff; x[d] = rotl(x[d] ^ x[a], 8)
        x[c] = (x[c] + x[d]) & 0xffffffff; x[b] = rotl(x[b] ^ x[c], 7)
    for _ in range(10):
        quarter(0, 4, 8, 12); quarter(1, 5, 9, 13); quarter(2, 6, 10, 14); quarter(3, 7, 11, 15)
        quarter(0, 5, 10, 15); quarter(1, 6, 11, 12); quarter(2, 7, 8, 13); quarter(3, 4, 9, 14)
    return b''.join(((x[i] + state[i]) & 0xffffffff).to_bytes(4, 'little') for i in range(16))


def _chacha20_poly1305_decrypt(key, nonce, data):
    ciphertext, tag = data[:-16], data[-16:]
    r = int.from_bytes(_chacha_block(key, 0, nonce)[:16], 'little') & 0x0ffffffc0ffffffc0ffffffc0fffffff
    s = int.from_bytes(_chacha_block(key, 0, nonce)[16:32], 'little')
    padded = ciphertext + b'\x00' * (-len(ciphertext) % 16)
    padded += (0).to_bytes(8, 'little') + len(ciphertext).to_bytes(8, 'little')
    acc = 0
    for i in range(0, len(padded), 16):
        acc = (acc + int.from_bytes(padded[i:i + 16] + b'\x01', 'little')) * r % ((1 << 130) - 5)
    expected = ((acc + s) & ((1 << 128) - 1)).to_bytes(16, 'little')
    if not hmac.compare_digest(expected, tag):
        raise ValueError('crypt5 doğrulaması başarısız.')
    out = bytearray()
    for block, offset in enumerate(range(0, len(ciphertext), 64), 1):
        stream = _chacha_block(key, block, nonce)
        out += bytes(a ^ b for a, b in zip(ciphertext[offset:offset + 64], stream))
    return bytes(out)


def decrypt_crypt5(link):
    """happ://crypt5/... -> the plain subscription URL (RSA PKCS1v15 + ChaCha20-Poly1305)."""
    payload = link.strip()[len('happ://crypt5/'):].encode('ascii')
    # ABCD -> CDAB per complete 4-byte block (self-inverse)
    shuffled = bytearray(payload)
    for i in range(0, len(shuffled) - len(shuffled) % 4, 4):
        shuffled[i:i + 4] = shuffled[i + 2:i + 4] + shuffled[i:i + 2]
    marker = bytes(shuffled[:4] + shuffled[-4:]).decode('ascii', 'replace')
    keys = json.loads((Path(__file__).parent / 'crypt5-keys.json').read_text())
    if marker not in keys:
        raise ValueError('Bilinmeyen crypt5 sürümü.')
    key = _rsa_key(base64.b64decode(keys[marker]))
    body = bytes(shuffled[4:-4])
    prefer_salted = len(body) > 12 and not 48 <= body[12] <= 57
    error = None
    for salted in (prefer_salted, not prefer_salted):
        try:
            start = 22 if salted else 12
            end = start
            while end < len(body) and 48 <= body[end] <= 57:
                end += 1
            length = int(body[start:end])
            packed = body[end:]
            encrypted_url = packed[1:length + 1].decode('ascii')
            rsa_value = _b64_lenient(_swap_pairs(
                _rsa_pkcs1_decrypt(key, _b64_lenient(packed[length + 1:].decode('ascii')))).decode('ascii'))
            if len(rsa_value) != 32:
                raise ValueError('crypt5 anahtarı geçersiz.')
            if salted:
                salt = body[14:22]
                rsa_value = bytes(b ^ salt[i % 8] for i, b in enumerate(rsa_value))
            inner = _chacha20_poly1305_decrypt(rsa_value, body[:12], _b64_lenient(encrypted_url))
            return _b64_lenient(_swap_pairs(inner).decode('ascii')).decode('utf-8')
        except (ValueError, IndexError, UnicodeError) as exc:
            error = error or exc
    raise ValueError('Happ crypt5 bağlantısı çözülemedi.') from error


def fetch_subscription(url):
    parsed = urllib.parse.urlsplit(url)
    if parsed.scheme != 'https' or not parsed.hostname:
        raise ValueError('Abonelik adresi https:// ile başlamalı.')
    try:
        response = subprocess.run(
            ['/usr/bin/curl', '--fail', '--silent', '--show-error', '--location',
             '--proto', '=https', '--proto-redir', '=https', '--max-time', '20',
             '--retry', '5', '--retry-all-errors', '--retry-delay', '1',
             '--max-filesize', str(512 * 1024 + 1), '--user-agent', 'Happ/4.8.0',
             '-H', f'x-hwid: {device_hwid()}', '-H', 'x-device-os: macOS',
             '-H', f'x-ver-os: {platform.mac_ver()[0]}', '-H', 'x-device-model: Mac',
             '--', url], capture_output=True, timeout=70)
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise RuntimeError('Abonelik adresi okunamadı. İnternet bağlantısını kontrol edin.') from exc
    if response.returncode:
        raise RuntimeError('Abonelik adresi okunamadı. İnternet bağlantısını kontrol edin.')
    raw = response.stdout
    if len(raw) > 512 * 1024:
        raise ValueError('Abonelik yanıtı çok büyük.')
    text = raw.decode('utf-8', 'replace').strip()
    if not any(line.strip().startswith(('ss://', 'vless://')) for line in text.splitlines()):
        try:
            compact = ''.join(text.split())
            decoded = base64.b64decode(compact + '=' * (-len(compact) % 4),
                                       altchars=b'-_', validate=True).decode('utf-8')
            if '://' in decoded:
                text = decoded
        except (ValueError, UnicodeError):
            pass
    return text


def _base64_text(value):
    try:
        return base64.b64decode(value + '=' * (-len(value) % 4),
                                altchars=b'-_', validate=True).decode('utf-8')
    except (ValueError, UnicodeError) as exc:
        raise ValueError('Shadowsocks bağlantı biçimi geçersiz.') from exc


def _validated_server(address, port, method, password, allow_2022=False):
    if not isinstance(address, str) or not re.fullmatch(r'[A-Za-z0-9.:-]{1,253}', address):
        raise ValueError('Sunucu adresi geçersiz.')
    if address in ('0.0.0.0', '127.0.0.1', '::1'):
        raise ValueError('Yerel adres VPN sunucusu olamaz.')
    if type(port) is not int or not 1 <= port <= 65535:
        raise ValueError('Sunucu portu geçersiz.')
    if method not in SUPPORTED_CIPHERS and not (allow_2022 and method in SING_2022_CIPHERS):
        raise ValueError('Bu Shadowsocks şifreleme yöntemi router tarafından desteklenmiyor.')
    if not isinstance(password, str) or not 1 <= len(password) <= 512:
        raise ValueError('Sunucu parolası geçersiz.')
    if method in SING_2022_CIPHERS:
        keys = password.split(':')
        if len(keys) not in (1, 2):
            raise ValueError('Shadowsocks 2022 anahtar biçimi geçersiz.')
        for key in keys:
            try:
                decoded = base64.b64decode(key, validate=True)
            except (ValueError, base64.binascii.Error) as exc:
                raise ValueError('Shadowsocks 2022 anahtar biçimi geçersiz.') from exc
            if len(decoded) != SING_2022_CIPHERS[method]:
                raise ValueError('Shadowsocks 2022 anahtar uzunluğu geçersiz.')
    return {'server': address, 'server_port': port, 'password': password,
            'method': method, 'local_address': '127.0.0.1', 'local_port': 1080,
            'timeout': 30}


def _parse_ss_uri(value, allow_2022=False):
    if not value.startswith('ss://'):
        raise ValueError('Shadowsocks bağlantısı ss:// ile başlamalı.')
    body, _, fragment = value[5:].partition('#')
    authority, _, query = body.partition('?')
    if urllib.parse.parse_qs(query).get('plugin'):
        raise ValueError('Eklenti kullanan Shadowsocks sunucusu desteklenmiyor.')
    if '@' not in authority:
        authority = _base64_text(authority)
    if '@' not in authority:
        raise ValueError('Shadowsocks bağlantı biçimi geçersiz.')
    credentials, host_port = authority.rsplit('@', 1)
    credentials = urllib.parse.unquote(credentials)
    if ':' not in credentials:
        credentials = _base64_text(credentials)
    if ':' not in credentials:
        raise ValueError('Shadowsocks kimlik bilgileri geçersiz.')
    method, password = credentials.split(':', 1)
    host = urllib.parse.urlsplit('ss://' + host_port)
    try:
        port = host.port
    except ValueError as exc:
        raise ValueError('Shadowsocks portu geçersiz.') from exc
    config = _validated_server(host.hostname, port, method, password, allow_2022=allow_2022)
    name = urllib.parse.unquote(fragment) or host.hostname
    return name, config


def _profile_entries(source):
    entries = []
    if source.startswith('{'):
        try:
            document = json.loads(source)
        except json.JSONDecodeError as exc:
            raise ValueError('Sunucu JSON biçimi geçersiz.') from exc
        if not isinstance(document, dict):
            raise ValueError('Sunucu JSON biçimi geçersiz.')
        remarks = document.get('remarks')
        for outbound in document.get('outbounds', []):
            if not isinstance(outbound, dict) or outbound.get('protocol') != 'shadowsocks':
                continue
            for server in outbound.get('settings', {}).get('servers', []):
                if not isinstance(server, dict):
                    continue
                config = _validated_server(server.get('address'), server.get('port'),
                                           server.get('method'), server.get('password'))
                entries.append((remarks if isinstance(remarks, str) else 'Happ sunucusu', config))
    else:
        for line in source.splitlines():
            line = line.strip()
            if line.startswith('ss://'):
                entries.append(_parse_ss_uri(line))
    return entries


def expand_happ_links(source):
    """Replace happ://crypt5/ lines with the HTTPS subscription URL they hide."""
    lines = []
    for line in source.strip().splitlines():
        line = line.strip()
        if line.startswith('happ://crypt5/'):
            line = decrypt_crypt5(line).strip()
            if not line.startswith('https://'):
                raise ValueError('Happ bağlantısı HTTPS aboneliği içermiyor.')
        lines.append(line)
    return '\n'.join(lines)


def parse_profiles(source):
    source = expand_happ_links(source)
    source = source.strip()
    if len(source) > 512 * 1024:
        raise ValueError('Profil çok büyük.')
    if source.startswith('happ://'):
        raise ValueError('Şifreli Happ bağlantısını router açamıyor. Happ içinden "Copy Server JSON" ile sunucuyu kopyalayın.')
    lines = [line.strip() for line in source.splitlines() if line.strip()]
    urls = [line for line in lines if line.startswith('https://')]
    fetched_texts = []
    if urls:
        if len(lines) != len(urls) or len(urls) > 2:
            raise ValueError('En fazla iki HTTPS abonelik adresi girin; her adres ayrı satırda olmalı.')
        entries = []
        for url in urls:
            provider = urllib.parse.urlsplit(url).hostname or 'Abonelik'
            fetched = fetch_subscription(url)
            fetched_texts.append(fetched)
            for name, config in _profile_entries(fetched):
                label = f'{provider} · {name}' if len(urls) > 1 else name
                entries.append((label, config))
    else:
        entries = _profile_entries(source)
    if not entries:
        protocols = Counter()
        for text in fetched_texts or [source]:
            for line in text.splitlines():
                scheme = line.strip().split('://', 1)[0].lower()
                if scheme in ('hysteria2', 'hy2'):
                    protocols['Hysteria2'] += 1
                elif scheme in ('vless', 'vmess', 'trojan'):
                    protocols[scheme.upper() if scheme != 'trojan' else 'Trojan'] += 1
        if protocols:
            summary = ', '.join(f'{count} {name}' for name, count in protocols.items())
            raise ValueError(f'Bu abonelikte {summary} profili var; Shadowsocks (ss://) yok. '
                             'Bu router sürümü yalnız Shadowsocks kullanır. Sağlayıcıdan '
                             'Shadowsocks aboneliği veya ss:// bağlantısı alın.')
        raise ValueError('Desteklenen Shadowsocks sunucusu bulunamadı. Happ içinden "Copy Server JSON" kullanın.')
    if len(entries) > 200:
        raise ValueError('Profil listesi çok büyük.')
    profiles = []
    for index, (name, config) in enumerate(entries):
        clean_name = re.sub(r'[\x00-\x1f\x7f]+', ' ', name).strip()[:80] or 'Happ sunucusu'
        node = {'tag': f'ss-{index:02d}', 'name': clean_name,
                'address': config['server'], 'port': config['server_port'], 'country': ''}
        profiles.append((node, config))
    return profiles


# shortcut: the ISP drops TLS ClientHellos whose SNI is a blocked name, so VLESS nodes are dialled
# with this allowed SNI and no cert check; the real Host stays inside the encrypted WebSocket.
VLESS_FRONT_SNI = 'google.com'


def _vless_ws_outbound(line, tag):
    """vless://...type=ws&security=tls -> sing-box outbound, or None for transports sing-box lacks."""
    parsed = urllib.parse.urlsplit(line)
    query = {key: values[0] for key, values in urllib.parse.parse_qs(parsed.query).items()}
    host = parsed.hostname
    try:
        port = parsed.port
        user = uuid.UUID(urllib.parse.unquote(parsed.username or ''))
    except ValueError:
        return None
    if (query.get('type') != 'ws' or query.get('security') != 'tls' or not port
            or not host or host == 'localhost' or not re.fullmatch(r'[A-Za-z0-9.:-]{1,253}', host)):
        return None
    ws_host = query.get('host') or query.get('sni') or host
    path = query.get('path') or '/'
    if not re.fullmatch(r'[A-Za-z0-9.-]{1,253}', ws_host) or not path.startswith('/') or len(path) > 256:
        return None
    return {'type': 'vless', 'tag': tag, 'server': host, 'server_port': port, 'uuid': str(user),
            # no uTLS: its Chrome hello is ~1.5x slower per connection on this MIPS CPU (measured)
            'tls': {'enabled': True, 'server_name': VLESS_FRONT_SNI, 'insecure': True,
                    'alpn': ['http/1.1']},
            'transport': {'type': 'ws', 'path': path, 'headers': {'Host': ws_host}}}


def parse_hy2_profiles(source):
    source = expand_happ_links(source)
    if len(source) > 512 * 1024:
        raise ValueError('Profil çok büyük.')
    lines = [line.strip() for line in source.splitlines() if line.strip()]
    urls = [line for line in lines if line.startswith('https://')]
    if urls and (len(lines) != len(urls) or len(urls) > 2):
        raise ValueError('En fazla iki HTTPS abonelik adresi girin; her adres ayrı satırda olmalı.')
    if not urls and any(not line.startswith(('hysteria2://', 'hy2://', 'vless://')) for line in lines):
        raise ValueError('Hysteria2/VLESS bağlantısı veya HTTPS aboneliği girin.')
    sources = [(urllib.parse.urlsplit(url).hostname or 'Abonelik', fetch_subscription(url))
               for url in urls] if urls else [('manual', source)]
    profiles = []
    provider_counts = Counter()
    for provider, content in sources:
        slug = re.sub(r'[^a-z0-9]+', '-', provider.split('.')[0].lower()).strip('-')[:16]
        if not slug:
            slug = 'provider'
        for line in content.splitlines():
            line = line.strip()
            if line.startswith('vless://'):
                tag = f'hy2-{slug}-vl{provider_counts[slug]}'
                outbound = _vless_ws_outbound(line, tag)
                if outbound:
                    provider_counts[slug] += 1
                    name = urllib.parse.unquote(urllib.parse.urlsplit(line).fragment) or outbound['server']
                    if len(urls) > 1:
                        name = f'{provider} · {name}'
                    name = re.sub(r'[\x00-\x1f\x7f]+', ' ', name).strip()[:80]
                    profiles.append(({'tag': tag, 'name': name, 'address': outbound['server'],
                                      'port': outbound['server_port'], 'country': '',
                                      'protocol': 'VLESS'}, _sing_config(outbound)))
                continue
            if not line.startswith(('hysteria2://', 'hy2://')):
                continue
            parsed = urllib.parse.urlsplit(line)
            try:
                port = parsed.port
            except ValueError as exc:
                raise ValueError('Hysteria2 portu geçersiz.') from exc
            host = parsed.hostname
            if not host or not re.fullmatch(r'[A-Za-z0-9.:-]{1,253}', host) or not port:
                raise ValueError('Hysteria2 sunucu adresi geçersiz.')
            password = urllib.parse.unquote(parsed.username or '')
            if not 1 <= len(password) <= 512:
                raise ValueError('Hysteria2 parolası geçersiz.')
            query = urllib.parse.parse_qs(parsed.query)
            sni = query.get('sni', [host])[0]
            if not re.fullmatch(r'[A-Za-z0-9.:-]{1,253}', sni):
                raise ValueError('Hysteria2 TLS sunucu adı geçersiz.')
            tag = f'hy2-{slug}-{provider_counts[slug]}'
            provider_counts[slug] += 1
            outbound = {'type': 'hysteria2', 'tag': tag, 'server': host,
                        'server_port': port, 'password': password,
                        'tls': {'enabled': True, 'server_name': sni}}
            obfs = query.get('obfs', [''])[0]
            if obfs:
                if obfs != 'salamander':
                    raise ValueError('Bu Hysteria2 karıştırma yöntemi desteklenmiyor.')
                obfs_password = query.get('obfs-password', [''])[0]
                if not obfs_password and 'fm' in query:
                    try:
                        fm = json.loads(query['fm'][0])
                        obfs_password = fm['udp'][0]['settings']['password']
                    except (ValueError, KeyError, IndexError, TypeError) as exc:
                        raise ValueError('Hysteria2 karıştırma ayarı geçersiz.') from exc
                if not obfs_password:
                    raise ValueError('Hysteria2 karıştırma parolası eksik.')
                outbound['obfs'] = {'type': 'salamander', 'password': obfs_password}
            config = {
                'log': {'level': 'warn'},
                'inbounds': [
                    {'type': 'socks', 'tag': 'socks-in', 'listen': '127.0.0.1',
                     'listen_port': 1080},
                    {'type': 'redirect', 'tag': 'redirect-in', 'listen': '0.0.0.0',
                     'listen_port': 12345},
                ],
                'outbounds': [outbound], 'route': {'final': tag},
            }
            name = urllib.parse.unquote(parsed.fragment) or host
            if len(urls) > 1:
                name = f'{provider} · {name}'
            name = re.sub(r'[\x00-\x1f\x7f]+', ' ', name).strip()[:80]
            profiles.append(({'tag': tag, 'name': name, 'address': host,
                              'port': port, 'country': '', 'protocol': 'Hysteria2'}, config))
    if not profiles:
        raise ValueError('Bu abonelikte Hysteria2 veya VLESS WebSocket sunucusu bulunamadı.')
    if len(profiles) > 50:
        raise ValueError('Profil listesi çok büyük.')
    return profiles


def node_preview(source):
    profiles = parse_hy2_profiles(source) if sing_backend() else parse_profiles(source)
    emit({'ok': True, 'count': len(profiles), 'nodes': [node for node, _ in profiles],
          'note': 'Sunucu profilleri okundu; bağlantı henüz test edilmedi.'})


def profile_candidates(profiles, selected_tag=None):
    if selected_tag:
        selected = next((entry for entry in profiles if entry[0]['tag'] == selected_tag), None)
        if selected is None:
            raise ValueError('Seçilen sunucu bu profilde bulunamadı.')
        return [selected]
    if len(profiles) == 1:
        return profiles

    prefix = f'/tmp/happ-profile-rank-{os.getpid()}'
    source, results, script = prefix + '.tsv', prefix + '.results', prefix + '.lua'
    probes = ''.join(f'{node["tag"]}\t{node["address"]}\t{node["port"]}\n'
                     for node, _ in profiles)
    try:
        ssh(f'umask 077; cat > {source}', stdin=probes.encode('utf-8'))
        ssh(f'umask 077; cat > {script}',
            stdin=(script_directory() / 'probe-nodes.lua').read_bytes())
        ssh(f'lua5.3 {script} {source} {results}',
            timeout=max(30, min(450, len(profiles) * 3 + 10)))
        measurements = ssh(f'cat {results}').decode('ascii', 'replace')
    finally:
        try:
            ssh(f'rm -f {source} {results} {results}.tmp {script}')
        except Exception:
            pass

    by_tag = {node['tag']: (node, config) for node, config in profiles}
    ranked = []
    for line in measurements.splitlines():
        parts = line.split('\t')
        if len(parts) != 4 or parts[0] not in by_tag or parts[1] != '1':
            continue
        try:
            delay = int(parts[2])
        except ValueError:
            continue
        if delay >= 0:
            ranked.append((delay, by_tag[parts[0]]))
    ranked.sort(key=lambda entry: entry[0])
    if not ranked:
        raise RuntimeError('Eklenen sunuculara router üzerinden ulaşılamadı; çalışan VPN korundu.')
    return [entry for _, entry in ranked]


def probe_profile(source, selected_tag=None):
    profiles = parse_profiles(source)
    candidates = profile_candidates(profiles, selected_tag)
    candidate = '/tmp/happ-ss-probe.json'
    pid = '/tmp/happ-ss-probe.pid'
    log = '/tmp/happ-ss-probe.log'
    last_error = None
    for node, config in candidates:
        try:
            ssh(f'umask 077; cat > {candidate} && chmod 600 {candidate}',
                stdin=json.dumps(config, ensure_ascii=False).encode('utf-8'), timeout=20)
            ssh(f'ss-local -c {candidate} -b 127.0.0.1 -l 11083 '
                f'-f {pid} >{log} 2>&1', timeout=15)
            exit_ip = active_test(emit_result=False, remote_port=11083)
            emit({'ok': True, 'exitIP': exit_ip, 'tag': node['tag'],
                  'note': 'En uygun çalışan sunucu doğrulandı; kurulu profil değiştirilmedi.'})
            return
        except Exception as exc:
            last_error = exc
        finally:
            ssh(f'if [ -s {pid} ]; then kill $(cat {pid}) 2>/dev/null || true; fi; '
                f'rm -f {pid} {candidate} {log}', timeout=15)
    if selected_tag and last_error:
        raise RuntimeError(f'Yeni sunucunun VPN çıkışı doğrulanamadı: {last_error}') from last_error
    raise RuntimeError('Eklenen sunucuların VPN çıkışı doğrulanamadı; çalışan profil korundu.') from last_error


def _cleanup_candidate():
    try:
        ssh('rm -f /tmp/happ-ss-candidate.json /tmp/happ-ss-candidate.log', timeout=15)
    except Exception:
        pass


def install_profile(source, expires_at, selected_tag=None):
    if not isinstance(expires_at, int) or expires_at < int(time.time()):
        raise ValueError('Gelecekteki abonelik bitiş tarihini seçin.')
    profiles = parse_profiles(source)
    if selected_tag and not any(node['tag'] == selected_tag for node, _ in profiles):
        raise ValueError('Seçilen sunucu bu profilde bulunamadı.')
    previous_selection = ssh('cat /etc/happvpn/selection-mode 2>/dev/null || echo auto').decode('ascii').strip()
    if previous_selection not in ('auto', 'manual'):
        previous_selection = 'auto'
    previous_mode = ssh('cat /etc/happvpn/mode 2>/dev/null || echo vpn').decode('ascii').strip()
    switched = False
    commit_started = False
    success = False
    # Pause automatic changes while the new profile set is staged and checked.
    ssh('printf manual > /etc/happvpn/selection-mode')
    try:
        archive = io.BytesIO()
        with tarfile.open(fileobj=archive, mode='w', format=tarfile.USTAR_FORMAT) as bundle:
            for item, config in profiles:
                content = json.dumps(config, ensure_ascii=False).encode('utf-8')
                entry = tarfile.TarInfo(f'{item["tag"]}.json')
                entry.size = len(content)
                entry.mode = 0o600
                bundle.addfile(entry, io.BytesIO(content))
        ssh('umask 077; rm -rf /etc/happvpn/profiles.stage; '
            'mkdir /etc/happvpn/profiles.stage && '
            'tar -xf - -C /etc/happvpn/profiles.stage',
            stdin=archive.getvalue(), timeout=30)
        nodes = [item for item, _ in profiles]
        probes = ''.join(f"{item['tag']}\t{item['address']}\t{item['port']}\n"
                         for item in nodes)
        ssh('umask 077; cat > /etc/happvpn/nodes.json.stage',
            stdin=json.dumps(nodes, ensure_ascii=False).encode('utf-8'))
        ssh('umask 077; cat > /etc/happvpn/probes.tsv.stage',
            stdin=probes.encode('utf-8'))

        # Rank every imported profile, then authenticate candidates before touching the live service.
        chosen = None
        for node, _ in profile_candidates(profiles, selected_tag):
            candidate = f'/etc/happvpn/profiles.stage/{node["tag"]}.json'
            try:
                ssh(f'ss-local -c {candidate} -b 127.0.0.1 -l 11082 '
                    '-f /tmp/happ-ss-candidate.pid >/tmp/happ-ss-candidate.log 2>&1', timeout=15)
                active_test(emit_result=False, remote_port=11082)
                chosen = node
                break
            except Exception:
                pass
            finally:
                ssh('if [ -s /tmp/happ-ss-candidate.pid ]; then '
                    'kill $(cat /tmp/happ-ss-candidate.pid) 2>/dev/null || true; '
                    'rm -f /tmp/happ-ss-candidate.pid; fi', timeout=15)
        if chosen is None:
            raise RuntimeError('Yeni sunucuların VPN çıkışı doğrulanamadı; çalışan profil korundu.')
        node = chosen
        candidate = f'/etc/happvpn/profiles.stage/{node["tag"]}.json'

        ssh('cp /etc/happvpn/ss-client.json /etc/happvpn/ss-client.json.last-good')
        ssh(f'cp {candidate} /etc/happvpn/ss-client.json.new && '
            'chmod 600 /etc/happvpn/ss-client.json.new && '
            'mv /etc/happvpn/ss-client.json.new /etc/happvpn/ss-client.json', timeout=20)
        switched = True
        ssh('/etc/init.d/happ-ss restart', timeout=30)
        # A just-restarted local listener can accept SOCKS before its first
        # upstream TLS connection is stable. Keep the old profile until a
        # fresh exit check succeeds, but allow brief startup resets to clear.
        for attempt in range(3):
            try:
                exit_ip = active_test(emit_result=False)
                break
            except RuntimeError:
                if attempt == 2:
                    raise
                time.sleep(2)
        ssh('/etc/happvpn/mode.sh vpn', timeout=45)

        # Keep one previous generation for recovery if the metadata commit fails.
        ssh('cp /etc/happvpn/nodes.json /etc/happvpn/nodes.json.last-good 2>/dev/null || true; '
            'cp /etc/happvpn/probes.tsv /etc/happvpn/probes.tsv.last-good 2>/dev/null || true')
        commit_started = True
        ssh('set -e; umask 077; '
            'rm -rf /etc/happvpn/profiles.previous; '
            'if [ -d /etc/happvpn/profiles ]; then '
            'mv /etc/happvpn/profiles /etc/happvpn/profiles.previous; fi; '
            'mv /etc/happvpn/profiles.stage /etc/happvpn/profiles; '
            'mv /etc/happvpn/nodes.json.stage /etc/happvpn/nodes.json; '
            'mv /etc/happvpn/probes.tsv.stage /etc/happvpn/probes.tsv; '
            f'printf %s {node["tag"]} > /etc/happvpn/active-outbound; '
            f'printf %s {expires_at} > /etc/happvpn/expires-at; '
            'printf auto > /etc/happvpn/selection-mode', timeout=30)
        success = True
    finally:
        _cleanup_candidate()
        if not success:
            if commit_started:
                try:
                    ssh('if [ -d /etc/happvpn/profiles.previous ]; then '
                        'rm -rf /etc/happvpn/profiles; '
                        'mv /etc/happvpn/profiles.previous /etc/happvpn/profiles; fi; '
                        'if [ -s /etc/happvpn/nodes.json.last-good ]; then '
                        'cp /etc/happvpn/nodes.json.last-good /etc/happvpn/nodes.json; fi; '
                        'if [ -s /etc/happvpn/probes.tsv.last-good ]; then '
                        'cp /etc/happvpn/probes.tsv.last-good /etc/happvpn/probes.tsv; fi',
                        timeout=20)
                except Exception:
                    pass
            if switched:
                try:
                    ssh('cp /etc/happvpn/ss-client.json.last-good /etc/happvpn/ss-client.json && '
                        '/etc/init.d/happ-ss restart', timeout=30)
                    if previous_mode == 'direct':
                        ssh('/etc/happvpn/mode.sh direct', timeout=45)
                except Exception:
                    pass
            try:
                ssh(f'printf {previous_selection} > /etc/happvpn/selection-mode')
            except Exception:
                pass
    # A fresh measurement is available immediately; the cron job switches
    # automatically after the next successful probe.
    try:
        ssh('/etc/happvpn/probe-nodes.lua', timeout=30)
    except Exception:
        pass
    emit({'ok': True, 'count': len(profiles), 'exitIP': exit_ip, 'tag': node['tag'],
          'note': 'Sunucular kaydedildi. En düşük gecikmeli çalışan sunucu otomatik seçilecek.'})


def _sing_exit_probe():
    result = ssh('/usr/bin/lua5.3 /etc/happvpn/node-helper.lua check 1080',
                 timeout=20).decode('ascii', 'replace').strip()
    return validated_exit_ip(result, version=4)


def _sing_exit_probe_retry():
    # right after a restart the urltest group has not measured yet; the first request can fail
    for attempt in range(4):
        try:
            return _sing_exit_probe()
        except Exception:
            if attempt == 3:
                raise
            time.sleep(8)


def _sing_exit_probe_ms():
    result = ssh('/usr/bin/lua5.3 /etc/happvpn/node-helper.lua check-ms 1080',
                 timeout=25).decode('ascii', 'replace').strip().split('\t')
    if len(result) != 2 or not result[1].isdigit():
        raise RuntimeError('VPN gecikme ölçümü geçersiz.')
    delay = int(result[1])
    if not 0 <= delay <= 60000:
        raise RuntimeError('VPN gecikme ölçümü geçersiz.')
    return validated_exit_ip(result[0], version=4), delay


def _wait_sing_ready():
    # This MIPS router may need over a minute to page the large binary from flash.
    ssh('i=0; while [ "$i" -lt 90 ]; do '
        'if netstat -lnt 2>/dev/null | grep -q ":1080 " && '
        'netstat -lnt 2>/dev/null | grep -q ":12345 "; then exit 0; fi; '
        'sleep 2; i=$((i + 1)); done; exit 1', timeout=190)


def _hy2_candidates(profiles, selected_tag, current_tag, priority_tags=()):
    by_tag = {node['tag']: (node, config) for node, config in profiles}
    if selected_tag and selected_tag not in by_tag:
        raise ValueError('Seçilen sunucu bu profilde bulunamadı.')
    preferred = ([selected_tag] if selected_tag else [])
    if current_tag in by_tag and current_tag not in preferred:
        preferred.append(current_tag)
    preferred.extend(tag for tag in priority_tags if tag in by_tag and tag not in preferred)
    preferred.extend(tag for tag in by_tag if tag not in preferred)
    return [by_tag[tag] for tag in preferred]


def _side_run(config, check, limit, port=None):
    """Run a node-helper.lua check; the live VPN is never restarted. `port` is the server's own probe
    port in the live sing-box; without one a second sing-box serves :11090 (slow: 58 MB router)."""
    final = config['route']['final']
    own = [outbound for outbound in config['outbounds'] if outbound['tag'] == final]
    probe = dict(config, inbounds=[{'type': 'socks', 'tag': 'probe-in',
                                    'listen': '127.0.0.1', 'listen_port': 11090}],
                 outbounds=own or config['outbounds'], route={'final': final})
    start = ('/usr/bin/sing-box run -c /tmp/happ-probe.json >/dev/null 2>&1 & pid=$!; '
             'i=0; while [ "$i" -lt 45 ] && ! netstat -lnt 2>/dev/null | grep -q ":11090 "; do '
             'sleep 2; i=$((i + 1)); done; ')
    # this sing-box can ignore SIGTERM for a while; do not let `wait` hang on it
    stop = ('; kill "$pid" 2>/dev/null; sleep 1; kill -9 "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; '
            'rm -f /tmp/happ-probe.json')
    # happ-busy: the router's own minute check must not restart the VPN in the middle of a test
    command = ('umask 077; touch /tmp/happ-busy; cat > /tmp/happ-probe.json; '
               + ('' if port else start) +
               # cap a dead server (no `timeout` in this busybox); else ~1 min per dead server
               f'/usr/bin/lua5.3 /etc/happvpn/node-helper.lua {check} {port or 11090} >/tmp/happ-probe.out 2>/dev/null & '
               f'l=$!; i=0; while kill -0 "$l" 2>/dev/null && [ "$i" -lt {limit} ]; do sleep 1; i=$((i + 1)); done; '
               'kill "$l" 2>/dev/null; cat /tmp/happ-probe.out; rm -f /tmp/happ-probe.out'
               + ('; rm -f /tmp/happ-probe.json' if port else stop))
    result = ''
    for _ in range(2):
        result = ssh(command, stdin=json.dumps(probe).encode(),
                     timeout=135 + limit).decode('ascii', 'replace').strip()
        # No answer while the internet line itself is down says nothing about the server: try again.
        if result or _line_up():
            break
        _line_up(wait=True)
    return result


def _line_up(wait=False):
    return ssh(f'i=0; while [ "$i" -lt {20 if wait else 1} ]; do '
               '/usr/bin/lua5.3 /etc/happvpn/node-helper.lua line 2>/dev/null && { echo up; break; }; '
               'touch /tmp/happ-busy; i=$((i + 1)); done', timeout=180).strip() == b'up'


def _hy2_side_probe(config, port=None):
    result = _side_run(config, 'check-ms', 15, port).split('\t')
    if len(result) != 2 or not result[1].isdigit() or not 0 <= int(result[1]) <= 60000:
        raise RuntimeError('Sunucu VPN çıkışı vermedi.')
    return validated_exit_ip(result[0], version=4), int(result[1])


def _steady_first(tags, configs, ports={}):
    """Split tags (fastest first) for the auto group: (group, ranking). Speed alone picked servers
    that close a fifth of all connections, so only servers passing the steady check get in."""
    steady, flaky = [], []
    for tag in tags:
        if len(steady) == AUTO_GROUP_SIZE:
            break
        try:
            passed = _side_run(configs[tag], 'steady', 60, ports.get(tag)) == 'steady'
        except Exception:
            passed = False
        (steady if passed else flaky).append(tag)
    ranking = [tag for tag in tags if tag not in flaky] + flaky
    return steady or tags[:AUTO_GROUP_SIZE], ranking


def _hy2_switch(profile_path, measure=False):
    ssh(f'touch /tmp/happ-busy; cp {profile_path} /etc/happvpn/sing-box.json.new && '
        'chmod 600 /etc/happvpn/sing-box.json.new && '
        'mv /etc/happvpn/sing-box.json.new /etc/happvpn/sing-box.json && '
        '/etc/init.d/happ-sing restart', timeout=30)
    _wait_sing_ready()
    return _sing_exit_probe_ms() if measure else _sing_exit_probe()


def probe_hy2_profile(source, selected_tag=None):
    profiles = parse_hy2_profiles(source)
    current_tag = ssh('cat /etc/happvpn/active-outbound 2>/dev/null || true').decode().strip()
    priority = ssh('cat /etc/happvpn/hy2-priority 2>/dev/null || true').decode().splitlines()
    candidates = _hy2_candidates(profiles, selected_tag, current_tag, priority)
    previous = ssh('cat /etc/happvpn/sing-box.json')
    last_error = None
    try:
        for node, config in candidates:
            tag = node['tag']
            ssh('umask 077; cat > /tmp/happ-hy2-candidate.json',
                stdin=json.dumps(config, separators=(',', ':')).encode(), timeout=20)
            try:
                exit_ip = _hy2_switch('/tmp/happ-hy2-candidate.json')
                emit({'ok': True, 'exitIP': exit_ip, 'tag': tag,
                      'note': 'Hysteria2 sunucusu router üzerinden doğrulandı.'})
                return
            except Exception as exc:
                last_error = exc
                if selected_tag:
                    break
        raise RuntimeError('Yeni Hysteria2 sunucularına router üzerinden bağlanılamadı.') from last_error
    finally:
        ssh('umask 077; cat > /etc/happvpn/sing-box.json && '
            '/etc/init.d/happ-sing restart; rm -f /tmp/happ-hy2-candidate.json',
            stdin=previous, timeout=30)
        _wait_sing_ready()


def install_hy2_profile(source, expires_at, selected_tag=None):
    profiles = parse_hy2_profiles(source)
    all_servers = [config['outbounds'][0] for _, config in profiles]
    profiles = [(node, _with_probe_ports(config, all_servers)) for node, config in profiles]
    previous_mode = ssh('cat /etc/happvpn/mode 2>/dev/null || echo vpn').decode().strip()
    current_tag = ssh('cat /etc/happvpn/active-outbound 2>/dev/null || true').decode().strip()
    priority = ssh('cat /etc/happvpn/hy2-priority 2>/dev/null || true').decode().splitlines()
    candidates = _hy2_candidates(profiles, selected_tag, current_tag, priority)
    previous = ssh('cat /etc/happvpn/sing-box.json')
    archive = io.BytesIO()
    with tarfile.open(fileobj=archive, mode='w', format=tarfile.USTAR_FORMAT) as bundle:
        for node, config in profiles:
            content = json.dumps(config, separators=(',', ':')).encode()
            entry = tarfile.TarInfo(f'{node["tag"]}.json')
            entry.size = len(content)
            entry.mode = 0o600
            bundle.addfile(entry, io.BytesIO(content))
    ssh('umask 077; rm -rf /etc/happvpn/hy2-profiles.stage; '
        'mkdir /etc/happvpn/hy2-profiles.stage && '
        'tar -xf - -C /etc/happvpn/hy2-profiles.stage',
        stdin=archive.getvalue(), timeout=30)
    verified = []
    chosen = None
    chosen_ip = None
    commit_started = False
    committed = False
    try:
        # Test every server side-by-side (no VPN restart) so all working ones become backups.
        measured = []
        for node, config in candidates:
            try:
                _, delay = _hy2_side_probe(config)
            except Exception:
                if selected_tag and node['tag'] == selected_tag:
                    break
                continue
            measured.append((delay, node))
        measured.sort(key=lambda item: item[0])
        config_by_tag = {node['tag']: config for node, config in profiles}
        group = verified = [node['tag'] for _, node in measured]
        if not selected_tag and len(measured) >= 2:
            group, verified = _steady_first(verified, config_by_tag)
            measured.sort(key=lambda item: verified.index(item[1]['tag']))
        active_tag = None
        if not selected_tag and len(group) >= 2:
            auto = _with_probe_ports(
                _sing_auto_config([config_by_tag[tag]['outbounds'][0] for tag in group]), all_servers)
            ssh('umask 077; cat > /etc/happvpn/hy2-profiles.stage/auto.json',
                stdin=json.dumps(auto, separators=(',', ':')).encode(), timeout=20)
            try:
                chosen_ip = _hy2_switch('/etc/happvpn/hy2-profiles.stage/auto.json')
                chosen, active_tag = measured[0][1], 'auto'
            except Exception:
                pass
        # A side probe can pass while the live switch still fails; fall through to the next fastest.
        for _, node in ([] if chosen else measured):
            if selected_tag and node['tag'] != selected_tag:
                continue
            try:
                chosen_ip = _hy2_switch(f'/etc/happvpn/hy2-profiles.stage/{node["tag"]}.json')
            except Exception:
                continue
            chosen = node
            break
        if chosen is None:
            raise RuntimeError('Yeni Hysteria2 sunucularının VPN çıkışı doğrulanamadı; '
                               'önceki profil korundu.')
        now = int(time.time())
        ssh('umask 077; mkdir -p /tmp/happvpn; cat > /tmp/happvpn/hy2-latency.tsv',
            stdin=''.join(f'{node["tag"]}\t{delay}\t{now}\n' for delay, node in measured).encode(),
            timeout=20)
        nodes = [node for node, _ in profiles]
        ssh('umask 077; cat > /etc/happvpn/nodes.json.new',
            stdin=json.dumps(nodes, ensure_ascii=False).encode(), timeout=20)
        ssh('umask 077; cat > /etc/happvpn/hy2-priority.new',
            stdin=('\n'.join(verified) + '\n').encode(), timeout=20)
        expiry = expires_at if isinstance(expires_at, int) and expires_at > int(time.time()) else 0
        ssh('/etc/happvpn/mode.sh vpn', timeout=45)
        ssh('set -e; '
            'cp /etc/happvpn/nodes.json /etc/happvpn/nodes.json.previous; '
            'cp /etc/happvpn/hy2-priority /etc/happvpn/hy2-priority.previous; '
            'cp /etc/happvpn/active-outbound /etc/happvpn/active-outbound.previous; '
            'cp /etc/happvpn/expires-at /etc/happvpn/expires-at.previous; '
            'cp /etc/happvpn/selection-mode /etc/happvpn/selection-mode.previous; '
            'rm -rf /etc/happvpn/hy2-profiles.previous', timeout=30)
        commit_started = True
        ssh('set -e; '
            'mv /etc/happvpn/hy2-profiles /etc/happvpn/hy2-profiles.previous; '
            'mv /etc/happvpn/hy2-profiles.stage /etc/happvpn/hy2-profiles; '
            'mv /etc/happvpn/nodes.json.new /etc/happvpn/nodes.json; '
            'mv /etc/happvpn/hy2-priority.new /etc/happvpn/hy2-priority; '
            f'printf %s {active_tag or chosen["tag"]} > /etc/happvpn/active-outbound; '
            f'printf %s {expiry} > /etc/happvpn/expires-at; '
            'printf auto > /etc/happvpn/selection-mode', timeout=30)
        committed = True
    finally:
        if not committed:
            restore = ('if [ -d /etc/happvpn/hy2-profiles.previous ]; then '
                'rm -rf /etc/happvpn/hy2-profiles; '
                'mv /etc/happvpn/hy2-profiles.previous /etc/happvpn/hy2-profiles; fi; '
                'for name in nodes.json hy2-priority active-outbound expires-at selection-mode; do '
                'if [ -s /etc/happvpn/$name.previous ]; then '
                'mv /etc/happvpn/$name.previous /etc/happvpn/$name; fi; done; '
                ) if commit_started else ''
            ssh(restore + 'umask 077; cat > /etc/happvpn/sing-box.json && '
                '/etc/init.d/happ-sing restart; '
                'rm -rf /etc/happvpn/hy2-profiles.stage; '
                'rm -f /etc/happvpn/nodes.json.new /etc/happvpn/hy2-priority.new',
                stdin=previous, timeout=30)
            _wait_sing_ready()
            if previous_mode == 'direct':
                ssh('/etc/happvpn/mode.sh direct', timeout=45)
    emit({'ok': True, 'count': len(profiles), 'exitIP': chosen_ip,
          'tag': chosen['tag'],
          'note': f'Hysteria2 kuruldu; {len(verified)} sunucunun VPN çıkışı doğrulandı.'})


AUTO_GROUP_SIZE = 6


def _sing_auto_config(outbounds):
    """The fastest servers in one urltest group: sing-box leaves a dead server by itself within
    about a minute, instead of a ~2 min restart per switch on this router."""
    config = _sing_config(outbounds[0])
    config['outbounds'] = [{'type': 'urltest', 'tag': 'auto',
                            'outbounds': [outbound['tag'] for outbound in outbounds],
                            'url': 'https://www.gstatic.com/generate_204', 'interval': '30s',
                            'tolerance': 300, 'idle_timeout': '30m'}] + list(outbounds)
    config['route'] = {'final': 'auto'}
    return config


PROBE_PORT_BASE = 11100


def _with_probe_ports(config, outbounds):
    """Give every saved server its own local SOCKS port (inbound probe:<tag>) in the live
    sing-box, so probe-latency.sh can time each one without touching the VPN route or exit IP."""
    present = {outbound['tag'] for outbound in config['outbounds']}
    merged = config['outbounds'] + [o for o in outbounds if o['tag'] not in present]
    servers = [o for o in merged if o['type'] != 'urltest']
    route = config['route']
    rules = [rule for rule in route.get('rules', [])
             if not any(str(tag).startswith('probe:') for tag in rule.get('inbound', []))]
    return dict(config, outbounds=merged,
                inbounds=[i for i in config['inbounds'] if not i['tag'].startswith('probe:')] + [
                    {'type': 'socks', 'tag': f'probe:{o["tag"]}', 'listen': '127.0.0.1',
                     'listen_port': PROBE_PORT_BASE + index} for index, o in enumerate(servers)],
                route=dict(route, rules=[{'inbound': [f'probe:{o["tag"]}'], 'outbound': o['tag']}
                                         for o in servers] + rules))


def _sing_config(outbound):
    tag = outbound['tag']
    return {'log': {'level': 'warn'},
            'inbounds': [
                {'type': 'socks', 'tag': 'socks-in', 'listen': '127.0.0.1', 'listen_port': 1080},
                {'type': 'redirect', 'tag': 'redirect-in', 'listen': '0.0.0.0', 'listen_port': 12345}],
            'outbounds': [outbound], 'route': {'final': tag}}


def parse_backup_candidates(source):
    source = expand_happ_links(source).strip()
    parsed = urllib.parse.urlsplit(source)
    if parsed.scheme != 'https' or not parsed.hostname:
        raise ValueError('Yedek abonelik HTTPS adresi olmalı.')
    content = fetch_subscription(source)
    parts = parsed.hostname.lower().split('.')
    slug = re.sub(r'[^a-z0-9]+', '-', parts[-2] if len(parts) > 1 else parts[0]).strip('-')[:16]
    if not slug:
        raise ValueError('Abonelik sağlayıcısının adı geçersiz.')
    candidates = []
    counts = Counter()
    for line in content.splitlines():
        line = line.strip()
        if line.startswith('ss://'):
            try:
                name, server = _parse_ss_uri(line, allow_2022=True)
            except ValueError:
                continue
            tag = f'ss-{slug}-{counts["ss"]}'
            counts['ss'] += 1
            outbound = {'type': 'shadowsocks', 'tag': tag,
                        'server': server['server'], 'server_port': server['server_port'],
                        'method': server['method'], 'password': server['password']}
            node = {'tag': tag, 'name': f'{slug} · {name}'[:80],
                    'address': server['server'], 'port': server['server_port'],
                    'country': '', 'protocol': 'Shadowsocks'}
            candidates.append((node, _sing_config(outbound)))
        elif line.startswith(('hysteria2://', 'hy2://', 'vless://')):
            try:
                original, config = parse_hy2_profiles(line)[0]
            except ValueError:
                continue
            kind = 'vl' if line.startswith('vless://') else ''
            tag = f'hy2-{slug}-{kind}{counts[kind]}'
            counts[kind] += 1
            config['outbounds'][0]['tag'] = tag
            config['route']['final'] = tag
            node = {**original, 'tag': tag, 'name': f'{slug} · {original["name"]}'[:80]}
            candidates.append((node, config))
    if not candidates:
        raise ValueError('Abonelikte desteklenen Shadowsocks, Hysteria2 veya VLESS WebSocket profili bulunamadı.')
    if len(candidates) > 50:
        raise ValueError('Profil listesi çok büyük.')
    # Try the lightweight encrypted TCP fallback first. Keep one working
    # endpoint per address and protocol so a Hysteria2 profile sharing the
    # Shadowsocks host still gets tested as a separate fallback.
    return sorted(candidates, key=lambda entry: entry[0]['protocol'] != 'Shadowsocks')


def _server_identity(outbound):
    """Everything but name and IP: equal for several addresses of one server."""
    return {key: value for key, value in outbound.items() if key not in ('tag', 'server')}


def _verify_backups(candidates, existing_endpoints):
    """Side-probe each new server (the live VPN keeps running); returns [(node, config, delay)]."""
    verified, failed = [], []
    last_error = None

    def verify(node, config):
        _, delay = _hy2_side_probe(config)
        node['delay'], node['lastTry'] = delay, int(time.time())
        verified.append((node, config, delay))

    for node, config in candidates:
        endpoint = (node['address'], node['protocol'])
        if endpoint in existing_endpoints | {(n['address'], n['protocol']) for n, _, _ in verified}:
            continue
        try:
            verify(node, config)
        except Exception as exc:
            last_error = exc
            failed.append((node, config))
    # The ISP refuses single IPs of a server that has several: dial such a server on a working one.
    for node, config in failed:
        outbound = config['outbounds'][0]
        working = [(delay, other['outbounds'][0]['server']) for _, other, delay in verified
                   if _server_identity(other['outbounds'][0]) == _server_identity(outbound)]
        if working:
            outbound['server'] = min(working)[1]
            try:
                verify(node, config)
            except Exception as exc:
                last_error = exc
    if not verified:
        raise RuntimeError('Yeni abonelikte router üzerinden çalışan yedek bulunamadı; '
                           'mevcut VPN korundu.') from last_error
    return verified


def _merge_backup_configs(saved, verified):
    """Saved profiles + new servers: every profile gets every probe port, the auto group free places."""
    own = {tag: config['outbounds'][0] for tag, config in saved.items() if tag != 'auto'}
    new = [config['outbounds'][0] for _, config, _ in sorted(verified, key=lambda item: item[2])]
    own.update((outbound['tag'], outbound) for outbound in new)
    servers = list(own.values())
    merged = {tag: _with_probe_ports(_sing_config(outbound), servers) for tag, outbound in own.items()}
    if 'auto' in saved:
        group = [own[tag] for tag in saved['auto']['outbounds'][0]['outbounds'] if tag in own]
        group += [outbound for outbound in new if outbound not in group]
        merged['auto'] = _with_probe_ports(_sing_auto_config(group[:AUTO_GROUP_SIZE]), servers)
    return merged


def append_backup(source):
    if not sing_backend():
        raise RuntimeError('Bu router sürümünde karışık protokol yedeği kurulamıyor.')
    candidates = parse_backup_candidates(source)
    old_config = ssh('cat /etc/happvpn/sing-box.json')
    old_nodes = json.loads(ssh('cat /etc/happvpn/nodes.json').decode('utf-8'))
    old_priority = ssh('cat /etc/happvpn/hy2-priority').decode('ascii').splitlines()
    old_selection = ssh('cat /etc/happvpn/selection-mode').decode('ascii').strip()
    active_tag = ssh('cat /etc/happvpn/active-outbound 2>/dev/null || true').decode().strip()
    saved = {}
    for line in ssh('for f in /etc/happvpn/hy2-profiles/*.json; do [ -s "$f" ] || continue; '
                    'printf "%s\\t" "$(basename "$f" .json)"; tr -d "\\n" < "$f"; echo; done').decode().splitlines():
        tag, _, content = line.partition('\t')
        saved[tag] = json.loads(content)
    try:
        _sing_exit_probe()
        old_exit_worked = True
    except Exception:
        old_exit_worked = False
    # failover must not restart sing-box in between
    ssh('printf manual > /etc/happvpn/selection-mode', timeout=15)
    try:
        verified = _verify_backups(candidates, {(node.get('address'), node.get('protocol'))
                                                for node in old_nodes})
        merged = _merge_backup_configs(saved, verified)
        archive = io.BytesIO()
        with tarfile.open(fileobj=archive, mode='w', format=tarfile.USTAR_FORMAT) as bundle:
            for tag, config in merged.items():
                content = json.dumps(config, separators=(',', ':')).encode()
                entry = tarfile.TarInfo(f'{tag}.json')
                entry.size, entry.mode = len(content), 0o600
                bundle.addfile(entry, io.BytesIO(content))
        stage = '/etc/happvpn/hy2-profiles.stage'
        ssh(f'umask 077; rm -rf {stage}; mkdir {stage} && tar -xf - -C {stage}',
            stdin=archive.getvalue(), timeout=30)
        if active_tag in merged:
            ssh(f'/usr/bin/sing-box check -c {stage}/{active_tag}.json', timeout=60)
            # One restart: the new servers' probe ports must exist in the live sing-box.
            try:
                try:
                    _hy2_switch(f'{stage}/{active_tag}.json')
                except Exception:
                    _sing_exit_probe_retry()
            except Exception as exc:
                ssh('umask 077; cat > /etc/happvpn/sing-box.json && '
                    '/etc/init.d/happ-sing restart', stdin=old_config, timeout=30)
                _wait_sing_ready()
                if old_exit_worked:
                    raise RuntimeError('Yeni liste ile VPN çıkışı doğrulanamadı; '
                                       'önceki profil korundu.') from exc
        incoming_tags = {node['tag'] for node, _, _ in verified}
        merged_nodes = [node for node in old_nodes if node.get('tag') not in incoming_tags]
        merged_nodes.extend(node for node, _, _ in verified)
        priority = [tag for tag in old_priority if tag not in incoming_tags]
        priority.extend(node['tag'] for node, _, _ in verified)
        ssh('umask 077; cat > /etc/happvpn/nodes.json.new',
            stdin=json.dumps(merged_nodes, ensure_ascii=False).encode('utf-8'), timeout=20)
        ssh('umask 077; cat > /etc/happvpn/hy2-priority.new',
            stdin=('\n'.join(priority) + '\n').encode('ascii'), timeout=20)
        ssh('set -e; cd /etc/happvpn; rm -rf hy2-profiles.previous; '
            'mv hy2-profiles hy2-profiles.previous; mv hy2-profiles.stage hy2-profiles; '
            'mv nodes.json.new nodes.json; mv hy2-priority.new hy2-priority', timeout=30)
        ssh('umask 077; mkdir -p /tmp/happvpn; cat >> /tmp/happvpn/hy2-latency.tsv',
            stdin=''.join(f'{node["tag"]}\t{delay}\t{node["lastTry"]}\n'
                          for node, _, delay in verified).encode(), timeout=20)
    finally:
        restore = 'printf auto > /etc/happvpn/selection-mode; ' if old_selection == 'auto' else ''
        ssh(restore + 'rm -rf /etc/happvpn/hy2-profiles.stage; '
            'rm -f /etc/happvpn/nodes.json.new /etc/happvpn/hy2-priority.new', timeout=15)
    note = (f'{len(verified)} yeni yedek doğrulandı; çalışan VPN profili korundu.'
            if old_exit_worked else
            f'{len(verified)} yeni yedek doğrulandı; eski VPN çıkışı çalışmıyordu.')
    emit({'ok': True, 'count': len(verified), 'nodes': [node for node, _, _ in verified],
          'note': note})


def _cpu_percent(first, second):
    try:
        start, end = (sample.split()[1:9] for sample in (first, second))
        if len(start) < 5 or len(end) < 5:
            return None
        start, end = [int(value) for value in start], [int(value) for value in end]
        elapsed = sum(end) - sum(start)
        idle = (end[3] + end[4]) - (start[3] + start[4])
        return round(max(0, min(100, 100 * (elapsed - idle) / elapsed)), 1) if elapsed > 0 else None
    except ValueError:
        return None


def status():
    command = r'''printf '__NETDEV__\n'; cat /proc/net/dev
printf '\n__LEASES__\n'; cat /tmp/dhcp.leases 2>/dev/null
printf '\n__STATIONS__\n'; iw dev phy0-ap0 station dump 2>/dev/null
printf '\n__NEIGH__\n'; ip neigh show dev br-lan
printf '\n__USAGE__\n'; cat /tmp/happvpn/usage-today.tsv 2>/dev/null
printf '\n__BLOCKED__\n'; cat /etc/happvpn/blocked-macs 2>/dev/null
printf '\n__PROBES__\n'; cat /tmp/happvpn/probe-results.tsv 2>/dev/null
printf '\n__METRICS__\n'
printf '\n__NODES__\n'; cat /etc/happvpn/nodes.json 2>/dev/null
printf '\n__ACTIVE__\n'; cat /etc/happvpn/active-outbound 2>/dev/null || echo happ-vpn
printf '\n__SING__\n'
if test -x /usr/bin/sing-box && test -d /etc/happvpn/hy2-profiles; then echo yes; else echo no; fi
printf '\n__HY2CONFIGURED__\n'
for file in /etc/happvpn/hy2-profiles/hy2-*.json /etc/happvpn/hy2-profiles/ss-*.json; do [ -s "$file" ] && basename "$file" .json; done
printf '\n__HY2PRIORITY__\n'; cat /etc/happvpn/hy2-priority 2>/dev/null
printf '\n__HY2LATENCY__\n'; cat /tmp/happvpn/hy2-latency.tsv 2>/dev/null
printf '\n__AUTOGROUP__\n'; sed -n 's/.*"type":"urltest","tag":"auto","outbounds":\[\([^]]*\)\].*/\1/p' /etc/happvpn/sing-box.json 2>/dev/null | tr -d '"' | tr ',' '\n'
printf '\n__SELECTION__\n'
if test -x /usr/bin/sing-box && test -d /etc/happvpn/hy2-profiles; then
    cat /etc/happvpn/selection-mode 2>/dev/null || echo unavailable
elif test -x /etc/happvpn/switch-node.sh && crontab -l 2>/dev/null | grep -q '/etc/happvpn/switch-node.sh auto'; then
    cat /etc/happvpn/selection-mode 2>/dev/null || echo auto
else
    echo unavailable
fi
printf '\n__CONFIGURED__\n'
for file in /etc/happvpn/profiles/ss-*.json; do [ -s "$file" ] && basename "$file" .json; done
printf '\n__WANSTATUS__\n'; ifstatus wan 2>/dev/null
printf '\n__SYSTEM__\n'; cat /proc/uptime
if netstat -lnt | grep -q ':1080 ' && netstat -lnt | grep -q ':12345 '; then echo ready; else echo starting; fi
cat /etc/happvpn/expires-at 2>/dev/null || echo 0
cat /etc/happvpn/mode 2>/dev/null || echo vpn
printf '\n__CPU1__\n'; head -n 1 /proc/stat
sleep 1
printf '\n__CPU2__\n'; head -n 1 /proc/stat
printf '\n__MEMINFO__\n'; cat /proc/meminfo'''
    raw = ssh(command, timeout=35).decode('utf-8', 'replace')
    sections = {}
    pieces = re.split(r'__(NETDEV|LEASES|STATIONS|NEIGH|USAGE|BLOCKED|PROBES|METRICS|NODES|ACTIVE|SING|HY2CONFIGURED|HY2PRIORITY|HY2LATENCY|AUTOGROUP|SELECTION|CONFIGURED|WANSTATUS|SYSTEM|CPU1|CPU2|MEMINFO)__\n', raw)
    for index in range(1, len(pieces) - 1, 2):
        sections[pieces[index]] = pieces[index + 1].strip()
    netdev = {}
    for line in sections.get('NETDEV', '').splitlines():
        if ':' not in line:
            continue
        name, numbers = line.split(':', 1)
        columns = numbers.split()
        if len(columns) >= 9:
            netdev[name.strip()] = {'rx': int(columns[0]), 'tx': int(columns[8])}
    lease_by_mac = {}
    for line in sections.get('LEASES', '').splitlines():
        columns = line.split()
        if len(columns) >= 4:
            lease_by_mac[columns[1].lower()] = {'ip': columns[2], 'name': columns[3]}
    sing_mode = sections.get('SING', '').strip() == 'yes'
    devices = []
    for station in re.split(r'(?=^Station )', sections.get('STATIONS', ''), flags=re.M):
        match = re.search(r'^Station ([0-9a-f:]+)', station, re.M)
        if not match:
            continue
        mac = match.group(1).lower()
        item = {'mac': mac, 'type': 'Wi-Fi', **lease_by_mac.get(mac, {})}
        for field, label in (('rx bytes', 'uploaded'), ('tx bytes', 'downloaded')):
            number = re.search(rf'^\s*{re.escape(field)}:\s*(\d+)', station, re.M)
            item[label] = int(number.group(1)) if number else 0
        link_rate = re.search(r'^\s*tx bitrate:\s*([0-9.]+)\s*MBit/s', station, re.M)
        if link_rate:
            item['wifiLinkMbps'] = float(link_rate.group(1))
        signal = re.search(r'^\s*signal:\s*(-?\d+)', station, re.M)
        if signal:
            item['wifiSignalDbm'] = int(signal.group(1))
        devices.append(item)
    for line in sections.get('NEIGH', '').splitlines():
        match = re.search(r'^(\S+) dev br-lan lladdr ([0-9a-f:]+)', line)
        if match and not any(item.get('ip') == match.group(1) for item in devices):
            mac = match.group(2).lower()
            devices.append({'mac': mac, 'ip': match.group(1), 'type': 'Kablo',
                            'name': lease_by_mac.get(mac, {}).get('name', '')})
    usage = {}
    for line in sections.get('USAGE', '').splitlines():
        columns = line.split('\t')
        if len(columns) == 4 and re.fullmatch(r'\d{4}-\d{2}-\d{2}', columns[0]):
            try:
                usage[columns[1].lower()] = {'uploadToday': int(columns[2]),
                                             'downloadToday': int(columns[3])}
            except ValueError:
                continue
    for device in devices:
        device.update(usage.get(device['mac'], {}))
    blocked_macs = [line.lower() for line in sections.get('BLOCKED', '').splitlines()
                    if MAC_PATTERN.fullmatch(line.lower())]
    try:
        metrics = json.loads(sections.get('METRICS') or '{}')
    except json.JSONDecodeError:
        metrics = {}
    try:
        nodes = json.loads(sections.get('NODES') or '[]')
    except json.JSONDecodeError:
        nodes = []
    observations = metrics.get('observatory', {})
    tcp_probes = {}
    for line in sections.get('PROBES', '').splitlines():
        columns = line.split('\t')
        if len(columns) == 4 and columns[1] in ('0', '1'):
            try:
                tcp_probes[columns[0]] = {'alive': columns[1] == '1',
                                           'delay': int(columns[2]),
                                           'last_try_time': int(columns[3])}
            except ValueError:
                continue
    configured = set(sections.get('CONFIGURED', '').splitlines())
    verified_hy2 = set()
    if sing_mode:
        configured = set(sections.get('HY2CONFIGURED', '').splitlines())
        verified_hy2 = set(sections.get('HY2PRIORITY', '').splitlines())
    hy2_latency = {}
    scanned = False
    for line in sections.get('HY2LATENCY', '').splitlines():
        parts = line.split('\t')
        if len(parts) == 2 and parts[0] == 'scan' and parts[1].isdigit():
            scanned = 0 <= time.time() - int(parts[1]) <= 1800
            continue
        if len(parts) == 3 and re.fullmatch(r'(?:hy2|ss)-[a-z0-9-]+', parts[0]):
            try:
                delay, measured = int(parts[1]), int(parts[2])
            except ValueError:
                continue
            if 0 <= delay <= 60000 and 0 <= time.time() - measured <= 1800:
                hy2_latency[parts[0]] = (delay, measured)
    active_outbound = sections.get('ACTIVE', '').strip() or 'happ-vpn'
    system = sections.get('SYSTEM', '').splitlines()
    vpn_running = len(system) >= 2 and system[1].strip() == 'ready'
    for node in nodes:
        if sing_mode:
            # after a 5-min scan (probe-latency.sh), "working" means it answered within 30 min
            node['alive'] = node['tag'] in (hy2_latency if scanned else verified_hy2)
            if node['tag'] in hy2_latency:
                node['delay'], node['lastTry'] = hy2_latency[node['tag']]
            else:
                node['delay'] = node.get('delay')
                node['lastTry'] = node.get('lastTry')
            node['configured'] = node['tag'] in configured
            continue
        observation = observations.get(node['tag'], tcp_probes.get(node['tag'], {}))
        node['alive'] = observation.get('alive')
        node['delay'] = observation.get('delay') if observation.get('alive') else None
        node['lastTry'] = observation.get('last_try_time')
        node['configured'] = node['tag'] in configured or node['tag'] == active_outbound
    healthy = [node for node in nodes if node.get('configured') and node.get('alive')
               and isinstance(node.get('delay'), (int, float))]
    best = min(healthy, key=lambda node: node['delay']) if healthy else None
    stats = metrics.get('stats', {}).get('inbound', {}).get('tproxy', {})
    vpn_bytes = ({'rx': stats.get('downlink', 0), 'tx': stats.get('uplink', 0)}
                 if metrics else None)
    memory = {match.group(1): int(match.group(2)) for match in re.finditer(
        r'(?m)^(MemTotal|MemAvailable|MemFree|Buffers|Cached):\s*(\d+)\s+kB',
        sections.get('MEMINFO', ''))}
    memory_total = memory.get('MemTotal', 0)
    memory_available = memory.get('MemAvailable', memory.get('MemFree', 0)
                                  + memory.get('Buffers', 0) + memory.get('Cached', 0))
    # Router marker files may have no trailing newline; parse fields separately.
    tail = sections.get('SYSTEM', '')
    expiry_match = re.search(r'(?m)^([0-9]{10})(vpn|direct)?$', tail)
    expires_at = int(expiry_match.group(1)) if expiry_match else 0
    mode_match = re.search(r'(vpn|direct)\s*$', tail)
    mode = mode_match.group(1) if mode_match else 'vpn'
    selection_mode = sections.get('SELECTION', '').strip()
    if selection_mode not in ('auto', 'manual'):
        selection_mode = 'unavailable'
    try:
        wan_status = json.loads(sections.get('WANSTATUS') or '{}')
    except json.JSONDecodeError:
        wan_status = {}
    wan_ipv4 = next((entry.get('address') for entry in wan_status.get('ipv4-address', [])
                     if entry.get('address')), None)
    emit({'ok': True, 'vpnRunning': vpn_running,
          'uptimeSeconds': float(system[0].split()[0]) if system else 0,
          'cpuPercent': _cpu_percent(sections.get('CPU1', ''), sections.get('CPU2', '')),
          'memoryUsedBytes': max(0, memory_total - memory_available) * 1024 if memory_total else None,
          'memoryTotalBytes': memory_total * 1024 if memory_total else None,
          'wifi': netdev.get('phy0-ap0', {}), 'wan': netdev.get('eth0.2', {}),
          'wanUp': wan_status.get('up') is True, 'wanIPv4': wan_ipv4,
          'vpnBytes': vpn_bytes, 'devices': devices, 'blockedMACs': blocked_macs,
          'nodes': nodes,
          'wifiDownloadToday': sum(item['downloadToday'] for item in usage.values()),
          'best': active_outbound if sing_mode and vpn_running else (best['tag'] if best else 'happ-vpn'),
          'fallback': False if sing_mode else active_outbound == 'happ-vpn',
          'activeOutbound': active_outbound, 'singBackend': sing_mode,
          'autoGroup': [tag for tag in sections.get('AUTOGROUP', '').split()
                        if re.fullmatch(r'(?:hy2|ss)-[a-z0-9-]+', tag)],
          'metricsAvailable': bool(metrics),
          'selectionMode': selection_mode,
          'expiresAt': expires_at,
          'mode': mode,
          'updatedAt': int(time.time())})


def _blocked_macs():
    lines = ssh(f'cat {BLOCKED_FILE} 2>/dev/null || true', timeout=20).decode('ascii').splitlines()
    macs = {line.strip().lower() for line in lines if line.strip()}
    if any(not MAC_PATTERN.fullmatch(mac) for mac in macs):
        raise RuntimeError('Router engel listesi geçersiz; mevcut liste değiştirilmedi.')
    return macs


def _block_nft_text(macs):
    elements = f"    elements = {{ {', '.join(sorted(macs))} }};\n" if macs else ''
    return (
        'set happ_router_blocked_macs {\n'
        '    type ether_addr;\n'
        f'{elements}'
        '}\n'
        'chain happ_router_block_proxy {\n'
        '    type filter hook input priority filter - 2; policy accept;\n'
        '    iifname "br-lan" ether saddr @happ_router_blocked_macs tcp dport 12345 drop\n'
        '}\n'
        'chain happ_router_block_forward {\n'
        '    type filter hook forward priority filter - 2; policy accept;\n'
        '    iifname "br-lan" ether saddr @happ_router_blocked_macs drop\n'
        '}\n'
    )


def set_device_blocked(mac, blocked):
    mac = (mac or '').strip().lower()
    if not MAC_PATTERN.fullmatch(mac) or int(mac[:2], 16) & 1:
        raise ValueError('Cihaz MAC adresi geçersiz.')
    current = _blocked_macs()
    updated = (current | {mac}) if blocked else (current - {mac})
    if updated == current:
        emit({'ok': True, 'note': 'Cihaz engeli zaten güncel.'})
        return
    snippet = _block_nft_text(updated)
    list_text = '\n'.join(sorted(updated)) + ('\n' if updated else '')
    script = (
        'set -eu\n'
        f'file={BLOCKED_NFT}\n'
        f'list={BLOCKED_FILE}\n'
        'old=$(mktemp /tmp/happ-block-old.XXXXXX)\n'
        'check=$(mktemp /tmp/happ-block-check.XXXXXX)\n'
        'had_old=0\n'
        '[ ! -e "$file" ] || { cp "$file" "$old"; had_old=1; }\n'
        'restore() {\n'
        '  if [ "$had_old" = 1 ]; then cp "$old" "$file"; else rm -f "$file"; fi\n'
        '  /etc/init.d/firewall reload >/dev/null 2>&1 || true\n'
        '  rm -f "$old" "$check" "$file.new" "$list.new"\n'
        '}\n'
        'umask 077\n'
        'mkdir -p /etc/happvpn\n'
        "cat > \"$file.new\" <<'NFT'\n" + snippet + 'NFT\n'
        'mv "$file.new" "$file"\n'
        'if ! fw4 print > "$check" || ! nft -c -f "$check"; then\n'
        '  restore; echo "Engel kuralı doğrulanamadı" >&2; exit 1\n'
        'fi\n'
        'if ! /etc/init.d/firewall reload || '
        '! nft list chain inet fw4 happ_router_block_forward >/dev/null 2>&1 || '
        '! nft list chain inet fw4 happ_router_block_proxy >/dev/null 2>&1; then\n'
        '  restore; echo "Engel kuralı uygulanamadı" >&2; exit 1\n'
        'fi\n'
        "cat > \"$list.new\" <<'MACS'\n" + list_text + 'MACS\n'
        'mv "$list.new" "$list"\n'
        'rm -f "$old" "$check"\n'
    )
    ssh('sh -s', stdin=script.encode('utf-8'), timeout=45)
    emit({'ok': True, 'note': 'Cihazın internet engeli açıldı.' if blocked
          else 'Cihazın internet engeli kaldırıldı.'})


def set_expiry(expires_at):
    if not isinstance(expires_at, int) or expires_at < int(time.time()):
        raise ValueError('Gelecekteki abonelik bitiş tarihini seçin.')
    ssh('umask 077; cat > /etc/happvpn/expires-at', stdin=str(expires_at).encode('ascii'))
    emit({'ok': True, 'note': 'Abonelik bitiş tarihi kaydedildi.'})


def set_mode(mode):
    if mode not in ('vpn', 'direct'):
        raise ValueError('Geçersiz internet modu.')
    if sing_backend():
        if mode == 'vpn':
            raw_expiry = ssh('cat /etc/happvpn/expires-at 2>/dev/null || echo 0').decode().strip()
            expires_at = int(raw_expiry) if raw_expiry.isdecimal() else 0
            if expires_at and int(time.time()) >= expires_at:
                raise ValueError('Abonelik süresi dolmuş. Yeni bitiş tarihini kaydedin.')
            ssh('/etc/init.d/happ-sing start', timeout=20)
            time.sleep(2)
            _sing_exit_probe()
            ssh('/etc/happvpn/mode.sh vpn', timeout=45)
        else:
            ssh('/etc/happvpn/mode.sh direct', timeout=45)
            ssh('/etc/init.d/happ-sing stop', timeout=20)
        emit({'ok': True, 'note': 'Router internet modu değiştirildi.', 'mode': mode})
        return
    if mode == 'vpn':
        expires_at = int(ssh('cat /etc/happvpn/expires-at').decode('ascii').strip())
        if int(time.time()) >= expires_at:
            raise ValueError('Abonelik süresi dolmuş. Yeni bitiş tarihini kaydedin.')
        active_test(emit_result=False)
    ssh(f'/etc/happvpn/mode.sh {mode}', timeout=45)
    emit({'ok': True, 'note': 'Router internet modu değiştirildi.', 'mode': mode})


def _select_best_sing():
    """Try every stored profile through the router, keep the working ones (fastest first) and use the best."""
    tags = [name for name in ssh(
        "ls /etc/happvpn/hy2-profiles | sed -n 's/\\.json$//p' | grep -E '^(hy2|ss)-[a-z0-9-]+$'",
        timeout=20).decode().split()]
    if not tags:
        raise ValueError('Router üzerinde sunucu profili yok.')
    previous = ssh('cat /etc/happvpn/sing-box.json')
    ports = {inbound['tag'][len('probe:'):]: inbound['listen_port']
             for inbound in json.loads(previous)['inbounds'] if inbound['tag'].startswith('probe:')}
    results = []
    try:
        configs = {}
        for tag in tags:
            try:
                configs[tag] = json.loads(ssh(f'cat /etc/happvpn/hy2-profiles/{tag}.json', timeout=20))
                results.append((_hy2_side_probe(configs[tag], ports.get(tag))[1], tag))
            except Exception:
                continue
        results.sort()
        if not results:
            raise RuntimeError('Çalışan sunucu bulunamadı; önceki profil korundu.' if _line_up() else
                               'İnternet hattı kesik, sunucular denenemedi; önceki profil korundu.')
        all_servers = [config['outbounds'][0] for config in configs.values()]
        for tag, config in configs.items():
            # profiles saved by older versions have no probe ports yet
            if not any(i['tag'].startswith('probe:') for i in config['inbounds']):
                ssh(f'umask 077; cat > /etc/happvpn/hy2-profiles/{tag}.json',
                    stdin=json.dumps(_with_probe_ports(config, all_servers),
                                     separators=(',', ':')).encode(), timeout=20)
        group, ranking = _steady_first([tag for _, tag in results], configs, ports)
        best_tag = ranking[0]
        best_ms = next(ms for ms, tag in results if tag == best_tag)
        active_tag = best_tag
        exit_ip = None
        if len(group) >= 2:
            auto = _with_probe_ports(_sing_auto_config([configs[tag]['outbounds'][0]
                                                        for tag in group]),
                                     all_servers)
            ssh('umask 077; cat > /etc/happvpn/hy2-profiles/auto.json',
                stdin=json.dumps(auto, separators=(',', ':')).encode(), timeout=20)
            try:
                exit_ip = _hy2_switch('/etc/happvpn/hy2-profiles/auto.json')
                active_tag = 'auto'
            except Exception:
                pass
        if exit_ip is None:
            exit_ip = _hy2_switch(f'/etc/happvpn/hy2-profiles/{best_tag}.json')
        now = int(time.time())
        ssh('umask 077; mkdir -p /tmp/happvpn; cat > /tmp/happvpn/hy2-latency.tsv',
            stdin=''.join(f'{tag}\t{ms}\t{now}\n' for ms, tag in results).encode(), timeout=20)
        ssh('umask 077; cat > /etc/happvpn/hy2-priority.new && '
            'mv /etc/happvpn/hy2-priority.new /etc/happvpn/hy2-priority',
            stdin=''.join(f'{tag}\n' for tag in ranking).encode(), timeout=20)
        ssh(f'printf %s {active_tag} > /etc/happvpn/active-outbound; '
            'printf auto > /etc/happvpn/selection-mode', timeout=15)
    except Exception:
        ssh('umask 077; cat > /etc/happvpn/sing-box.json && /etc/init.d/happ-sing restart',
            stdin=previous, timeout=30)
        _wait_sing_ready()
        raise
    emit({'ok': True, 'exitIP': exit_ip, 'tag': best_tag,
          'note': f'{len(results)}/{len(tags)} sunucu çalışıyor; bağlantı düşürmeyen en hızlısı ({best_ms} ms) seçildi.'})


def restart_vpn():
    if ssh('cat /etc/happvpn/mode 2>/dev/null || echo vpn').decode().strip() != 'vpn':
        raise ValueError('Normal internet modunda VPN kapalı; önce VPN moduna geçin.')
    if not sing_backend():
        ssh('/etc/init.d/happ-ss restart', timeout=45)
        emit({'ok': True, 'note': 'Router VPN yeniden başlatıldı.'})
        return
    ssh('/etc/init.d/happ-sing restart', timeout=30)
    _wait_sing_ready()
    exit_ip = _sing_exit_probe_retry()
    emit({'ok': True, 'exitIP': exit_ip,
          'note': 'Router VPN yeniden başlatıldı; aynı sunucu ayarıyla bağlandı.'})


def select_node(tag=None):
    if tag is not None and not re.fullmatch(r'(?:ss-[a-z0-9-]+|hy2-[a-z0-9-]+)', tag):
        raise ValueError('Sunucu seçimi geçersiz.')
    if sing_backend():
        if tag is None:
            return _select_best_sing()
        available = ssh(f'test -s /etc/happvpn/hy2-profiles/{tag}.json && echo yes || true',
                        timeout=15).strip()
        if available != b'yes':
            raise ValueError('Seçilen VPN profili router üzerinde yok.')
        previous = ssh('cat /etc/happvpn/sing-box.json')
        try:
            exit_ip = _hy2_switch(f'/etc/happvpn/hy2-profiles/{tag}.json')
        except Exception:
            ssh('umask 077; cat > /etc/happvpn/sing-box.json && '
                '/etc/init.d/happ-sing restart', stdin=previous, timeout=30)
            _wait_sing_ready()
            raise RuntimeError('Seçilen sunucunun VPN çıkışı doğrulanamadı; önceki profil korundu.')
        ssh(f'printf %s {tag} > /etc/happvpn/active-outbound; '
            'printf manual > /etc/happvpn/selection-mode', timeout=15)
        emit({'ok': True, 'exitIP': exit_ip, 'note': 'VPN sunucusu seçildi.'})
        return
    available = ssh('test -x /etc/happvpn/switch-node.sh && '
                    'test -s /etc/happvpn/node-helper.lua && echo ready || true',
                    timeout=15).decode('ascii').strip()
    if available != 'ready':
        raise RuntimeError('Önce Router sayfasından yardımcıları güncelleyin.')
    command = (f'/etc/happvpn/switch-node.sh manual {tag}' if tag else
               '/etc/happvpn/switch-node.sh enable-auto')
    ssh(command, timeout=180)
    emit({'ok': True, 'note': 'Sunucu elle seçildi.' if tag else 'Otomatik seçim açıldı.'})


def socks_ipv4_request(host, port):
    try:
        target_ip = socket.getaddrinfo(host, port, socket.AF_INET,
                                       socket.SOCK_STREAM)[0][4][0]
    except (OSError, IndexError) as exc:
        raise RuntimeError('VPN çıkış testi için IPv4 adresi çözülemedi.') from exc
    return (b'\x05\x01\x00\x01' + ipaddress.IPv4Address(target_ip).packed
            + port.to_bytes(2, 'big'))


def active_test(emit_result=True, remote_port=1080):
    # Wi-Fi clients route IPv4 through ss-redir. Test that same address family.
    setup()
    request = socks_ipv4_request('ifconfig.me', 443)
    with socket.socket() as reservation:
        reservation.bind(('127.0.0.1', 0))
        local_port = reservation.getsockname()[1]
    ssh_args = ['/usr/bin/ssh', '-i', str(SSH_KEY), '-o', 'BatchMode=yes',
                '-o', 'ConnectTimeout=8', '-o', 'StrictHostKeyChecking=yes',
                '-o', f'UserKnownHostsFile={KNOWN_HOSTS}', '-o', 'HostKeyAlias=192.168.1.1', '-N',
                '-L', f'{local_port}:127.0.0.1:{remote_port}', f'root@{HOST}']
    proc = subprocess.Popen(ssh_args, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        deadline = time.monotonic() + 30
        while True:
            if proc.poll() is not None:
                raise RuntimeError('SSH tüneli açılamadı.')
            try:
                s = socket.create_connection(('127.0.0.1', local_port), timeout=2)
                break
            except OSError:
                if time.monotonic() > deadline:
                    raise RuntimeError('SSH tüneli zaman aşımına uğradı.')
                time.sleep(0.5)
        # Keep a bounded timeout for a new endpoint's TLS response.
        s.settimeout(60)
        s.sendall(b'\x05\x01\x00')
        if s.recv(2) != b'\x05\x00':
            raise RuntimeError('Router SOCKS bağlantısı kurulamadı.')
        s.sendall(request)
        answer = s.recv(10)
        if len(answer) < 2 or answer[1] != 0:
            raise RuntimeError('VPN sunucusuna bağlanılamadı.')
        secure = ssl.create_default_context().wrap_socket(s, server_hostname='ifconfig.me')
        secure.sendall(b'GET /ip HTTP/1.0\r\nHost: ifconfig.me\r\nConnection: close\r\n\r\n')
        data = bytearray()
        while len(data) < 32768:
            chunk = secure.recv(4096)
            if not chunk:
                break
            data.extend(chunk)
        secure.close()
        body = bytes(data).split(b'\r\n\r\n', 1)[-1].decode('utf-8', 'replace').strip()
        body = validated_exit_ip(body, version=4)
        if emit_result:
            emit({'ok': True, 'exitIP': body})
        return body
    except TimeoutError as exc:
        raise RuntimeError('Router üzerindeki VPN 60 saniyede yanıt vermedi.') from exc
    except ssl.SSLError as exc:
        raise RuntimeError('VPN sunucusu güvenli bağlantıyı kapattı. Başka bir çalışan '
                           'Shadowsocks profili ekleyip çıkışı yeniden test edin.') from exc
    finally:
        proc.terminate()
        try:
            proc.wait(timeout=3)
        except subprocess.TimeoutExpired:
            proc.kill()


def validated_exit_ip(value, version=None):
    try:
        address = ipaddress.ip_address(value)
        if version is not None and address.version != version:
            raise ValueError('Unexpected IP family')
        return str(address)
    except ValueError as exc:
        raise RuntimeError('VPN çıkış IP yanıtı geçersiz.') from exc


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('command', choices=['hwid', 'status', 'preview', 'profile-test', 'test', 'apply', 'expiry',
                                            'mode-vpn', 'mode-direct', 'install', 'logs',
                                            'backup-list', 'backup-now', 'backup-read',
                                            'select-node', 'auto-node', 'append-backup',
                                            'block-device', 'unblock-device', 'restart-vpn'])
    parser.add_argument('--url')
    parser.add_argument('--expires', type=int)
    parser.add_argument('--tag')
    parser.add_argument('--mac')
    parser.add_argument('--date')
    args = parser.parse_args()
    try:
        if args.command == 'status':
            status()
        elif args.command == 'install':
            install_sing_helpers() if sing_backend() else install_helpers()
        elif args.command == 'logs':
            diagnostics()
        elif args.command == 'backup-list':
            backup_list()
        elif args.command == 'backup-now':
            backup_now()
        elif args.command == 'backup-read':
            backup_read(args.date)
        elif args.command in ('preview', 'profile-test', 'apply', 'append-backup'):
            url = sys.stdin.read().strip() if args.url == '-' else args.url
            if not url:
                raise ValueError('Abonelik adresini girin.')
            if args.command == 'append-backup':
                append_backup(url)
            elif args.command == 'preview':
                node_preview(url)
            elif args.command == 'profile-test':
                probe_hy2_profile(url, args.tag) if sing_backend() else probe_profile(url, args.tag)
            else:
                install_hy2_profile(url, args.expires, args.tag) if sing_backend() else install_profile(url, args.expires, args.tag)
        elif args.command == 'hwid':
            emit({'ok': True, 'hwid': device_hwid()})
        elif args.command == 'test':
            active_test()
        elif args.command == 'expiry':
            set_expiry(args.expires)
        elif args.command in ('mode-vpn', 'mode-direct'):
            set_mode(args.command.removeprefix('mode-'))
        elif args.command == 'select-node':
            if not args.tag:
                raise ValueError('Sunucu seçin.')
            select_node(args.tag)
        elif args.command == 'auto-node':
            select_node()
        elif args.command == 'restart-vpn':
            restart_vpn()
        elif args.command in ('block-device', 'unblock-device'):
            set_device_blocked(args.mac, args.command == 'block-device')
    except Exception as exc:
        emit({'ok': False, 'error': str(exc)})
        sys.exit(1)


if __name__ == '__main__':
    main()
