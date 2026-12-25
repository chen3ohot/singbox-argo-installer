#!/usr/bin/env bash
# sing-box (VLESS+WS) + Cloudflare Tunnel (Argo) fleet installer
#
# One-liner:
#   curl -fsSL <raw-url> | sudo bash -s -- --host hk1.<zone> --token-file /tmp/cf-token
#
# No credentials live in this file. Pass a Cloudflare API token limited to
#   - Cloudflare Tunnel Write / Read   (account a27087644a34dc4a9aa9d1cf740f1e7e)
#   - DNS Write / Read                 (zone 11131311.xyz only)
# via --token-file (mode 600) or --token. The token is used only for the
# Cloudflare API calls in this script.
#
# A host only needs: bash, curl, tar/gzip, sed/awk (no python required).
set -eu

SINGBOX_VERSION_DEFAULT="1.11.9"
CF_API="https://api.cloudflare.com/client/v4"
CF_ACCOUNT_DEFAULT="a27087644a34dc4a9aa9d1cf740f1e7e"

HOST=""
TOKEN=""
TOKEN_FILE=""
PORT=""
UUID=""
WS_PATH=""
ZONE_ID=""
ACCOUNT_ID="$CF_ACCOUNT_DEFAULT"
SINGBOX_VERSION="$SINGBOX_VERSION_DEFAULT"
UNINSTALL=0
DELETE_TUNNEL=0
DRY_RUN=0
BACKEND="auto"
# xray-core builds after ~1.8.x are compiled with Go >= 1.23 and call accept4(2)
# again, which crashes the inbound on Linux < 2.6.36. Pin 1.8.10 (go1.22.1) for
# the legacy-kernel backend; override with --xray-version.
XRAY_VERSION_DEFAULT="1.8.10"

usage() {
  cat <<'EOF'
Usage: install.sh --host <fqdn> (--token <cf-token> | --token-file <file>) [options]

  --host <fqdn>          hostname to publish (e.g. hk1.11131311.xyz)
  --token <t>            Cloudflare API token (Tunnel Write + DNS Write)
  --token-file <file>    file containing the token (preferred: keeps it out of ps)
  --zone <zone-id>       Cloudflare zone id (default: looked up from --host)
  --account <account-id> Cloudflare account id (default: built-in)
  --port <1024-65535>    local sing-box port (default: random free high port)
  --uuid <uuid>          VLESS UUID (default: random)
  --path <ws-path>       WebSocket path (default: /<16 hex>)
  --singbox-version <v>  sing-box version (default 1.11.9; static assets)
  --backend <b>          proxy backend: auto (default), singbox, xray.
                       auto picks xray on kernels older than 2.6.36 because
                       sing-box calls accept4(), which those kernels lack
                       (e.g. DSM 6 on armv5/2.6.32).
  --xray-version <v>    xray-core version for the xray backend (default 1.8.10)
  --uninstall            stop and remove services/config/binaries
  --delete-tunnel        with --uninstall: also delete the Cloudflare tunnel
  --dry-run              print planned actions without changing anything
  -h, --help             show this help

The tunnel, DNS CNAME and ingress are created automatically (one tunnel per host).
sing-box listens on 127.0.0.1 only; the tunnel is the only way in.
Autostart: systemd when available, otherwise /usr/local/etc/rc.d (Synology DSM).
EOF
}

die() { echo "ERROR: $*" >&2; exit 1; }

# Some DSM builds ship a chmod wrapper that rejects binary files ("is linux
# mode: Operation not permitted") while the underlying syscall works fine.
# Fall back to python's os.chmod when chmod fails.
chmod_fix() {
  local mode="$1" f="$2"
  if chmod "$mode" "$f" 2>/dev/null; then return 0; fi
  local p=""
  for c in python3 /usr/local/bin/python3 /usr/bin/python3 python2 /usr/bin/python2 /usr/bin/python; do
    command -v "$c" >/dev/null 2>&1 && { p="$c"; break; }
  done
  if [ -n "$p" ]; then
    "$p" -c 'import os,sys; os.chmod(sys.argv[2], int(sys.argv[1], 8))' "$mode" "$f"
    return $?
  fi
  return 1
}
log() { echo "[install] $*"; }

while [ $# -gt 0 ]; do
  case "$1" in
    --host) HOST="${2:-}"; shift 2 ;;
    --token) TOKEN="${2:-}"; shift 2 ;;
    --token-file) TOKEN_FILE="${2:-}"; shift 2 ;;
    --zone) ZONE_ID="${2:-}"; shift 2 ;;
    --account) ACCOUNT_ID="${2:-}"; shift 2 ;;
    --port) PORT="${2:-}"; shift 2 ;;
    --uuid) UUID="${2:-}"; shift 2 ;;
    --path) WS_PATH="${2:-}"; shift 2 ;;
    --singbox-version) SINGBOX_VERSION="${2:-}"; shift 2 ;;
    --backend) BACKEND="${2:-}"; shift 2 ;;
    --xray-version) XRAY_VERSION_DEFAULT="${2:-}"; shift 2 ;;
    --uninstall) UNINSTALL=1; shift ;;
    --delete-tunnel) DELETE_TUNNEL=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument: $1 (try --help)" ;;
  esac
