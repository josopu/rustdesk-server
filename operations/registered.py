"""Additional registration checks against a disposable server only."""
import os
from pathlib import Path
import socket
import sys
import tempfile
import uuid

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'compat'))
from smoke import (Box, PrivateKey, PublicKey, SecretBox, VerifyKey, base64, connect,
                   field, receive, send, service, varint)


def take(data, number):
    prefix = varint(number * 8 + 2)
    assert data.startswith(prefix)
    n = data[len(prefix)]
    assert n < 128
    start = len(prefix) + 1
    assert len(data) >= start + n
    return data[start:start+n]


def signed_client(s, public):
    signed = take(take(receive(s), 25), 1)
    server = PublicKey(VerifyKey(base64.b64decode(public)).verify(signed))
    private = PrivateKey.generate()
    cipher = SecretBox(os.urandom(SecretBox.KEY_SIZE))
    wrapped = Box(private, server).encrypt(bytes(cipher), bytes(Box.NONCE_SIZE))
    send(s, field(25, field(1, bytes(private.public_key)) + field(1, wrapped.ciphertext)))
    return cipher


def test(binary):
    port = 31216
    addr = ('127.0.0.1', port)
    nonce = (1).to_bytes(SecretBox.NONCE_SIZE, 'little')
    with tempfile.TemporaryDirectory() as tmp, service(binary, tmp, port), socket.socket(
            socket.AF_INET, socket.SOCK_DGRAM) as peer:
        public = (Path(tmp) / 'id_ed25519.pub').read_bytes().strip()
        peer.settimeout(4)
        user = b'123456789'
        registration = field(1, user) + field(2, uuid.uuid4().bytes) + field(3, os.urandom(32))
        peer.sendto(field(15, registration), addr)
        assert take(peer.recv(512), 16) in (b'', b'\x08\x00')
        print('Synthetic peer registered')
        token = b'synthetic-only'
        with connect(port) as s:
            cipher = signed_client(s, public)
            req = field(8, field(1, user) + field(3, public) + field(5, token))
            send(s, cipher.encrypt(req, nonce).ciphertext)
            lookup = take(peer.recv(512), 12)
            assert token not in lookup
            address = take(lookup, 1)
            with connect(port) as answer:
                receive(answer)
                send(answer, field(13, field(1, address) + field(2, address) + field(4, user)))
            result = take(cipher.decrypt(receive(s), nonce), 11)
            assert take(result, 1) == address
            print('Registered signed-in lookup and encrypted return path OK')
        with connect(port) as s:
            cipher = signed_client(s, public)
            session = uuid.uuid4().hex.encode()
            req = field(18, field(1, user) + field(2, session) + field(6, public) + field(8, token))
            send(s, cipher.encrypt(req, nonce).ciphertext)
            forwarded = take(peer.recv(512), 18)
            assert session in forwarded and token not in forwarded
            print('Relay negotiation forwarded without the account credential')


if __name__ == '__main__':
    test(Path(sys.argv[1]).resolve() / 'hbbs.exe')
