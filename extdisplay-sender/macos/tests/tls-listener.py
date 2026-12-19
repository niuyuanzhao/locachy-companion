# Independent one-connection listener for the cable TLS profile (test only).
# Usage: tls-listener.py PORT KEY_HEX paired|session PROFILE LOG
import hmac
import json
import re
import socket
import ssl
import sys

port, key_hex, identity_mode, profile, log_path = sys.argv[1:]
key = bytes.fromhex(key_hex)
if len(key) != 16 or identity_mode not in {"paired", "session"}:
    sys.exit("Expected a 16-byte key and paired or session identity mode")


def log(text):
    with open(log_path, "a", encoding="utf-8") as handle:
        handle.write(text + "\n")


def psk_for(identity):
    if identity_mode == "session":
        valid = identity == "locachy-session"
    elif identity is not None and re.fullmatch(r"p[0-9a-f]{64}", identity):
        nonce = bytes.fromhex(identity[1:33])
        mac = hmac.digest(key, b"locachy-extdisplay-identity" + nonce, "sha256")[:16]
        valid = hmac.compare_digest(mac, bytes.fromhex(identity[33:]))
    else:
        valid = False
    log(f"IDENTITY {identity_mode} {'accepted' if valid else 'rejected'}")
    return key if valid else b""


# Only one parameter deviates in each negative fixture.
v2 = ("TLSv1.2", "ECDHE-PSK-CHACHA20-POLY1305", "locachy-extdisplay-v2")
_, suite, alpn = v2
version = ssl.TLSVersion.TLSv1_2
if profile == "old-suite":
    suite = "PSK-AES128-GCM-SHA256"
elif profile == "old-alpn":
    alpn = "locachy-extdisplay-v1"
elif profile == "tls13":
    version = ssl.TLSVersion.TLSv1_3
elif profile != "v2":
    sys.exit("Unknown loopback fixture profile")

if not getattr(ssl, "HAS_PSK", False):
    sys.exit("Python 3.13+ linked against OpenSSL with PSK support is required")
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.minimum_version = version
context.maximum_version = version
context.options |= ssl.OP_NO_TICKET | ssl.OP_NO_RENEGOTIATION | ssl.OP_NO_COMPRESSION
context.set_ciphers(suite)
context.set_psk_server_callback(psk_for)
context.set_alpn_protocols([alpn])

with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as listener:
    listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    listener.bind(("127.0.0.1", int(port)))
    listener.listen(1)
    listener.settimeout(12)
    log("LISTENING")
    raw, _ = listener.accept()
    with raw:
        raw.settimeout(5)
        try:
            conn = context.wrap_socket(raw, server_side=True)
        except OSError as error:
            log(f"HANDSHAKE-REFUSED {error}")
            log("APP-BYTES 0")  # No authenticated stream existed to receive from.
            sys.exit(0)
        with conn:
            log(f"CIPHER {conn.cipher()[0]} VERSION {conn.version()}")
            log(f"ALPN {conn.selected_alpn_protocol()!r}")
            log(f"RESUMED {conn.session_reused}")
            negotiated = (conn.version(), conn.cipher()[0], conn.selected_alpn_protocol())
            if conn.session_reused or conn.compression() is not None or (profile == "v2" and negotiated != v2):
                sys.exit("Negotiated handshake does not meet the listener profile")

            # Negative fixtures still observe input to catch a sender that
            # mistakenly sends after a mismatched handshake.
            received = bytearray()
            while len(received) < 32771:
                try:
                    chunk = conn.recv(32771 - len(received))
                except ConnectionResetError:
                    break
                if not chunk:
                    break
                received.extend(chunk)
                if len(received) >= 4 and len(received) >= 4 + int.from_bytes(received[:4], "big"):
                    break
            log(f"APP-BYTES {len(received)}")
            is_ping = (len(received) > 4 and len(received) == 4 + int.from_bytes(received[:4], "big")
                       and json.loads(received[4:]) == {"type": "ping"})
            if is_ping:
                log("FRAME-PING True")
                conn.sendall(b"\x06")