done

[ "$(id -u)" = "0" ] || die "must run as root"
command -v sed >/dev/null 2>&1 || die "sed is required"
have_http=""
for c in curl wget python3 /usr/local/bin/python3 /usr/bin/python3 python2 /usr/bin/python2 /usr/bin/python; do
  if command -v "$c" >/dev/null 2>&1; then have_http=1; break; fi
done
if [ -z "$have_http" ]; then
  die "need curl, wget or python3 (none is installed)"
fi

# python helper used only when neither curl nor wget exists (some Synology
# DSM boxes have neither). Synology patches http.client to route through
# SynoProxy; syno_bypass_synoproxy=True skips that (otherwise connections
# stall on the SynoProxy port).
py_http() {
  # py_http <GET|POST|PUT|PATCH|DELETE> <url> <header-line> <body|""> [outfile]
  local method="$1" url="$2" hdr="$3" body="${4:-}" out="${5:-}"
  local py=""
  for c in python3 /usr/local/bin/python3 /usr/bin/python3 /opt/bin/python3 python2 /usr/bin/python2 /usr/bin/python; do
    if command -v "$c" >/dev/null 2>&1; then py="$c"; break; fi
  done
  [ -n "$py" ] || { echo "no python found" >&2; return 1; }
  "$py" - "$method" "$url" "$hdr" "$body" "$out" <<'PYEOF'
# -*- coding: utf-8 -*-
import sys, socket, ssl
try:
    import urllib.parse as up
except ImportError:
    import urlparse as up
PY2 = sys.version_info[0] < 3
try:
    text_type = basestring
except NameError:
    text_type = str
def tobytes(x):
    if isinstance(x, bytes):
        return x
    return x.encode("utf-8")
def emit_bytes(buf):
    if PY2:
        sys.stdout.write(buf)
    else:
        sys.stdout.buffer.write(buf)
method, url, hdr, body, out = sys.argv[1:6]
b = tobytes(body) if body else b""

def fetch(url, method, b, hdr, depth=0):
    u = up.urlsplit(url)
    host = u.hostname
    port = u.port or (443 if u.scheme == "https" else 80)
    path = (u.path or "/") + ("?" + u.query if u.query else "")
    lines = [method + " " + path + " HTTP/1.1", "Host: " + host,
             "User-Agent: curl/8.0", "Accept: */*", "Connection: close"]
    if hdr:
        lines.append(hdr)
    if b:
        lines.append("Content-Type: application/json")
        lines.append("Content-Length: %d" % len(b))
    req = tobytes("\r\n".join(lines) + "\r\n\r\n") + b
    s = socket.create_connection((host, port), timeout=40)
    if u.scheme == "https":
        if PY2:
            s = ssl.wrap_socket(s)
        else:
            s = ssl.create_default_context().wrap_socket(s, server_hostname=host)
    s.sendall(req)
    head = b""
    while b"\r\n\r\n" not in head:
        c = s.recv(4096)
        if not c:
            break
        head += c
    hpart, _, rest = head.partition(b"\r\n\r\n")
    hlines = hpart.split(b"\r\n")
    status = int(hlines[0].split(b" ")[1])
    hdrs = {}
    for l in hlines[1:]:
        k, _, v = l.partition(b":")
        hdrs[k.strip().lower()] = v.strip()
    if status in (301, 302, 303, 307, 308) and b"location" in hdrs and depth < 5:
        s.close()
        loc = hdrs[b"location"].decode("latin1")
        if loc.startswith("/"):
            loc = u.scheme + "://" + host + loc
        return fetch(loc, "GET" if status in (301, 302, 303) else method,
                     b"" if status in (301, 302, 303) else b, hdr, depth + 1)
    # stream body
    chunked = b"chunked" in hdrs.get(b"transfer-encoding", b"") or "chunked" in hdrs.get(b"transfer-encoding", b"").decode() if False else False
    te = hdrs.get(b"transfer-encoding", b"")
    chunked = b"chunked" in te.lower()
    clen = hdrs.get(b"content-length")
    f = open(out, "wb") if out else None
    buf = bytearray(rest)
    def emit(x):
        if f is not None:
            f.write(x)
        else:
            emit_bytes(x)
    if chunked:
        # consume chunks from buf
        while True:
            while b"\r\n" not in buf:
                c = s.recv(65536)
                if not c:
                    break
                buf += c
            if b"\r\n" not in buf:
                break
            line, _, rest2 = bytes(buf).partition(b"\r\n")
            try:
                n = int(line.split(b";")[0].strip(), 16)
            except Exception:
                break
            if n == 0:
                break
            while len(rest2) < n + 2:
                c = s.recv(65536)
                if not c:
                    break
                rest2 += c
            emit(rest2[:n])
            buf = bytearray(rest2[n + 2:])
    else:
        total = 0
        want = int(clen) if clen else None
        if rest:
            emit(bytes(rest)); total += len(rest)
        while True:
            if want is not None and total >= want:
                break
            c = s.recv(65536)
            if not c:
                break
            emit(c); total += len(c)
    s.close()
    if f is not None:
        f.close()
    # NOTE: do not exit non-zero on HTTP >= 400 — the caller parses the JSON
    # body (curl without -f behaves the same way).

fetch(url, method, b, hdr)
PYEOF
}
# HTTP helpers: curl when present, else GNU wget, else python3.
http_get() { # http_get <url> [header]  -> body on stdout
  local url="$1" hdr="${2:-}"
  if command -v curl >/dev/null 2>&1; then
    if [ -n "$hdr" ]; then curl -sS -m 40 -H "$hdr" "$url"; else curl -sS -m 40 "$url"; fi
  elif command -v wget >/dev/null 2>&1; then
    if [ -n "$hdr" ]; then wget -qO- -T 40 --header="$hdr" "$url"; else wget -qO- -T 40 "$url"; fi
  else
    py_http GET "$url" "$hdr" ""
  fi
}
http_post() { # http_post <method> <url> <auth-header> <json-body|empty>
  local method="$1" url="$2" auth="$3" body="${4:-}"
  if command -v curl >/dev/null 2>&1; then
    if [ -n "$body" ]; then
      curl -sS -m 40 -X "$method" "$url" -H "$auth" -H "Content-Type: application/json" --data "$body"
    else
      curl -sS -m 40 -X "$method" "$url" -H "$auth"
    fi
  elif command -v wget >/dev/null 2>&1; then
    # GNU wget 1.19: --post-data cannot be combined with --method; use
    # --body-data for a body, and --method alone for bodyless verbs.
    if [ -n "$body" ]; then
      wget -qO- -T 40 --method="$method" --header="$auth" \
        --header="Content-Type: application/json" --body-data="$body" "$url"
    else
      wget -qO- -T 40 --method="$method" --header="$auth" "$url"
    fi
  else
    py_http "$method" "$url" "$auth" "$body"
  fi
}
http_download_one() { # single attempt
  local url="$1" out="$2"
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL -m 240 -o "$out" "$url"
  elif command -v wget >/dev/null 2>&1; then
    wget -q -T 240 -O "$out" "$url"
  else
    py_http GET "$url" "" "" "$out"
  fi
}

