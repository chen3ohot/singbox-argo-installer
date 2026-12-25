# sing-box + Cloudflare Tunnel installer

One command installs sing-box (VLESS+WS, loopback only) plus a Cloudflare
Tunnel (Argo) exposing it on a hostname you name.

```bash
curl -fsSL https://cdn.jsdelivr.net/gh/chen3ohot/singbox-argo-installer@323ef1c/install.sh \
  | sudo bash -s -- --host hk1.11131311.xyz --token-file /tmp/cf-token
```

Works on Linux (systemd) and Synology DSM 4.x-7.x (no systemd: uses
`/usr/local/etc/rc.d`). Architectures: amd64, arm64, armv7, armv6, armv5, 386.

Requires only: bash, `curl` **or** GNU `wget`, tar, sed, awk. No python.
(Some DSM builds ship without curl; the script falls back to GNU wget.
Busybox wget is not enough because it lacks `--header`.)

Flags: see `bash install.sh --help` (`--host`, `--token-file`/`--token`,
`--zone`, `--port`, `--uuid`, `--path`, `--uninstall`, `--dry-run`, ...).

Re-running is safe: port / UUID / WS path are reused from
`/var/lib/singbox-argo/meta.env`, the tunnel and DNS record are reused or
patched, and both services are restarted.

The token is not stored in this repo. Use a zone-scoped Cloudflare API token:
DNS Read/Write + Zone Read on the target zone only, plus Cloudflare Tunnel
Read/Write on the account.
