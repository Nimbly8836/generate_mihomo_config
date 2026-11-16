#!/usr/bin/env python3
"""Local-only runtime regression check for the generated Mihomo DNS split.

Requires Python's standard library, Ruby and mihomo (or MIHOMO_BIN). Values are
created from scratch; no private configuration, remote providers, TUN or host
routes are used. Only HTTPS upstream transports are replaced with TCP fixtures:
policy keys, order, rcode resolvers and every '#' option remain intact.

The real-answer matrix uses redir-host to observe upstream routing independently
of fake-IP. Separate fake-IP cases retain the generated blacklist unchanged.
"""
import collections
import contextlib
import ipaddress
import json
import os
import select
import socket
import socketserver
import struct
import subprocess
import tempfile
import threading
import time
from pathlib import Path
from urllib.request import ProxyHandler, build_opener

ROOT = Path(__file__).resolve().parent.parent
BINARY = os.environ.get('MIHOMO_BIN', 'mihomo')
AI_SETS = ['openai_domain', 'claude_domain', 'gemini_domain', 'copilot_domain', 'ai_domain']
AI_POLICY = 'rule-set:' + ','.join(AI_SETS)
SUFFIX = 'runtime.example.org'
DOMAINS = {name: f'ai-{index}.{SUFFIX}' for index, name in enumerate(AI_SETS)}
DOMAINS.update(cn=f'cn.{SUFFIX}', private=f'private.{SUFFIX}')
HTTP = build_opener(ProxyHandler({}))


def recv_exact(sock, size):
    result = b''
    while len(result) < size:
        chunk = sock.recv(size - len(result))
        if not chunk:
            raise EOFError('Socket closed')
        result += chunk
    return result


def question(packet):
    labels, offset = [], 12
    while packet[offset]:
        size = packet[offset]
        labels.append(packet[offset + 1:offset + 1 + size].decode('ascii'))
        offset += size + 1
    offset += 1
    return '.'.join(labels), struct.unpack_from('!H', packet, offset)[0], offset + 4


class Counters:
    def __init__(self):
        self.lock = threading.Lock()
        self.counts = collections.Counter()

    def add(self, key):
        with self.lock:
            self.counts[key] += 1

    def snapshot(self):
        with self.lock:
            return self.counts.copy()