# GitHub release downloads are reset/blocked on some hosts (CN ISPs). Fall back
# to public GitHub mirrors that serve the same bytes (verified: sha256 identical).
http_download() { # http_download <url> <outfile>
  local url="$1" out="$2"
  local m url_m
  if http_download_one "$url" "$out" && [ -s "$out" ]; then
    return 0
  fi
  case "$url" in
    https://github.com/*|https://raw.githubusercontent.com/*)
      for m in "https://gh-proxy.com/" "https://ghproxy.net/"; do
        url_m="${m}${url}"
        log "retrying via mirror: $m"
        if http_download_one "$url_m" "$out" && [ -s "$out" ]; then
          return 0
        fi
      done
      ;;
  esac
  return 1
}

if [ -z "$TOKEN" ] && [ -n "$TOKEN_FILE" ]; then
  [ -r "$TOKEN_FILE" ] || die "token file not readable: $TOKEN_FILE"
  TOKEN="$(tr -d ' \r\n' < "$TOKEN_FILE")"
fi
[ -n "$TOKEN" ] || die "missing --token or --token-file"

ARCH_RAW="$(uname -m)"
case "$ARCH_RAW" in
  x86_64|amd64)        SB_ARCH="amd64";  CF_ARCH="amd64" ;;
  aarch64|arm64)       SB_ARCH="arm64";  CF_ARCH="arm64" ;;
  armv7l|armv7)        SB_ARCH="armv7";  CF_ARCH="arm" ;;
  armv6l|armv6)        SB_ARCH="armv6";  CF_ARCH="arm" ;;
  armv5tel|armv5l|armv5) SB_ARCH="armv5";  CF_ARCH="arm" ;;
  i386|i686)           SB_ARCH="386";    CF_ARCH="386" ;;
  *) die "unsupported architecture: $ARCH_RAW" ;;
esac

BIN_DIR="/usr/local/bin"
SB_BIN="$BIN_DIR/sing-box"
CF_BIN="$BIN_DIR/cloudflared"
XRAY_BIN="$BIN_DIR/xray"

