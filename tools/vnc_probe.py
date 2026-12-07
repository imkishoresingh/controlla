#!/usr/bin/env python3
"""Probe macOS Screen Sharing: log in with ARD auth (type 30) and report the framebuffer
size, pixel format and screen layout (ExtendedDesktopSize). The password is read with
getpass and only sent to the Mac's own VNC server on localhost."""
import getpass, hashlib, os, secrets, socket, struct, subprocess, sys

HOST = sys.argv[1] if len(sys.argv) > 1 else "127.0.0.1"

def recv(s, n):
    b = b""
    while len(b) < n:
        c = s.recv(n - len(b))
        if not c:
            raise EOFError("closed")
        b += c
    return b

def aes_ecb(key, data):
    return subprocess.run(["/usr/bin/openssl", "enc", "-aes-128-ecb", "-nopad", "-K", key.hex()],
                          input=data, capture_output=True, check=True).stdout

user = input("Mac username: ")
pw = getpass.getpass("Mac password: ")

s = socket.create_connection((HOST, 5900), timeout=10)
print("server:", recv(s, 12))
s.sendall(b"RFB 003.889\n")
n = recv(s, 1)[0]
types = list(recv(s, n))
print("security types:", types)
s.sendall(bytes([30]))
gen, keylen = struct.unpack(">HH", recv(s, 4))
prime = int.from_bytes(recv(s, keylen), "big")
server_pub = int.from_bytes(recv(s, keylen), "big")
priv = secrets.randbits(keylen * 8 - 1)
pub = pow(gen, priv, prime)
shared = pow(server_pub, priv, prime).to_bytes(keylen, "big")
key = hashlib.md5(shared).digest()
creds = bytearray(os.urandom(128))
u = user.encode()[:63] + b"\0"; creds[0:len(u)] = u
p = pw.encode()[:63] + b"\0"; creds[64:64 + len(p)] = p
s.sendall(aes_ecb(key, bytes(creds)) + pub.to_bytes(keylen, "big"))
status = struct.unpack(">I", recv(s, 4))[0]
if status != 0:
    ln = struct.unpack(">I", recv(s, 4))[0]
    print("AUTH FAILED:", recv(s, ln)); sys.exit(1)
print("auth OK")

s.sendall(b"\x01")  # shared
w, h = struct.unpack(">HH", recv(s, 4))
pf = recv(s, 16)
nl = struct.unpack(">I", recv(s, 4))[0]
name = recv(s, nl)
print(f"framebuffer {w}x{h} name={name!r}")
bpp, depth, be, tc, rmax, gmax, bmax, rs, gs, bs = struct.unpack(">BBBBHHHBBB", pf[:13])
print(f"pixel format bpp={bpp} depth={depth} bigEndian={be} trueColor={tc} shifts r{rs} g{gs} b{bs}")

# SetEncodings: Raw, ExtendedDesktopSize (-308), DesktopSize (-223)
encs = [0, -308, -223]
s.sendall(struct.pack(">BxH", 2, len(encs)) + b"".join(struct.pack(">i", e) for e in encs))
# Ask for a 1x1 update so any raw data is tiny.
s.sendall(struct.pack(">BBHHHH", 3, 0, 0, 0, 1, 1))
s.settimeout(5)
try:
    for _ in range(6):
        mtype = recv(s, 1)[0]
        if mtype != 0:
            print("message type", mtype); break
        recv(s, 1)
        nrects = struct.unpack(">H", recv(s, 2))[0]
        for _ in range(nrects):
            x, y, rw, rh, enc = struct.unpack(">HHHHi", recv(s, 12))
            if enc == -308:
                ns = recv(s, 4)[0]
                print(f"ExtendedDesktopSize reason={x} status={y} fb={rw}x{rh} screens={ns}")
                for _ in range(ns):
                    sid, sx, sy, sw, sh, fl = struct.unpack(">IHHHHI", recv(s, 16))
                    print(f"  screen id={sid} at ({sx},{sy}) size {sw}x{sh} flags={fl}")
            elif enc == -223:
                print(f"DesktopSize {rw}x{rh}")
            elif enc == 0:
                recv(s, rw * rh * bpp // 8)
                print(f"raw rect {x},{y} {rw}x{rh}")
            else:
                print("other encoding", enc); raise SystemExit
        s.sendall(struct.pack(">BBHHHH", 3, 1, 0, 0, 1, 1))
except socket.timeout:
    pass
print("done")
