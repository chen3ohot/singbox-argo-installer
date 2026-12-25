# sing-box + Cloudflare Tunnel installer

One command installs sing-box (VLESS+WS, loopback only) plus a Cloudflare
Tunnel (Argo) exposing it on a hostname you name.

```bash
curl -fsSL https://raw.githubusercontent.com/chen3ohot/singbox-argo-installer/main/install.sh \
  | sudo bash -s -- --host hk1.11131311.xyz --token-file /tmp/cf-token
```

Flags: see `bash install.sh --help`.
