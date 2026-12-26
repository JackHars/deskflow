#!/usr/bin/env python3
# SPDX-FileCopyrightText: (C) 2026 Deskflow Contributors
# SPDX-License-Identifier: MIT
"""Verify wired Core source binding and two-way TLS in a loopback-only Linux container.

Two real Core processes use a private Xvfb. No real user profile, network
interface, GNOME provider, window export or physical input is involved.
"""

import contextlib
import hashlib
import importlib.util
import os
from pathlib import Path
import signal
import socket
import subprocess
import sys
import time


def helper(name):
    spec = importlib.util.spec_from_file_location(name, Path(__file__).with_name(name + '.py'))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


profile = helper('seamless-profile')
x11 = helper('x11-core-smoke')


def identity(root, role, name):
    tls = root / role / 'config/tls'
    tls.mkdir(parents=True, mode=0o700)
    key, cert = tls / 'key.pem', tls / 'cert.pem'
    subprocess.run(['openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1',
                    '-subj', '/CN=fixture-' + name, '-keyout', key, '-out', cert],
                   capture_output=True, stdin=subprocess.DEVNULL, check=True, timeout=15)
    profile.write(tls / 'deskflow.pem', key.read_bytes() + cert.read_bytes())
    return {'schema': profile.PAIRING_SCHEMA, 'role': role, 'name': name,
            'coreFingerprint': profile.certificate_pin(cert),
            'windowFingerprint': hashlib.sha256(name.encode()).hexdigest()}


def settings(root, local, peer, port):
    options = {'macAddress': '192.168.1.1', 'corePort': port, 'windowPort': 24871 if port != 24871 else 24872,
               'screen': 0, 'clipboardText': False}
    fixture = {'schema': profile.SCHEMA, 'local': local, 'windowshare': '/unused'}
    pair = ('192.168.77.1', '192.168.77.2')
    files = profile.configuration(root, fixture, peer, options, wired=pair)
    # Only the test fixture translates the endpoints to distinct addresses on
    # lo. The profile CLI still rejects loopback and checks physical routes.
    ini = files['core.ini'].replace(pair[0], '127.0.0.2').replace(pair[1], '127.0.0.3')
    profile.require('interface = 127.0.0.' in ini and options['macAddress'] not in ini, 'Missing wired binding')
    files['core.ini'] = ini.replace('level = INFO', 'level = DEBUG')
    if 'server.conf' in files:
        profile.write(root / 'config/server.conf', files['server.conf'])
    directory = root / 'session'
    directory.mkdir(mode=0o700)
    profile.write_session_files(directory, files)
    return directory / 'core.ini'


def wait_for(children, display, endpoint, message):
    deadline = time.monotonic() + x11.START_SECONDS
    while time.monotonic() < deadline:
        profile.require(display.poll() is None and all(p.poll() is None for p, _, _ in children),
                        'A fixture process exited early')
        if message in x11.log_text(children[endpoint][1] / 'log'):
            return
        time.sleep(0.05)
    raise RuntimeError('Timed out waiting for ' + message)


def main(core):
    profile.require(sys.platform == 'linux' and [name for _, name in socket.if_nameindex()] == ['lo'],
                    'Use a Linux test container with only loopback networking')
    executable = Path(core).resolve(strict=True)
    profile.require(executable.is_file() and os.access(executable, os.X_OK), 'Select a built Core executable')
    with x11.private_display() as (base, display, authority, xvfb), contextlib.ExitStack() as stack:
        identities = [identity(base, 'mac', 'MacFixture'), identity(base, 'ubuntu', 'UbuntuFixture')]
        with socket.socket() as reservation:
            reservation.bind(('127.0.0.2', 0))
            port = reservation.getsockname()[1]
        children = []
        for i, local in enumerate(identities):
            root = base / local['role']
            ini = settings(root, local, identities[1 - i], port)
            env = x11.private_environment(root / 'environment')
            env.update(DISPLAY=display, XAUTHORITY=str(authority))
            log = stack.enter_context((root / 'log').open('wb'))
            process = subprocess.Popen([executable, ('server', 'client')[i], '--new-instance', '--settings', ini],
                                       stdin=subprocess.DEVNULL, stdout=log, stderr=log,
                                       env=env, cwd=root, start_new_session=True)
            stack.callback(x11.terminate_owned, process, local['role'])
            children.append((process, root, Path(env['TMPDIR'])))
            wait_for(children, xvfb, i, ('started server', 'connected to secure socket')[i])
        wait_for(children, xvfb, 0, 'client "UbuntuFixture" has connected')
        for _, root, _ in children:
            profile.require('fingerprint matches trusted fingerprint' in x11.log_text(root / 'log'),
                            'Core did not verify its peer')
        # Linux represents IPv4 addresses in host byte order here. Restrict
        # the check to the established client connection to our test port.
        def address(ip):
            return f'{int.from_bytes(socket.inet_aton(ip), sys.byteorder):08X}:'
        rows = [line.split() for line in Path('/proc/net/tcp').read_text().splitlines()[1:]]
        profile.require(any(row[1].startswith(address('127.0.0.3')) and
                            row[2] == address('127.0.0.2') + f'{port:04X}' and row[3] == '01' for row in rows),
                        'Core connected from an unexpected source address')
        for process, root, temporary in reversed(children):
            x11.stop_core(process, temporary, root.name)
    print('PASS: distinct Core bindings, mutual TLS pins and two clean private IPC stops')


if __name__ == '__main__':
    if len(sys.argv) != 2:
        raise SystemExit('Usage: wired-core-smoke.py CORE_EXECUTABLE')

    def interrupted(signum, _frame):
        raise KeyboardInterrupt(f'Interrupted by signal {signum}')

    signal.signal(signal.SIGTERM, interrupted)
    main(sys.argv[1])