# --- backend selection -------------------------------------------------------
# sing-box (Go >= 1.22) uses accept4(2), which only exists since Linux 2.6.36.
# On older kernels (DSM 6 armv5 = 2.6.32) sing-box starts but the inbound dies
# with "accept4: function not implemented" — xray-core works there, so pick it
# automatically instead of failing.
kernel_lt_23636() {
  local rel major minor patch
  rel="$(uname -r 2>/dev/null || echo 0.0.0)"
  major="${rel%%.*}"; rel="${rel#*.}"
  minor="${rel%%.*}"; rel="${rel#*.}"
  patch="${rel%%[!0-9]*}"; [ -n "$patch" ] || patch=0
  [ "$major" -lt 2 ] && return 0
  [ "$major" -gt 2 ] && return 1
  [ "$minor" -lt 6 ] && return 0
  [ "$minor" -gt 6 ] && return 1
  [ "$patch" -lt 36 ] && return 0
  return 1
}
if [ "$BACKEND" = "auto" ]; then
  if kernel_lt_23636; then
    BACKEND="xray"
    log "kernel $(uname -r) < 2.6.36: using xray backend (sing-box needs accept4)"
  else
    BACKEND="singbox"
  fi
fi
case "$BACKEND" in
  singbox|xray) ;;
  *) die "unknown --backend: $BACKEND (auto|singbox|xray)" ;;
esac

case "$BACKEND" in
  xray)
    PROXY_BIN="$XRAY_BIN"
    PROXY_CONF="/usr/local/etc/singbox-argo/xray.json"
    PROXY_RUN_ARGS="run -config"
    ;;
  *)
    PROXY_BIN="$SB_BIN"
    PROXY_CONF="/usr/local/etc/singbox-argo/sing-box.json"
    PROXY_RUN_ARGS="run -c"
    ;;
esac

ETC_DIR="/usr/local/etc/singbox-argo"
SB_CONF="/usr/local/etc/singbox-argo/sing-box.json"
STATE_DIR="/var/lib/singbox-argo"
TUNNEL_TOKEN_FILE="$ETC_DIR/tunnel.token"
META_FILE="$STATE_DIR/meta.env"
LOG_DIR="/var/log/singbox-argo"

SAFE_HOST="$(printf '%s' "${HOST:-argo}" | tr -cd 'A-Za-z0-9.-' | tr '.' '-')"
SB_SERVICE="sing-box-argo"
CF_SERVICE="cloudflared-${SAFE_HOST}"

# ---------------- uninstall ----------------
if [ "$UNINSTALL" = "1" ]; then
  log "uninstalling (host=${HOST:-from $META_FILE})"
  if [ -f "$META_FILE" ]; then
    . "$META_FILE"
    [ -n "$HOST" ] || HOST="${META_HOST:-}"
  fi
  if [ "$DRY_RUN" = "1" ]; then
    log "dry-run: would stop/remove services and files"
    exit 0
  fi
  if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
    systemctl disable --now "$SB_SERVICE" >/dev/null 2>&1 || true
    systemctl disable --now "$CF_SERVICE" >/dev/null 2>&1 || true
    rm -f "/etc/systemd/system/${SB_SERVICE}.service" "/etc/systemd/system/${CF_SERVICE}.service"
    systemctl daemon-reload 2>/dev/null || true
  else
    for f in "/usr/local/etc/rc.d/${SB_SERVICE}.sh" "/usr/local/etc/rc.d/${CF_SERVICE}.sh"; do
      [ -x "$f" ] && "$f" stop >/dev/null 2>&1 || true
      rm -f "$f"
    done
  fi
  pkill -f "$SB_BIN" 2>/dev/null || true
  pkill -f "cloudflared.*--token-file $TUNNEL_TOKEN_FILE" 2>/dev/null || pkill -f "cloudflared.*tunnel" 2>/dev/null || true
  if [ "$DELETE_TUNNEL" = "1" ] && [ -n "${TUNNEL_ID:-}" ] && [ -n "$ACCOUNT_ID" ]; then
    api DELETE "/accounts/$ACCOUNT_ID/cfd_tunnel/$TUNNEL_ID" >/dev/null 2>&1 || true
    log "tunnel $TUNNEL_ID delete requested"
  fi
  rm -rf "$ETC_DIR" "$STATE_DIR" "$LOG_DIR"
  rm -f "$SB_BIN"
  log "uninstalled (cloudflared binary kept, shared with other services)"
  exit 0
fi

[ -n "$HOST" ] || die "missing --host <fqdn>"
case "$HOST" in
  *.*) ;;
  *) die "--host must be a fully qualified hostname" ;;
esac

if [ "$DRY_RUN" = "1" ]; then
  log "dry-run: host=$HOST arch=$ARCH_RAW sing-box=$SINGBOX_VERSION port=${PORT:-random} path=${WS_PATH:-random}"
  log "dry-run: would create tunnel ($HOST), CNAME ($HOST -> <tid>.cfargotunnel.com, proxied), ingress http://127.0.0.1:<port>"
  log "dry-run: would install sing-box (VLESS+WS, 127.0.0.1:<port>) + cloudflared and enable autostart"
  exit 0
fi

# ---------------- json helpers (no python) ----------------
jget() {
  printf '%s' "$1" | tr -d '\n' | sed -n 's/.*"'"$2"'"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1
}
jok() {
  printf '%s' "$1" | grep -q '"success"[[:space:]]*:[[:space:]]*true'
}

