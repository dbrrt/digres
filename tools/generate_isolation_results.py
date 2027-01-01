#!/usr/bin/env python3
"""Runs src/testdata/isolation.sql on PostgreSQL and writes the results next to it.

Usage: tools/generate_isolation_results.py HOST PORT USER

The user has to get in without a password, and be a superuser. Each line of the script is a step:
  == title        the next case; all sessions are new
  a: statements   session a runs them
  a> statements   session a starts them, and has to wait for a lock
  a<              what session a waited for is done
"""

import pathlib
import socket
import struct
import sys
import time


class Session:
    def __init__(self, host, port, user):
        self.socket = socket.create_connection((host, port))
        self.file = self.socket.makefile("rb")
        body = struct.pack("!i", 3 << 16)
        for text in ("user", user, "database", "postgres"):
            body += text.encode() + b"\0"
        self.socket.sendall(struct.pack("!i", len(body) + 5) + body + b"\0")
        self.reply()

    def send(self, text):
        body = text.encode() + b"\0"
        self.socket.sendall(b"Q" + struct.pack("!i", len(body) + 4) + body)

    def reply(self):
        """Like `Client.reply` in server_test.zig."""
        out = ""
        while True:
            kind = self.file.read(1)
            (length,) = struct.unpack("!i", self.file.read(4))
            body = self.file.read(length - 4)
            if kind == b"Z":
                return out + body.decode()
            if kind == b"K":
                (self.pid,) = struct.unpack("!i", body[:4])
            elif kind == b"C":
                out += body[:-1].decode() + "; "
            elif kind == b"D":
                rest = body[2:]
                while rest:
                    (size,) = struct.unpack("!i", rest[:4])
                    out += "null " if size < 0 else rest[4 : 4 + size].decode() + " "
                    rest = rest[4 + max(size, 0) :]
            elif kind in b"EN":
                for field in body.split(b"\0"):
                    if field[:1] in (b"S", b"C"):
                        out += field[1:].decode() + " "
                    elif field[:1] == b"P":
                        out += "at " + field[1:].decode() + " "


def main():
    host, port, user = sys.argv[1], int(sys.argv[2]), sys.argv[3]
    data = pathlib.Path(__file__).parent.parent / "src/testdata"
    monitor = Session(host, port, user)
    sessions = {}
    result = []
    for line in (data / "isolation.sql").read_text().splitlines():
        if not line or line.startswith("--"):
            continue
        result.append(line)
        if line.startswith("=="):
            for session in sessions.values():
                session.socket.close()
            sessions = {}
            continue
        name, kind, text = line[0], line[1], line[2:].strip()
        if name not in sessions:
            sessions[name] = Session(host, port, user)
        session = sessions[name]
        if kind != "<":
            session.send(text)
        if kind == ">":
            for _ in range(500):
                monitor.send(f"select cardinality(pg_blocking_pids({session.pid})) > 0")
                if monitor.reply().startswith("t"):
                    break
                time.sleep(0.01)
            else:
                sys.exit(f"does not wait: {line}")
        else:
            result.append("  " + session.reply())
    (data / "isolation.txt").write_text("\n".join(result) + "\n")


main()
