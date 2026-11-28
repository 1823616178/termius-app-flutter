"""Loopback-only SSH output fixture for terminal_frame_profile.dart (requires paramiko)."""
import base64
import hashlib
import json
import secrets
import socket
import sqlite3
import sys
import threading
import time
from pathlib import Path

import paramiko


class Fixture(paramiko.ServerInterface):
    def __init__(self, password):
        self.password = password
        self.ready = threading.Event()

    def check_auth_password(self, username, password):
        if username == "profile" and secrets.compare_digest(password, self.password):
            return paramiko.AUTH_SUCCESSFUL
        return paramiko.AUTH_FAILED

    def check_channel_request(self, kind, chanid):
        if kind == "session":
            return paramiko.OPEN_SUCCEEDED
        return paramiko.OPEN_FAILED_ADMINISTRATIVELY_PROHIBITED

    def check_channel_pty_request(self, *args):
        return True

    def check_channel_shell_request(self, channel):
        self.ready.set()
        return True


def sample(name, n, cols, rows):
    if name == "one_row":
        return f"\x1b[1;1Hbuild {n:03}".encode()
    if name == "cjk_scroll":
        return (f"{n} " + "终端滚动日志 " * 8 + "\r\n").encode()
    lines = []
    for row in range(rows):
        lines.append(f"\x1b[{row+1};1H")
        for col in range(cols):
            lines.append(f"\x1b[38;2;{(col+n)%256};{(row*7+n)%256};{(col+row*3)%256}mX")
    return ("\x1b[?2026h" + "".join(lines) + "\x1b[?2026l").encode()


def main():
    key = paramiko.RSAKey.generate(2048)
    server = Fixture(secrets.token_urlsafe(24))
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        listener.listen(1)
        listener.settimeout(30)
        port = listener.getsockname()[1]
        digest = base64.b64encode(hashlib.sha256(key.asbytes()).digest()).decode().rstrip("=")
        # Pin only the generated key in the benchmark's temporary Orbit database.
        with sqlite3.connect(Path(sys.argv[1]) / "orbit.sqlite") as db:
            db.execute("INSERT INTO known_hosts VALUES (?, ?, ?, datetime('now'))",
                       (f"[127.0.0.1]:{port}", key.get_name(), "SHA256:" + digest))
        print(json.dumps(dict(port=port, password=server.password)), flush=True)
        sock, _ = listener.accept()
    with paramiko.Transport(sock) as transport:
        transport.add_server_key(key)
        transport.start_server(server=server)
        channel = transport.accept(20)
        if channel is None or not server.ready.wait(20):
            raise RuntimeError("shell did not open")
        for request in sys.stdin:
            name, cols, rows, hz, seconds = json.loads(request)
            frames = [sample(name, i, cols, rows) for i in range(32)]
            print("ready", flush=True)
            index = 0
            start = time.monotonic()
            while time.monotonic() - start < seconds:
                channel.sendall(frames[index % len(frames)])
                index += 1
                time.sleep(max(0, start + index / hz - time.monotonic()))
            print(index, flush=True)


if __name__ == "__main__":
    main()