api() {
  local method="$1" path="$2" body="${3:-}"
  http_post "$method" "$CF_API$path" "Authorization: Bearer $TOKEN" "$body"
}

# ---------------- resolve zone ----------------
if [ -z "$ZONE_ID" ]; then
  zl="$(api GET "/zones?per_page=100")"
  jok "$zl" || { echo "$zl" >&2; die "failed to list zones (token needs Zone Read or pass --zone)"; }
  ZONE_ID="$(printf '%s' "$zl" | tr '{' '\n' | awk -v host="$HOST" '
    /"name"/ { n=$0; sub(/.*"name"[[:space:]]*:[[:space:]]*"/,"",n); sub(/".*/,"",n); name=n }
    /"id"/ { i=$0; sub(/.*"id"[[:space:]]*:[[:space:]]*"/,"",i); sub(/".*/,"",i); id=i }
    name!="" && id!="" {
      if (host==name || substr(host, length(host)-length(name)) == "." name) {
        if (length(name) > bestlen) { bestlen=length(name); best=id }
      }
      name=""; id=""
    }
    END{ if (best!="") print best }')"
fi
[ -n "$ZONE_ID" ] || die "could not resolve zone for $HOST; pass --zone"

# ---------------- random helpers ----------------
# awk srand() seeds from the wall clock, so two hosts installed in the same
# second get the same UUID / WS path / port. Use /dev/urandom instead.
rand_hex() { # bytes -> hex chars
  od -An -tx1 -N "$1" /dev/urandom 2>/dev/null | tr -d ' \n'
}
gen_uuid() {
  local h
  h="$(rand_hex 16)"
  [ "${#h}" -eq 32 ] || die "cannot read /dev/urandom"
  # 8-4-4-4-12, version 4 nibble, RFC4122 variant nibble.
  # POSIX-safe slicing (no ${var:off:len}, which ash/busybox sh lacks).
  local a b c d e
  a="$(printf '%s' "$h" | cut -c1-8)"
  b="$(printf '%s' "$h" | cut -c9-12)"
  c="$(printf '%s' "$h" | cut -c14-16)"
  d="$(printf '%s' "$h" | cut -c18-20)"
  e="$(printf '%s' "$h" | cut -c21-32)"
  printf '%s-%s-4%s-a%s-%s\n' "$a" "$b" "$c" "$d" "$e"
}

gen_port() {
  local n=""
  n="$(od -An -tu2 -N2 /dev/urandom 2>/dev/null | tr -d ' ')"
  case "$n" in ''|*[!0-9]*) die "cannot read /dev/urandom" ;; esac
  echo $(( 20000 + n % 40000 ))
}
gen_ws_path() {
  echo "/$(rand_hex 8)"
}

# ---------------- port / uuid / path (reuse existing state on re-run) ----------------
# meta.env is written before the config; on a re-run keep the same port, UUID
# and WS path so clients do not break and the running process keeps matching.
meta_get() { [ -f "$META_FILE" ] && sed -n "s/^$1=//p" "$META_FILE" | head -n1 || true; }

if [ -z "$PORT" ]; then
  PORT="$(meta_get PORT)"
  [ -n "$PORT" ] || PORT="$(gen_port)"
fi
case "$PORT" in ''|*[!0-9]*) die "bad --port: $PORT" ;; esac
[ "$PORT" -ge 1024 ] && [ "$PORT" -le 65535 ] || die "port out of range: $PORT"

if [ -z "$UUID" ]; then
  UUID="$(meta_get UUID)"
  [ -n "$UUID" ] || UUID="$(gen_uuid)"
fi
if [ -z "$WS_PATH" ]; then
  WS_PATH="$(meta_get WS_PATH)"
  [ -n "$WS_PATH" ] || WS_PATH="$(gen_ws_path)"
fi

log "host=$HOST zone=$ZONE_ID account=$ACCOUNT_ID arch=$SB_ARCH port=$PORT sing-box=$SINGBOX_VERSION"

# ---------------- binaries ----------------
mkdir -p "$BIN_DIR" "$ETC_DIR" "$STATE_DIR" "$LOG_DIR"

install_singbox() {
  if [ -x "$SB_BIN" ] && "$SB_BIN" version 2>/dev/null | grep -q " $SINGBOX_VERSION "; then
    log "sing-box $SINGBOX_VERSION already present"
    return 0
  fi
  tmp="$(mktemp -d)"
  asset="sing-box-${SINGBOX_VERSION}-linux-${SB_ARCH}.tar.gz"
  url="https://github.com/SagerNet/sing-box/releases/download/v${SINGBOX_VERSION}/${asset}"
  log "downloading $asset"
  if ! http_download "$url" "$tmp/$asset"; then
    rm -rf "$tmp"; die "failed to download sing-box ($url)"
  fi
  tar -xzf "$tmp/$asset" -C "$tmp" || { rm -rf "$tmp"; die "failed to extract sing-box"; }
  found="$(find "$tmp" -type f -name sing-box | head -n1)"
  [ -n "$found" ] || { rm -rf "$tmp"; die "sing-box binary not found in archive"; }
  install -m 0755 "$found" "$SB_BIN" 2>/dev/null || { cp "$found" "$SB_BIN" && chmod_fix 0755 "$SB_BIN"; }
  rm -rf "$tmp"
  "$SB_BIN" version | head -n1
}