class LocalServer(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True
    block_on_close = False

    def __init__(self, handler):
        super().__init__(('127.0.0.1', 0), handler)
        self.counters = Counters()
        self.ipv4 = ''
        self.ipv6 = ''
        self.allowed_ports = set()
        self.blocked = threading.Event()
        self.connections = set()
        self.lock = threading.Lock()
        self.worker = threading.Thread(target=self.serve_forever, daemon=True)
        self.worker.start()

    @property
    def port(self):
        return self.server_address[1]

    def track(self, sock):
        with self.lock:
            self.connections.add(sock)

    def untrack(self, sock):
        with self.lock:
            self.connections.discard(sock)

    def disconnect(self):
        with self.lock:
            for sock in list(self.connections):
                with contextlib.suppress(OSError):
                    sock.shutdown(socket.SHUT_RDWR)

    def close(self):
        self.blocked.set()
        self.disconnect()
        self.shutdown()
        self.server_close()
        self.worker.join(timeout=2)


class DNSHandler(socketserver.BaseRequestHandler):
    def handle(self):
        assert isinstance(self.server, LocalServer)
        sock = self.request
        self.server.track(sock)
        sock.settimeout(2)
        try:
            while True:
                packet = recv_exact(sock, struct.unpack('!H', recv_exact(sock, 2))[0])
                domain, qtype, end = question(packet)
                self.server.counters.add((domain, qtype))
                ipv4 = '127.0.0.1' if domain.startswith('node-') else self.server.ipv4
                ipv6 = self.server.ipv6
                hint = socket.inet_pton(socket.AF_INET6, ipv6)
                payload = {1: socket.inet_pton(socket.AF_INET, ipv4), 28: hint,
                           65: b'\x00\x01\x00' + struct.pack('!HH', 6, len(hint)) + hint}.get(qtype)
                if domain.startswith('node-') and qtype == 28:
                    payload = None  # Proxy endpoints must never dial a non-loopback address.
                answer = b'' if payload is None else (
                    b'\xc0\x0c' + struct.pack('!HHIH', qtype, 1, 0, len(payload)) + payload)
                response = (packet[:2] + struct.pack('!HHHHH', 0x8180, 1, int(bool(answer)), 0, 0)
                            + packet[12:end] + answer)
                sock.sendall(struct.pack('!H', len(response)) + response)
        except (OSError, EOFError):
            pass
        finally:
            self.server.untrack(sock)


class ProxyHandlerLocal(socketserver.BaseRequestHandler):
    """CONNECT relay restricted to explicitly registered loopback fixture ports."""
    def handle(self):
        assert isinstance(self.server, LocalServer)
        client = self.request
        self.server.track(client)
        client.settimeout(2)
        try:
            headers = b''
            while b'\r\n\r\n' not in headers:
                headers += recv_exact(client, 1)
                if len(headers) > 8192:
                    raise ValueError('Oversized CONNECT request')
            method, target, _ = headers.split(b'\r\n', 1)[0].decode().split()
            host, port = target.rsplit(':', 1)
            port = int(port)
            assert method == 'CONNECT' and host == '127.0.0.1'
            assert port in self.server.allowed_ports, target
            self.server.counters.add(('connect', port))
            if self.server.blocked.is_set():
                self.server.counters.add(('blocked', port))
                client.sendall(b'HTTP/1.1 502 Blocked\r\nContent-Length: 0\r\n\r\n')
                return
            with socket.create_connection((host, port), timeout=2) as upstream:
                client.sendall(b'HTTP/1.1 200 Connection Established\r\n\r\n')
                while not self.server.blocked.is_set():
                    ready, _, _ = select.select([client, upstream], [], [], 0.2)
                    for source in ready:
                        chunk = source.recv(65536)
                        if not chunk:
                            return
                        self.server.counters.add(('bytes', port))
                        (upstream if source is client else client).sendall(chunk)
        except (OSError, EOFError, ValueError, AssertionError):
            pass
        finally:
            self.server.untrack(client)


class Fixtures:
    domestic: LocalServer
    foreign: LocalServer
    private: LocalServer
    proxy: LocalServer
    ai: LocalServer

    def __enter__(self):
        self.servers = []
        for name, number in [('domestic', 10), ('foreign', 20), ('private', 30)]:
            server = LocalServer(DNSHandler)
            server.ipv4, server.ipv6 = f'192.0.2.{number}', f'2001:db8::{number}'
            setattr(self, name, server)
            self.servers.append(server)
        for name in ['proxy', 'ai']:
            server = LocalServer(ProxyHandlerLocal)
            server.allowed_ports = {self.foreign.port}
            setattr(self, name, server)
            self.servers.append(server)
        return self

    def __exit__(self, exc_type, exc_value, traceback):
        for server in reversed(self.servers):
            server.close()

    def snapshot(self):
        return {name: getattr(self, name).counters.snapshot()
                for name in ['domestic', 'foreign', 'private', 'proxy', 'ai']}


def free_port(kind):
    with socket.socket(socket.AF_INET, kind) as sock:
        sock.bind(('127.0.0.1', 0))
        return sock.getsockname()[1]


def query(port, domain, qtype, timeout=3):
    name = b''.join(bytes([len(label)]) + label.encode() for label in domain.split('.')) + b'\0'
    packet = struct.pack('!HHHHHH', 1234, 0x100, 1, 0, 0, 0) + name + struct.pack('!HH', qtype, 1)
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
        sock.settimeout(timeout)
        sock.sendto(packet, ('127.0.0.1', port))
        response = sock.recv(65535)
    _, flags, _, count, _, _ = struct.unpack('!HHHHHH', response[:12])
    _, _, pos = question(response)
    addresses = []
    for _ in range(count):
        if response[pos] & 0xc0 == 0xc0:
            pos += 2
        else:
            while response[pos]:
                pos += response[pos] + 1
            pos += 1
        kind, _, _, size = struct.unpack_from('!HHIH', response, pos)
        pos += 10
        if kind in [1, 28]:
            addresses.append(socket.inet_ntop(socket.AF_INET if kind == 1 else socket.AF_INET6,
                                              response[pos:pos + size]))
        pos += size
    return flags & 15, count, addresses


def generate(directory, fixtures, split, ai, fake, override):
    values = {'web_secret': 'local-runtime-only',
              'ai_ipv4_only': ai, 'fake_ip_filter_mode': 'compat',
              'config_overrides': {'ipv6': True, 'dns': {'ipv6': True}}}
    # Omit true to exercise the template's actual default, not just an explicit opt-in.
    if not split:
        values['dns_split_cn_foreign'] = False
    if override:
        values['config_overrides']['dns']['nameserver-policy'] = {
            '+.' + DOMAINS['private']: [f'tcp://127.0.0.1:{fixtures.private.port}#DIRECT']}
    source, generated = directory / 'values.json', directory / 'generated.yaml'
    source.write_text(json.dumps(values))
    subprocess.run(['ruby', str(ROOT / 'generate_mihomo_config.rb'), '-v', str(source),
                    '-t', str(ROOT / 'config-template.yaml.erb'), '-o', str(generated)],
                   check=True, capture_output=True, timeout=30)
    try:
        config = json.loads(subprocess.check_output([
            'ruby', '-rpsych', '-rjson', '-e',
            'puts JSON.generate(Psych.safe_load_file(ARGV[0], aliases: true))', str(generated)], timeout=10))
    except (json.JSONDecodeError, subprocess.SubprocessError) as error:
        raise AssertionError('Could not parse the generated local config') from error
    dns = config['dns']
    assert not any(key.startswith('fallback') for key in dns), 'Unexpected fallback resolver'
    assert dns['respect-rules'] is False
    assert dns['direct-nameserver-follow-policy'] is True
    assert (AI_POLICY in dns['nameserver-policy']) == ai
    assert ('rule-set:cn' in dns['nameserver-policy']) == split
    assert (AI_POLICY in dns['fake-ip-filter']) == ai, 'Missing selective AI fake-IP blacklist'
    assert dns['nameserver-policy']['rule-set:private'] == ['rcode://success']
    if override:
        assert next(iter(dns['nameserver-policy'])) == '+.' + DOMAINS['private']

    def replace(address):
        base, separator, options = address.partition('#')
        if not base.startswith('https://'):
            return address
        assert separator, f'Missing explicit upstream egress: {address}'
        if options == 'DIRECT':
            assert base.startswith(('https://doh.pub/', 'https://dns.alidns.com/')), address
            endpoint = fixtures.domestic
        else:
            assert base.startswith(('https://1.1.1.1/', 'https://dns.google/')), address
            assert options in ['proxy', 'ai&disable-ipv6=true&disable-qtype-65=true'], address
            endpoint = fixtures.foreign
        return f'tcp://127.0.0.1:{endpoint.port}#{options}'

    assert all(address.endswith('#' + ('proxy' if split else 'DIRECT')) for address in dns['nameserver'])
    for key in ['proxy-server-nameserver', 'direct-nameserver']:
        assert all(address.endswith('#DIRECT') for address in dns[key])
    for key in ['nameserver', 'proxy-server-nameserver', 'direct-nameserver']:
        dns[key] = [replace(address) for address in dns[key]]
    dns['default-nameserver'] = [f'tcp://127.0.0.1:{fixtures.domestic.port}']
    for key, addresses in dns['nameserver-policy'].items():
        dns['nameserver-policy'][key] = [replace(address) for address in addresses]
    port, controller = free_port(socket.SOCK_DGRAM), free_port(socket.SOCK_STREAM)
    dns.update(listen=f'127.0.0.1:{port}', **{'use-hosts': False, 'use-system-hosts': False})
    if not fake:
        dns['enhanced-mode'] = 'redir-host'
    providers = {}
    for name, domain in DOMAINS.items():
        path = directory / f'{name}.yaml'
        path.write_text(f'payload:\n  - "+.{domain}"\n')
        providers[name] = {'type': 'file', 'behavior': 'domain', 'format': 'yaml', 'path': str(path)}
    runtime = {'mixed-port': 0, 'ipv6': True, 'dns': dns,
               'tun': {'enable': False, 'auto-route': False},
               'external-controller': f'127.0.0.1:{controller}', 'log-level': 'debug',
               'profile': {'store-fake-ip': False}, 'rule-providers': providers,
               'proxies': [{'name': name, 'type': 'http', 'server': f'node-{name}.{SUFFIX}',
                            'port': getattr(fixtures, name).port} for name in ['proxy', 'ai']],
               'rules': ['MATCH,REJECT']}
    path = directory / 'runtime.json'
    path.write_text(json.dumps(runtime))
    return path, port, controller


@contextlib.contextmanager
def core(directory, fixtures, split, ai, fake=False, override=False):
    directory.mkdir()
    path, port, controller = generate(directory, fixtures, split, ai, fake, override)
    log_path = directory / 'core.log'
    with log_path.open('w') as log:
        process = subprocess.Popen([BINARY, '-d', str(directory), '-f', str(path)], stdout=log, stderr=log)
        try:
            for _ in range(100):
                assert process.poll() is None, log_path.read_text()
                try:
                    with HTTP.open(f'http://127.0.0.1:{controller}/providers/rules', timeout=0.3) as response:
                        providers = json.load(response)['providers']
                    if all(providers.get(name, {}).get('ruleCount', 0) > 0 for name in DOMAINS):
                        # Confirm the listener is ready without populating the tested cache keys.
                        query(port, f'ready.{DOMAINS["private"]}', 1)
                        break
                except (OSError, ValueError):
                    pass
                time.sleep(0.05)
            else:
                raise AssertionError('Providers/listener not ready: ' + log_path.read_text())
            yield port
        except Exception:
            print('\nMihomo log for failed case:\n' + log_path.read_text())
            raise
        finally:
            process.terminate()
            try:
                process.wait(timeout=3)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait(timeout=3)


def check_answer(fixtures, port, domain, qtype, expected, egress=None, empty=False):
    before = fixtures.snapshot()
    rcode, count, addresses = query(port, domain, qtype)
    after = fixtures.snapshot()
    assert rcode == 0, (domain, qtype, rcode)
    if empty:
        assert count == 0, (domain, qtype, addresses)
    elif qtype in [1, 28]:
        server = getattr(fixtures, expected)
        assert addresses == [server.ipv4 if qtype == 1 else server.ipv6], (domain, qtype, addresses)
    else:
        assert count > 0, (domain, qtype)
    for name in ['domestic', 'foreign', 'private']:
        delta = after[name][domain, qtype] - before[name][domain, qtype]
        assert (delta > 0) == (name == expected and not empty), (domain, qtype, name, delta)
    for name in ['proxy', 'ai']:
        delta = after[name]['bytes', fixtures.foreign.port] - before[name]['bytes', fixtures.foreign.port]
        assert (delta > 0) == (name == egress and not empty), (domain, qtype, name, delta)


def blocked_check(fixtures, port, ai):
    # Disconnect existing DNS tunnels so connection reuse cannot evade the block.
    for name in ['proxy', 'ai']:
        server = getattr(fixtures, name)
        server.blocked.set()
        server.disconnect()
    before = fixtures.snapshot()
    domains = [f'blocked.service.{SUFFIX}']
    if ai:
        domains.append(f'blocked.{DOMAINS[AI_SETS[0]]}')
    try:
        for domain in domains:
            try:
                rcode, count, _ = query(port, domain, 1, timeout=6)
                assert rcode != 0 and count == 0, (domain, rcode, count)
            except TimeoutError:
                pass  # A timeout is also fail-closed; verify attempted proxy use below.
        after = fixtures.snapshot()
        for name in ['domestic', 'foreign', 'private']:
            # Proxy-node bootstrap may still use domestic DNS; website queries may not.
            for domain in domains:
                for qtype in [1, 28]:
                    key = (domain, qtype)
                    assert after[name][key] == before[name][key], f'{name}: blocked DNS leaked: {key}'
        for name in ['proxy'] + (['ai'] if ai else []):
            key = ('blocked', fixtures.foreign.port)
            assert after[name][key] > before[name][key], f'{name}: no blocked CONNECT observed'
    finally:
        for name in ['proxy', 'ai']:
            getattr(fixtures, name).blocked.clear()


def run_matrix(root, fixtures):
    for split in [True, False]:
        for ai in [True, False]:
            with core(root / f'split-{split}-ai-{ai}', fixtures, split, ai) as port:
                main_server, main_egress = ('foreign', 'proxy') if split else ('domestic', None)
                for domain in [f'service.{SUFFIX}', DOMAINS['cn']]:
                    server = 'domestic' if domain == DOMAINS['cn'] else main_server
                    egress = None if domain == DOMAINS['cn'] else main_egress
                    for qtype in [1, 28]:
                        check_answer(fixtures, port, domain, qtype, server, egress)
                for name in AI_SETS:
                    for qtype in [1, 28, 65]:
                        check_answer(fixtures, port, DOMAINS[name], qtype,
                                     'foreign' if ai else main_server,
                                     'ai' if ai else main_egress, empty=ai and qtype in [28, 65])
                for qtype in [1, 28]:
                    check_answer(fixtures, port, DOMAINS['private'], qtype, None, empty=True)
                if split:
                    blocked_check(fixtures, port, ai)
            print(f'PASS split={split}, ai_ipv4_only={ai}: A/AAAA routing, all five AI sets, '
                  'HTTPS behavior, private isolation' + (', blocked proxy fails closed' if split else ''))

    with core(root / 'private-override', fixtures, True, True, override=True) as port:
        for qtype in [1, 28]:
            check_answer(fixtures, port, DOMAINS['private'], qtype, 'private')
    print('PASS native config_overrides: private policy uses only the local private resolver')

    for ai in [True, False]:
        with core(root / f'fake-ip-{ai}', fixtures, True, ai, fake=True) as port:
            for qtype in [1, 28]:
                check_answer(fixtures, port, DOMAINS['private'], qtype, None, empty=True)
            for name in AI_SETS:
                for qtype in [1, 28]:
                    if ai:
                        check_answer(fixtures, port, DOMAINS[name], qtype, 'foreign', 'ai', empty=qtype == 28)
                    else:
                        before = fixtures.snapshot()
                        rcode, count, addresses = query(port, DOMAINS[name], qtype)
                        pool = ipaddress.ip_network('198.18.0.0/16' if qtype == 1 else 'fc00::/18')
                        assert rcode == 0 and count == 1 and ipaddress.ip_address(addresses[0]) in pool
                        assert fixtures.snapshot() == before, 'fake-IP query unexpectedly reached an upstream'
        print(f'PASS generated fake-IP blacklist ai_ipv4_only={ai}: all five sets A/AAAA')


def main():
    print(subprocess.check_output([BINARY, '-v'], text=True, timeout=10).strip())
    with tempfile.TemporaryDirectory(prefix='mihomo-dns-split-') as directory, Fixtures() as fixtures:
        run_matrix(Path(directory), fixtures)
        counts = fixtures.snapshot()
        for name in ['proxy', 'ai']:
            assert counts[name]['connect', fixtures.foreign.port] > 0
            assert counts['domestic'][f'node-{name}.{SUFFIX}', 1] > 0
        print('PASS node bootstrap: both HTTP proxy hostnames resolved by domestic DNS')
        print('CONNECT counters: ' + ', '.join(
            f'{name}={counts[name]["connect", fixtures.foreign.port]}' for name in ['proxy', 'ai']))
    print('All checks passed; owned cores, sockets and temporary files cleaned up. '
          'This checks local TCP equivalents, not public DoH/TLS reachability.')


if __name__ == '__main__':
    main()
