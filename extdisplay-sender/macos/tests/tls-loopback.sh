#!/bin/sh
# Cable TLS v2 interoperability against an independent OpenSSL listener.
# Requires Python 3.13+ with ssl.HAS_PSK. This is not a cable test.
set -eu

HERE=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
OUT=${1:-/tmp/locachy-macos-sender-build}
WORK=$(mktemp -d "${TMPDIR:-/tmp}/locachy-tls.XXXXXX")
SERVER=
cleanup() {
    [ -z "$SERVER" ] || kill "$SERVER" 2>/dev/null || true
    rm -rf "$WORK"
}
trap cleanup EXIT INT TERM

mkdir -p "$OUT/tests"
SDK=$(xcrun --sdk macosx --show-sdk-path)
xcrun swiftc -swift-version 5 -parse-as-library -target "$(uname -m)-apple-macos13.0" -sdk "$SDK" \
    -framework Network -framework Security \
    "$HERE/sources/Wire.swift" "$HERE/sources/PairingCode.swift" "$HERE/sources/SecureTransport.swift" \
    "$HERE/tests/TLSLoopback.swift" -o "$OUT/tests/tls-loopback"

# One fresh 16-byte secret: "<base32 code grouped 5-5-4-4-4-4> <hex>".
new_secret() {
    python3 -I -c '
import base64, os
raw = os.urandom(16)
code = base64.b32encode(raw).decode().rstrip("=")
groups, at = [], 0
for size in (5, 5, 4, 4, 4, 4):
    groups.append(code[at:at + size]); at += size
print("-".join(groups), raw.hex())'
}
secret=$(new_secret)
CODE=${secret% *}
HEX=${secret#* }
wrong=$(new_secret)
WRONG_CODE=${wrong% *}
[ "${#HEX}" -eq 32 ] && [ "${#CODE}" -eq 31 ] && [ "$CODE" != "$WRONG_CODE" ] || {
    printf '%s\n' 'FAIL: could not create distinct test secrets' >&2
    exit 1
}

port=$((21000 + $$ % 20000))

# start_listener LOG IDENTITY_MODE PROFILE
start_listener() {
    port=$((port + 1))
    python3 -I "$HERE/tests/tls-listener.py" "$port" "$HEX" "$2" "$3" "$1" 2>>"$1" &
    SERVER=$!
    i=0
    until grep -qx LISTENING "$1" 2>/dev/null; do
        i=$((i + 1))
        if ! kill -0 "$SERVER" 2>/dev/null || [ "$i" -ge 100 ]; then
            printf '%s\n' 'FAIL: listener did not start' >&2
            sed -n '1,15p' "$1" >&2
            exit 1
        fi
        sleep 0.1
    done
}
failed=0
run_case() {
    # run_case NAME CODE MODE EXPECT
    printf 'Case: %s\n' "$1"
    if ! printf '%s\n' "$2" | "$OUT/tests/tls-loopback" "$port" "$3" "$4"; then
        printf 'FAIL: client case %s\n' "$1"
        failed=1
    fi
    if ! wait "$SERVER"; then
        printf 'FAIL: listener case %s\n' "$1"
        failed=1
    fi
    SERVER=
}
expect_log() {
    # expect_log LOG LINE_PATTERN DESCRIPTION
    if grep -qE -- "^$2$" "$1"; then
        printf 'PASS: listener %s\n' "$3"
    else
        printf 'FAIL: listener did not record %s\n' "$3"
        failed=1
    fi
}

for mode in paired session; do
    log="$WORK/$mode.log"
    start_listener "$log" "$mode" v2
    run_case "v2 with $mode identity" "$CODE" "$mode" ready
    expect_log "$log" "IDENTITY $mode accepted" "$mode identity acceptance"
    expect_log "$log" 'CIPHER ECDHE-PSK-CHACHA20-POLY1305 VERSION TLSv1.2' 'the v2 cipher and TLS version'
    expect_log "$log" "ALPN 'locachy-extdisplay-v2'" 'the v2 ALPN'
    expect_log "$log" 'RESUMED False' 'a fresh handshake'
    expect_log "$log" 'FRAME-PING True' 'the framed control message'
done

log="$WORK/wrong-key.log"
start_listener "$log" session v2
run_case 'right identity, wrong key' "$WRONG_CODE" session reject-tls
expect_log "$log" 'IDENTITY session accepted' 'identity acceptance before the wrong key fails'
expect_log "$log" 'HANDSHAKE-REFUSED .+' 'wrong key rejection'

log="$WORK/wrong-identity.log"
start_listener "$log" paired v2
run_case 'right key, wrong identity HMAC' "$CODE" bad-mac reject-tls
expect_log "$log" 'IDENTITY paired rejected' 'altered HMAC rejection'
expect_log "$log" 'HANDSHAKE-REFUSED .+' 'handshake refusal with the altered HMAC'

log="$WORK/wrong-suite.log"
start_listener "$log" session old-suite
run_case 'TLS 1.2 with only the old 0x00A8 suite' "$CODE" session refuse
if grep -qxF 'CIPHER PSK-AES128-GCM-SHA256 VERSION TLSv1.2' "$log"; then
    printf '%s\n' 'PASS: old suite negotiated; sender refused it after the handshake'
else
    expect_log "$log" 'HANDSHAKE-REFUSED .+' 'old suite refusal during handshake'
fi
expect_log "$log" 'APP-BYTES 0' 'zero application bytes under the old suite'

log="$WORK/wrong-alpn.log"
start_listener "$log" session old-alpn
run_case 'listener with v1 ALPN only' "$CODE" session refuse
expect_log "$log" 'APP-BYTES 0' 'zero application bytes without the v2 ALPN'

log="$WORK/wrong-version.log"
start_listener "$log" session tls13
run_case 'TLS 1.3-only listener' "$CODE" session reject-tls
expect_log "$log" 'HANDSHAKE-REFUSED .+' 'TLS 1.3-only listener refusal'

if [ "$failed" -eq 0 ]; then
    printf '%s\n' 'PASS: loopback TLS v2 interoperability and refusal checks (not a cable run)'
    exit 0
fi
printf '%s\n' 'FAIL: loopback TLS v2 interoperability or refusal checks' >&2
for log in "$WORK"/*.log; do printf '%s\n' "== ${log##*/}" >&2; sed -n '1,12p' "$log" >&2; done
exit 1