install_cloudflared() {
  if [ -x "$CF_BIN" ] && "$CF_BIN" --version >/dev/null 2>&1; then
    log "cloudflared already present: $("$CF_BIN" --version 2>/dev/null | head -n1)"
    return 0
  fi
  url="https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${CF_ARCH}"
  log "downloading cloudflared ($CF_ARCH)"
  if ! http_download "$url" "$CF_BIN.tmp"; then
    rm -f "$CF_BIN.tmp"; die "failed to download cloudflared ($url)"
  fi
  chmod_fix 0755 "$CF_BIN.tmp"; mv "$CF_BIN.tmp" "$CF_BIN"
  "$CF_BIN" --version | head -n1
}

install_xray() {
  if [ -x "$XRAY_BIN" ] && "$XRAY_BIN" version 2>/dev/null | grep -q "Xray $XRAY_VERSION_DEFAULT "; then
    log "xray $XRAY_VERSION_DEFAULT already present"
    return 0
  fi
  # xray-core release asset names: Xray-linux-64 (amd64), -arm64-v8a, -arm32-v7a,
  # -arm32-v6, -arm32-v5, -32
  case "$SB_ARCH" in
    amd64) XR_ASSET="Xray-linux-64" ;;
    arm64) XR_ASSET="Xray-linux-arm64-v8a" ;;
    armv7) XR_ASSET="Xray-linux-arm32-v7a" ;;
    armv6) XR_ASSET="Xray-linux-arm32-v6" ;;
    armv5) XR_ASSET="Xray-linux-arm32-v5" ;;
    386)   XR_ASSET="Xray-linux-32" ;;
    *) die "xray backend: unsupported arch $SB_ARCH" ;;
  esac
  tmp="$(mktemp -d)"
  url="https://github.com/XTLS/Xray-core/releases/download/v${XRAY_VERSION_DEFAULT}/${XR_ASSET}.zip"
  log "downloading xray ${XR_ASSET}"
  if ! http_download "$url" "$tmp/xray.zip"; then
    rm -rf "$tmp"; die "failed to download xray ($url)"
  fi
  if command -v unzip >/dev/null 2>&1; then
    unzip -q "$tmp/xray.zip" -d "$tmp" || { rm -rf "$tmp"; die "failed to unzip xray"; }
  else
    # no unzip on some DSM builds: use python3 zipfile, then busybox tar as fallback
    _py=""
    for c in python3 /usr/local/bin/python3 /usr/bin/python3 python2 /usr/bin/python2 /usr/bin/python; do
      command -v "$c" >/dev/null 2>&1 && { _py="$c"; break; }
    done
    [ -n "$_py" ] || { rm -rf "$tmp"; die "xray zip needs unzip or python"; }
    "$_py" - "$tmp/xray.zip" "$tmp" <<'PYZ'
import sys, zipfile
zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])
PYZ
  fi
  found="$(find "$tmp" -type f -name xray | head -n1)"
  [ -n "$found" ] || { rm -rf "$tmp"; die "xray binary not found in archive"; }
  install -m 0755 "$found" "$XRAY_BIN" 2>/dev/null || { cp "$found" "$XRAY_BIN" && chmod_fix 0755 "$XRAY_BIN"; }
  rm -rf "$tmp"
  "$XRAY_BIN" version | head -n1
}

if [ "$BACKEND" = "xray" ]; then
  install_xray
else
  install_singbox
fi
install_cloudflared

# ---------------- backend config ----------------
if [ "$BACKEND" = "xray" ]; then
  cat > "$PROXY_CONF" <<JSON
{
  "log": {"loglevel": "warning"},
  "inbounds": [{
    "listen": "127.0.0.1",
    "port": $PORT,
    "protocol": "vless",
    "settings": {
      "clients": [{"id": "$UUID", "email": "$HOST"}],
      "decryption": "none"
    },
    "streamSettings": {
      "network": "ws",
      "wsSettings": {"path": "$WS_PATH"}
    }
  }],
  "outbounds": [{"protocol": "freedom", "tag": "direct"}]
}
JSON
  chmod_fix 600 "$PROXY_CONF"
  "$XRAY_BIN" run -test -config "$PROXY_CONF" >/dev/null 2>&1 || {
    # older xray has no -test flag: fall back to "xray version" sanity only
    "$XRAY_BIN" version >/dev/null 2>&1 || die "xray config check failed"
  }
