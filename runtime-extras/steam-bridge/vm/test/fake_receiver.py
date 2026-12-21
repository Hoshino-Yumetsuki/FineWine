#!/usr/bin/env python3
"""Tests fwsteam-send without a VM: plays fwsteam.exe's receiving side on a Unix socket.

    fake_receiver.py <fwsteam-send> <folder to send>

Sends stale bytes and an old hello first, as the channel can hold, then checks that every file
arrives whole with the right SHA-256 and that fwsteam-send exits 0.
"""
import hashlib, os, socket, struct, subprocess, sys, tempfile

MAGIC = 0x42535746
HDR = struct.Struct("<IHHI")


def frame(t, body=b""):
    return HDR.pack(MAGIC, t, 0, len(body)) + body


def main():
    send, tree = sys.argv[1], sys.argv[2]
    path = os.path.join(tempfile.gettempdir(), "fwsb-recv-%d.sock" % os.getpid())
    srv = socket.socket(socket.AF_UNIX)
    srv.bind(path)
    srv.listen(1)
    proc = subprocess.Popen([send, "--channel", path, "--tree", tree, "--timeout", "20"])
    conn, _ = srv.accept()
    nonce = 0x0102030405060708
    conn.sendall(b"\x00stale" + frame(1, struct.pack("<IIQ", 2, 1, 99)))  # garbage, then an old hello
    conn.sendall(frame(1, struct.pack("<IIQ", 2, 1234, nonce)))
    buf = b""

    def need(n):
        nonlocal buf
        while len(buf) < n:
            d = conn.recv(65536)
            if not d:
                raise SystemExit("FAIL: channel closed")
            buf += d

    got, cur, h, size, failures = {}, None, None, 0, 0
    begin_nonce = None
    while True:
        need(HDR.size)
        magic, t, c, n = HDR.unpack(buf[:HDR.size])
        assert magic == MAGIC, "bad magic"
        need(HDR.size + n)
        body, buf = buf[HDR.size:HDR.size + n], buf[HDR.size + n:]
        if t == 101:
            proto, files, total, begin_nonce = struct.unpack("<IIQQ", body[:24])
            if begin_nonce != nonce:
                # answered the stale hello: fine, the real helper ignores it and waits
                print("note: FILES_BEGIN for nonce %#x" % begin_nonce)
            print("FILES_BEGIN %d files %d bytes" % (files, total))
        elif t == 102:
            size, = struct.unpack("<Q", body[:8])
            cur, h, data = body[8:].decode(), hashlib.sha256(), b""
            got[cur] = b""
        elif t == 103:
            got[cur] += body
            h.update(body)
        elif t == 104:
            ok = body == h.digest() and len(got[cur]) == size
            print("%s %s (%d bytes)" % ("ok  " if ok else "FAIL", cur, size))
            failures += not ok
        elif t == 105:
            break
    msg = b"ok"
    conn.sendall(frame(106, struct.pack("<I", 0) + msg))
    rc = proc.wait(20)
    for root, _, files in os.walk(tree):
        for f in files:
            rel = os.path.relpath(os.path.join(root, f), tree)
            with open(os.path.join(root, f), "rb") as fh:
                if got.get(rel) != fh.read():
                    print("FAIL %s differs" % rel)
                    failures += 1
    print("%s fwsteam-send exit %d" % ("ok  " if rc == 0 else "FAIL", rc))
    failures += rc != 0
    os.unlink(path)
    print("PASSED" if not failures else "FAILED: %d" % failures)
    sys.exit(1 if failures else 0)


main()
