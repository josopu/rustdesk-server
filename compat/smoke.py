"""Black-box checks with synthetic IDs. No desktops or account credentials involved."""
import argparse
import base64
import ipaddress
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import time
import uuid
from contextlib import ExitStack, contextmanager

from nacl.public import Box, PrivateKey, PublicKey
from nacl.secret import SecretBox
from nacl.signing import VerifyKey


def varint(n):
    return bytes([n]) if n < 128 else bytes([128 | (n & 127)]) + varint(n >> 7)


def field(n, data):
    return varint(n * 8 + 2) + varint(len(data)) + data


def send(s, payload):
    width = 1 if len(payload) < 64 else 2
    s.sendall((len(payload) * 4 + width - 1).to_bytes(width, 'little') + payload)


def read(s, n):
    data = b''
    while len(data) < n:
        chunk = s.recv(n - len(data))
        if not chunk:
            raise EOFError('peer closed')
        data += chunk
    return data


def receive(s):
    first = read(s, 1)
    n = int.from_bytes(first + read(s, first[0] & 3), 'little') >> 2
    if not 0 < n <= 8192:
        raise ValueError('unexpected frame size')
    return read(s, n)


def connect(port):
    return socket.create_connection(('127.0.0.1', port), timeout=5)


def check(port, public, relay=True):
    verify = VerifyKey(base64.b64decode(public, validate=True))
    for secure in (True, False):
        with connect(port) as s:
            hello = receive(s)
            signed = hello[-96:]
            assert field(25, field(1, signed)) == hello
            server = PublicKey(verify.verify(signed))
            request = field(1, b'compat-test-' + uuid.uuid4().hex.encode()) + field(3, public)
            if secure:
                private = PrivateKey.generate()
                cipher = SecretBox(os.urandom(SecretBox.KEY_SIZE))
                wrapped = Box(private, server).encrypt(bytes(cipher), bytes(Box.NONCE_SIZE))
                send(s, field(25, field(1, bytes(private.public_key)) + field(1, wrapped.ciphertext)))
                request += field(5, b'synthetic-account-session')
                nonce = (1).to_bytes(SecretBox.NONCE_SIZE, 'little')
                send(s, cipher.encrypt(field(8, request), nonce).ciphertext)
                response = cipher.decrypt(receive(s), nonce)
            else:
                send(s, field(8, request))
                response = receive(s)
            # ID_NOT_EXIST is the expected response to this disposable, unregistered ID.
            assert response in (field(11, b''), field(11, b'\x18\x00')), 'unexpected lookup result'
            print('Signed-in lookup OK' if secure else 'Signed-out lookup OK')
    with connect(port) as s:
        receive(s)
        send(s, field(25, b''))
        try:
            assert s.recv(1) == b''
        except ConnectionResetError:
            pass
    print('Malformed exchange rejected')
    if relay:
        # hbbr reserves loopback for its management console. Connect to our own NIC.
        host = next(ip for ip in socket.gethostbyname_ex(socket.gethostname())[2]
                    if ipaddress.ip_address(ip).is_private and not ipaddress.ip_address(ip).is_loopback)
        addr = (os.environ.get("RELAY_TEST_LOCAL_IP", host), port + 1)
        with socket.create_connection(addr, 5) as left, socket.create_connection(addr, 5) as right:
            pair = field(18, field(2, uuid.uuid4().hex.encode()) + field(6, public))
            send(left, pair)
            send(right, pair)
            time.sleep(0.35)
            for a, b in ((left, right), (right, left)):
                payload = os.urandom(32)
                a.sendall(payload)
                assert read(b, len(payload)) == payload
        print('Two-way relay OK')


@contextmanager
def service(binary, folder, port):
    env = dict(os.environ, DB_URL='compat.sqlite3', RUST_LOG='error')
    proc = subprocess.Popen([binary, '-p', str(port), '-k', '_'], cwd=folder, env=env,
                            creationflags=getattr(subprocess, 'CREATE_NO_WINDOW', 0))
    try:
        for _ in range(50):
            if proc.poll() is not None:
                raise RuntimeError(f'{binary.name} exited during startup')
            try:
                with connect(port):
                    break
            except OSError:
                time.sleep(0.1)
        else:
            raise TimeoutError(binary.name)
        yield
    finally:
        if proc.poll() is None:
            proc.terminate()
            proc.wait(timeout=10)


if __name__ == '__main__':
    if not __debug__:
        raise RuntimeError('Run without Python optimization')
    parser = argparse.ArgumentParser()
    parser.add_argument('folder', type=Path)
    parser.add_argument('--port', type=int, default=31216)
    parser.add_argument('--running', action='store_true')
    args = parser.parse_args()
    folder = args.folder.resolve()
    if args.running:
        check(args.port, (folder / 'id_ed25519.pub').read_bytes().strip())
    else:
        with tempfile.TemporaryDirectory() as tmp, ExitStack() as stack:
            stack.enter_context(service(folder / 'hbbs.exe', tmp, args.port))
            stack.enter_context(service(folder / 'hbbr.exe', tmp, args.port + 1))
            check(args.port, (Path(tmp) / 'id_ed25519.pub').read_bytes().strip())