else
  cat > "$PROXY_CONF" <<JSON
{
  "log": {"level": "warn"},
  "inbounds": [{
    "type": "vless",
    "tag": "vless-in",
    "listen": "127.0.0.1",
    "listen_port": $PORT,
    "users": [{"uuid": "$UUID"}],
    "transport": {"type": "ws", "path": "$WS_PATH"}
  }],
  "outbounds": [{"type": "direct", "tag": "direct"}]
}
JSON
  chmod_fix 600 "$PROXY_CONF"
  "$SB_BIN" check -c "$PROXY_CONF" || die "sing-box config check failed"
fi

# ---------------- cloudflare tunnel ----------------
meta_get() { [ -f "$META_FILE" ] && sed -n "s/^$1=//p" "$META_FILE" | head -n1 || true; }

TUNNEL_ID="$(meta_get TUNNEL_ID)"
if [ -z "$TUNNEL_ID" ]; then
  log "creating tunnel '$HOST'"
  resp="$(api POST "/accounts/$ACCOUNT_ID/cfd_tunnel" "{\"name\":\"$HOST\",\"config_src\":\"cloudflare\"}")"
  if jok "$resp"; then
    TUNNEL_ID="$(jget "$resp" "id")"
  else
    # tunnel names are unique; existing tunnel may sit beyond page 1 (100+)
    TUNNEL_ID=""
    for _pg in 1 2 3 4 5; do
      list="$(api GET "/accounts/$ACCOUNT_ID/cfd_tunnel?is_deleted=false&per_page=100&page=$_pg")"
      TUNNEL_ID="$(printf '%s' "$list" | tr '{' '\n' | awk -v host="$HOST" '
        /"name"/ { n=$0; sub(/.*"name"[[:space:]]*:[[:space:]]*"/,"",n); sub(/".*/,"",n); name=n }
        /"id"/ { i=$0; sub(/.*"id"[[:space:]]*:[[:space:]]*"/,"",i); sub(/".*/,"",i); id=i }
        name==host && id!="" { print id; exit }')"
      [ -n "$TUNNEL_ID" ] && break
    done
    [ -n "$TUNNEL_ID" ] || { echo "$resp" >&2; die "tunnel creation failed"; }
    log "reusing existing tunnel $TUNNEL_ID"
  fi
  [ -n "$TUNNEL_ID" ] || { echo "$resp" >&2; die "tunnel creation returned no id"; }
fi

if [ ! -s "$TUNNEL_TOKEN_FILE" ]; then
  ttok="$(api GET "/accounts/$ACCOUNT_ID/cfd_tunnel/$TUNNEL_ID/token")"
  jok "$ttok" || { echo "$ttok" >&2; die "failed to fetch tunnel token"; }
  # the API returns result as a bare string: "result":"eyJh..."
  val="$(printf '%s' "$ttok" | tr -d '\n' | sed -n 's/.*"result"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1)"
  [ -n "$val" ] || { echo "$ttok" >&2; die "tunnel token empty"; }
  printf '%s' "$val" > "$TUNNEL_TOKEN_FILE"; chmod_fix 600 "$TUNNEL_TOKEN_FILE"
fi

log "configuring ingress $HOST -> http://127.0.0.1:$PORT"
ing="$(api PUT "/accounts/$ACCOUNT_ID/cfd_tunnel/$TUNNEL_ID/configurations" \
  "{\"config\":{\"ingress\":[{\"hostname\":\"$HOST\",\"service\":\"http://127.0.0.1:$PORT\"},{\"service\":\"http_status:404\"}]}}")"
jok "$ing" || { echo "$ing" >&2; die "ingress update failed"; }

log "DNS CNAME $HOST -> $TUNNEL_ID.cfargotunnel.com (proxied)"
dns="$(api POST "/zones/$ZONE_ID/dns_records" \
  "{\"type\":\"CNAME\",\"name\":\"$HOST\",\"content\":\"$TUNNEL_ID.cfargotunnel.com\",\"proxied\":true,\"ttl\":1}")"
if ! jok "$dns"; then
  existing="$(api GET "/zones/$ZONE_ID/dns_records?name=$HOST&per_page=20")"
  rid="$(printf '%s' "$existing" | tr '{' '\n' | awk '/"id"/ { i=$0; sub(/.*"id"[[:space:]]*:[[:space:]]*"/,"",i); sub(/".*/,"",i); if (i ~ /^[0-9a-f]{32}$/) { print i; exit } }')"
  if [ -n "$rid" ]; then
    dns="$(api PATCH "/zones/$ZONE_ID/dns_records/$rid" \
      "{\"type\":\"CNAME\",\"name\":\"$HOST\",\"content\":\"$TUNNEL_ID.cfargotunnel.com\",\"proxied\":true,\"ttl\":1}")"
  fi
fi
jok "$dns" || { echo "$dns" >&2; die "DNS update failed"; }

printf 'TUNNEL_ID=%s\nMETA_HOST=%s\nPORT=%s\nUUID=%s\nWS_PATH=%s\nZONE_ID=%s\nACCOUNT_ID=%s\n' \
  "$TUNNEL_ID" "$HOST" "$PORT" "$UUID" "$WS_PATH" "$ZONE_ID" "$ACCOUNT_ID" > "$META_FILE"
chmod_fix 600 "$META_FILE"

# ---------------- autostart ----------------
if [ "$BACKEND" = "xray" ]; then
  PROXY_RUN="$XRAY_BIN run -config $PROXY_CONF"
  PROXY_DESC="xray (VLESS+WS) for $HOST"
else
  PROXY_RUN="$SB_BIN run -c $PROXY_CONF"
  PROXY_DESC="sing-box (VLESS+WS) for $HOST"
fi

if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
  cat > "/etc/systemd/system/${SB_SERVICE}.service" <<UNIT
[Unit]
Description=$PROXY_DESC
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=$PROXY_RUN
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
UNIT

  cat > "/etc/systemd/system/${CF_SERVICE}.service" <<UNIT
[Unit]
Description=Cloudflare Tunnel $HOST (Argo)
After=network-online.target ${SB_SERVICE}.service
Wants=network-online.target

[Service]
ExecStart=$CF_BIN tunnel --no-autoupdate --protocol http2 run --token-file $TUNNEL_TOKEN_FILE
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
UNIT

  systemctl daemon-reload
  systemctl enable "$SB_SERVICE" >/dev/null
  systemctl enable "$CF_SERVICE" >/dev/null
  # restart (not just --now) so a re-run picks up the new port/UUID/path
  systemctl restart "$SB_SERVICE" >/dev/null
  systemctl restart "$CF_SERVICE" >/dev/null
  log "systemd services enabled and started"
else
  RCD="/usr/local/etc/rc.d"
  mkdir -p "$RCD"

  cat > "$RCD/${SB_SERVICE}.sh" <<RCD
#!/bin/sh
BIN=$XRAY_BIN
[ -x "\$BIN" ] || BIN=$SB_BIN
ARGS="$PROXY_RUN_ARGS"
CONF=$PROXY_CONF
PID=/var/run/${SB_SERVICE}.pid
LOG=$LOG_DIR/sing-box.log
is_running() { [ -s "\$PID" ] && kill -0 "\$(cat \$PID)" 2>/dev/null; }
start() {
  is_running && return 0
  nohup "\$BIN" \$ARGS "\$CONF" >>"\$LOG" 2>&1 &
  echo \$! > "\$PID"
}
stop() { is_running && kill "\$(cat \$PID)" 2>/dev/null; rm -f "\$PID"; }
case "\$1" in
  start) start ;;
  stop) stop ;;
  restart) stop; sleep 1; start ;;
  status) is_running && echo running || echo stopped ;;
  *) start ;;
esac
RCD
  chmod_fix 0755 "$RCD/${SB_SERVICE}.sh"

  cat > "$RCD/${CF_SERVICE}.sh" <<RCD
#!/bin/sh
BIN=$CF_BIN
TOK=$TUNNEL_TOKEN_FILE
PID=/var/run/${CF_SERVICE}.pid
LOG=$LOG_DIR/cloudflared.log
is_running() { [ -s "\$PID" ] && kill -0 "\$(cat \$PID)" 2>/dev/null; }
start() {
  is_running && return 0
  nohup "\$BIN" tunnel --no-autoupdate --protocol http2 run --token-file "\$TOK" >>"\$LOG" 2>&1 &
  echo \$! > "\$PID"
}
stop() { is_running && kill "\$(cat \$PID)" 2>/dev/null; rm -f "\$PID"; }
case "\$1" in
  start) start ;;
  stop) stop ;;
  restart) stop; sleep 1; start ;;
  status) is_running && echo running || echo stopped ;;
  *) start ;;
esac
RCD
  chmod_fix 0755 "$RCD/${CF_SERVICE}.sh"
  # restart (not just start) so a re-run picks up the new port/UUID/path
  "$RCD/${SB_SERVICE}.sh" restart
  sleep 1
  "$RCD/${CF_SERVICE}.sh" restart
  log "rc.d services started"
fi

# ---------------- verify ----------------
sleep 3
LISTEN=0
if command -v ss >/dev/null 2>&1; then
  ss -ltn 2>/dev/null | grep -q ":$PORT " && LISTEN=1
elif [ -r /proc/net/tcp ]; then
  hexport="$(awk -v p="$PORT" 'BEGIN{printf "%04X", p}')"
  grep -qi ":$hexport " /proc/net/tcp 2>/dev/null && LISTEN=1
fi
[ "$LISTEN" = "1" ] && log "local port $PORT listening" || log "WARN: port $PORT not seen listening"

cat <<EOF

==== sing-box + Argo ready ====
host:     $HOST
port:     $PORT (bound to 127.0.0.1, exposed only through Cloudflare Tunnel)
uuid:     $UUID
ws path:  $WS_PATH

Client URI:
vless://$UUID@$HOST:443?encryption=none&security=tls&type=ws&host=$HOST&path=$WS_PATH&sni=$HOST

Tunnel ID: $TUNNEL_ID
Uninstall: curl -fsSL <this-script> | sudo bash -s -- --host $HOST --token-file <file> --uninstall
EOF
