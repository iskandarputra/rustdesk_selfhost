# Self-Hosted RustDesk Server — Complete Guide

> Your own remote desktop server. Free. Private. Runs on the PC you already own.
> No subscriptions. No third-party relay. Your screen pixels never touch anyone else's server.

---

## What this is

[RustDesk](https://rustdesk.com/) is an open-source remote desktop app — like TeamViewer or AnyDesk, but you run the server yourself. This guide sets up that server on a Linux home PC using Docker, with automatic DNS updates via Cloudflare so it works even when your ISP changes your IP.

Built and tested on **Time Internet Malaysia** with a **Huawei HG8145X6** router. Works on any Malaysian residential ISP that gives you a real public IP.

**Total cost: RM 0.** RustDesk, Docker, and Cloudflare DNS are all free.

---

## What you need

| Requirement | Notes |
|---|---|
| Linux PC (Ubuntu/Debian) | The machine you want to access remotely — keep it on |
| A domain name | Any registrar. You need DNS control, not a web host. |
| Cloudflare account (free) | For DNS management and DDNS. Free tier is enough. |
| Public IP from your ISP | See below — Time Internet gives this free on request |
| Router with port forwarding | Most home routers support this |

---

## Before you start — get a public IP

This is the step most guides skip. **Without a real public IP, port forwarding cannot work.**

Malaysian residential ISPs (including Time Internet) sometimes put customers behind Carrier-Grade NAT (CGNAT) — a shared IP pool at the ISP level. If you're CGNATed, your router's WAN IP is a private address (`10.x.x.x` or `100.64.x.x`) and the internet cannot reach you directly.

**Check if you're behind CGNAT:**

```bash
# Run this on your Linux PC
curl -s https://api.ipify.org
```

Compare that output with the WAN IP shown in your router admin (`http://192.168.1.1` → WAN section). If they match — you're fine. If they differ — you're behind CGNAT.

**Time Internet: request a public IP for free.**
Call or WhatsApp Time Internet support and ask to be given a dedicated public IP. This is a free service change for residential customers. Takes about 24 hours. You don't need to upgrade your plan.

Once confirmed, verify again:
```bash
curl -s https://api.ipify.org
# Should now match your router's WAN IP exactly
```

---

## How it works

Understanding the architecture saves hours of troubleshooting later.

### The two programs RustDesk runs

```mermaid
graph LR
    A[hbbs\nID / Rendezvous Server\nports 21115 21116] --> B[hbbr\nRelay Server\nport 21117]
    style A fill:#4A90D9,color:#fff
    style B fill:#E67E22,color:#fff
```

**hbbs** is the matchmaker. Every RustDesk client registers with it when it goes online. When your phone wants to connect to your PC, it asks hbbs: "where is device 123456789?" — hbbs introduces them.

**hbbr** is the relay. After hbbs introduces two devices, they attempt a direct connection (hole-punching). If that works, traffic flows phone ↔ PC without touching hbbr. If your ISP's NAT is too strict, hbbr steps in and forwards the packets.

### The full picture

```mermaid
graph TD
    Internet([🌍 Internet])
    CF[Cloudflare DNS\nrdhost.yourdomain.com\nA record → YOUR_PUBLIC_IP]
    Router[Home Router\nHuawei HG8145X6 / any router\nport forwarding active]
    PC[Your Linux PC\nLAN IP: 192.168.1.x]
    hbbs[Docker: hbbs\nports 21115 21116 TCP+UDP]
    hbbr[Docker: hbbr\nport 21117]
    DDNS[cf-ddns.sh\nsystemd timer\nevery 5 min]

    Internet -->|DNS query| CF
    CF -->|returns YOUR_PUBLIC_IP| Internet
    Internet -->|TCP/UDP| Router
    Router -->|port-forward| PC
    PC --> hbbs
    PC --> hbbr
    DDNS -->|keeps A record current| CF
```

### What happens when you connect from your phone

```mermaid
sequenceDiagram
    participant Phone as 📱 Phone (mobile data)
    participant DNS as 🌐 Cloudflare DNS
    participant Router as 🏠 Home Router
    participant hbbs as 🟦 hbbs (port 21116)
    participant hbbr as 🟧 hbbr (port 21117)
    participant PC as 💻 Your PC

    Phone->>DNS: Where is rdhost.yourdomain.com?
    DNS-->>Phone: YOUR_PUBLIC_IP

    Phone->>Router: Connect to YOUR_PUBLIC_IP:21116
    Router->>hbbs: (port-forwarded)
    hbbs-->>Phone: Registered. Your PC is online.

    Phone->>Router: Try direct connection to PC
    Note over Phone,PC: Hole-punch via UDP/21116

    alt Hole-punch succeeds
        Phone->>PC: Direct stream — fast
        PC-->>Phone: Direct stream — fast
    else Hole-punch fails
        Phone->>hbbr: Relay stream
        hbbr->>PC: Forwarded stream
        PC-->>hbbr: Return stream
        hbbr-->>Phone: Return stream
    end
```

Your home IP changes occasionally — Time Internet residential plans don't give you a static address. The `cf-ddns.sh` script runs every 5 minutes and updates the Cloudflare DNS record whenever your IP changes. Without this, clients would try to reach a stale IP and fail silently.

---

## Why Cloudflare Proxy won't help here

The orange cloud in Cloudflare DNS looks like protection. For RustDesk, turn it off.

Cloudflare's proxy only handles HTTP and HTTPS. RustDesk speaks raw TCP and UDP on ports 21115–21117. Proxied traffic gets silently dropped — your clients time out with no useful error.

| Cloudflare mode | Works for RustDesk? | Cost |
|---|---|---|
| DNS-only (grey cloud ☁️) | ✅ Yes — this is what to use | Free |
| Proxy (orange cloud 🟠) | ❌ No — HTTP only | Free but broken |
| Spectrum (TCP/UDP proxy) | ✅ Yes | Enterprise only — very expensive |
| Tunnel (cloudflared) | ❌ No — UDP not supported | Free but broken |

Use DNS-only. The trade-off: your home IP is visible in DNS. Anyone who runs `dig rdhost.yourdomain.com` sees it. This is unavoidable on a free setup. The [security section](#security) explains how to handle it.

---

## Understanding the ports

| Port | Protocol | Service | Purpose | Required? |
|------|----------|---------|---------|-----------|
| 21114 | TCP | hbbs | Web admin console | No |
| 21115 | TCP | hbbs | NAT type detection | **Yes** |
| 21116 | TCP | hbbs | Client registration and signalling | **Yes** |
| 21116 | **UDP** | hbbs | Hole-punch coordination | **Yes** |
| 21117 | TCP | hbbr | Relay — fallback when P2P fails | **Yes** |
| 21118 | TCP | hbbs | Web client (browser RustDesk) | No |
| 21119 | TCP | hbbr | Web client relay | No |

**The one everyone misses: `21116/UDP`.** Without it, hole-punching never works and every session routes through the relay. The connection works but feels like 1–2 fps even on a fast connection. If you add one rule and one rule only — add this one.

---

## Project files

```
rustdesk_selfhost/
├── rustdesk_selfhost.sh  ← the only script you need
├── cf-ddns.sh            ← DDNS updater, runs every 5 min via systemd
├── docker-compose.yml    ← defines hbbs and hbbr containers
├── .env                  ← your Cloudflare API token (secret, never commit this)
├── .env.example          ← template showing what .env needs
├── .gitignore            ← keeps .env, data/, and runtime files out of git
├── LICENSE               ← MIT license
├── systemd/
│   └── cf-ddns.timer     ← fires cf-ddns.service every 5 minutes
│                            (cf-ddns.service is generated at setup — not stored)
└── data/                 ← created automatically on first start
    ├── id_ed25519        ← server private key — never share this
    ├── id_ed25519.pub    ← server public key — paste into every client
    └── *.db              ← hbbs/hbbr state databases
```

`data/` is the only folder that matters long-term. Back it up. Losing `id_ed25519` means every connected client needs to be reconfigured with a new key.

---

## Setup

### Step 1 — Run the setup wizard

```bash
./rustdesk_selfhost.sh setup
```

This one command handles everything:

1. Installs Docker if missing (`docker.io`, `docker-compose-v2`, `jq`, `curl`)
2. Prompts for your Cloudflare API token — typed invisibly, saved to `.env` at `chmod 600`
3. Creates the DNS A record pointing your subdomain at your current public IP
4. Installs a systemd timer that re-checks your IP every 5 minutes
5. Starts hbbs and hbbr containers
6. Generates your Ed25519 keypair and prints the public key

If Docker is already installed, or the token is already saved, it skips those steps silently.

---

#### Getting the Cloudflare API token

The wizard will pause and ask for this. The token lets `cf-ddns.sh` update your DNS record automatically.

> **Common mistake.** Cloudflare has two token pages that look identical.
> - ❌ Dashboard → **Manage Account → API Tokens** — wrong page, missing the DNS template
> - ✅ **`https://dash.cloudflare.com/profile/api-tokens`** — always use this URL

Steps:
1. Open `https://dash.cloudflare.com/profile/api-tokens`
2. Click **Create Token**
3. Find the **"Edit zone DNS"** template → **Use template**
4. Under **Zone Resources**: `Include` → `Specific zone` → select your domain
5. Leave IP filtering and TTL blank
6. **Continue to summary** → **Create Token** → copy it immediately (shown once only)

Verify before pasting into the wizard:
```bash
curl -s "https://api.cloudflare.com/client/v4/user/tokens/verify" \
  -H "Authorization: Bearer YOUR_TOKEN_HERE"
# Expect: {"result":{"status":"active"},"success":true,...}
```

---

### Step 2 — Port forwarding on your router

This is the one step that can't be scripted. You need to log into your router and tell it to send incoming connections to your Linux PC.

**Find your PC's LAN IP first:**
```bash
ip route | grep default
# default via 192.168.1.1 dev eth0 proto dhcp src 192.168.1.x
#                                                          ↑ your PC's LAN IP
```

#### Huawei HG8145X6 (Time Internet)

The port forwarding option is not labelled "Port Forwarding." It's called **IPv4 Port Mapping** and it's buried in a submenu.

1. Open `http://192.168.100.1` (or your router's gateway IP)
2. Log in — credentials are on the sticker on the back of the router
3. In the sidebar: **Home Network → Forward Rules → IPv4 Port Mapping**
4. Click **Add** and create four rules:

| Rule name | Protocol | Internal host | Internal port | External port |
|---|---|---|---|---|
| `RustDesk-21115` | TCP | `192.168.1.x` | 21115 | 21115 |
| `RustDesk-21116-TCP` | TCP | `192.168.1.x` | 21116 | 21116 |
| `RustDesk-21116-UDP` | **UDP** | `192.168.1.x` | 21116 | 21116 |
| `RustDesk-21117` | TCP | `192.168.1.x` | 21117 | 21117 |

WAN Name: `2_INTERNET_R_VID_499` (the internet-facing WAN interface on Time Internet HG8145X6)

> The UDP rule is the one people always miss. Add it even if it feels redundant.

#### Other routers

The field names differ but the concept is the same. Look for **Port Forwarding**, **Virtual Server**, or **NAT Rules** in your router's admin panel. You need four entries — the table above applies to any router.

**Verify from outside your home network** (WiFi off on your phone, mobile data only):
```bash
nc -zv rdhost.yourdomain.com 21115   # expect: succeeded
nc -zv rdhost.yourdomain.com 21116   # expect: succeeded
nc -zv rdhost.yourdomain.com 21117   # expect: succeeded
```

---

### Step 3 — Start the server

`./rustdesk_selfhost.sh setup` starts the server automatically. If you ever need to start it manually:

```bash
./rustdesk_selfhost.sh up
```

On first run, Docker pulls the `rustdesk/rustdesk-server` image and hbbs generates a fresh Ed25519 keypair into `data/`. The public key is printed immediately.

**One critical thing in `docker-compose.yml`:** the `-r` flag tells hbbs what relay address to broadcast to clients. It must be your public hostname — not the Docker container name.

```yaml
# Wrong — "hbbr" only resolves inside Docker, not from the internet
command: hbbs -r hbbr:21117

# Correct — clients can resolve this from anywhere
command: hbbs -r rdhost.yourdomain.com:21117
```

Using the container name is the most common mistake in RustDesk guides. Symptoms: green dot (hbbs works) but "failed to connect via relay server" when connecting from mobile data or a different network.

---

### Step 4 — Check everything is healthy

```bash
./rustdesk_selfhost.sh status
```

Expected output:
```
Status

  ✓  hbbs
  ✓  hbbr
  ✓  DDNS timer
  ✓  DNS  rdhost.yourdomain.com → YOUR_PUBLIC_IP
  ✓  Key  xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx=
```

All five green means you're ready to configure clients.

---

## Configuring RustDesk clients

Every device needs three things: the ID server address, and your server's public key. The relay server field stays blank — hbbs broadcasts the relay address automatically.

| Field | Value |
|---|---|
| ID Server | `rdhost.yourdomain.com` |
| Relay Server | *(leave blank)* |
| Key | *(your Ed25519 public key — run `./rustdesk_selfhost.sh key`)* |

**Get the key anytime:**
```bash
./rustdesk_selfhost.sh key
```

### Desktop (Windows / macOS / Linux)

1. Open RustDesk → click **☰** top-right → **Network** → **ID/Relay Server**
2. Fill in ID Server and Key → **OK**
3. The main screen dot turns **green** within seconds

### Android

1. Open RustDesk → tap **☰** top-left → **Settings** → **Network** → **ID/Relay Server**
2. Fill in ID Server and Key → **OK**

### iOS (iPhone / iPad)

1. Open RustDesk → **☰** top-left → **Settings** → **ID/Relay Server**
2. Fill in ID Server and Key → **OK**

> iOS can only *control* other devices. Apple's App Store rules prevent screen capture APIs, so iPhone/iPad cannot be controlled remotely. Use Android if you need that direction.

---

## Day-to-day operations

The server restarts automatically on reboot (`restart: unless-stopped` in Docker Compose). You shouldn't need to touch anything after initial setup.

| Task | Command |
|---|---|
| Smart default — setup / start / status | `./rustdesk_selfhost.sh` |
| First-time setup | `./rustdesk_selfhost.sh setup` |
| Start | `./rustdesk_selfhost.sh up` |
| Stop | `./rustdesk_selfhost.sh down` |
| Restart | `./rustdesk_selfhost.sh restart` |
| Update to latest version | `./rustdesk_selfhost.sh update` |
| Health check | `./rustdesk_selfhost.sh status` |
| Print server public key | `./rustdesk_selfhost.sh key` |
| Live logs — hbbs | `./rustdesk_selfhost.sh logs hbbs` |
| Live logs — hbbr | `./rustdesk_selfhost.sh logs hbbr` |
| Live logs — DDNS | `./rustdesk_selfhost.sh logs ddns` |
| Wipe keypair + data | `./rustdesk_selfhost.sh nuke` ⚠️ |

---

## How the DDNS updater works

```mermaid
flowchart TD
    A[systemd timer fires\nevery 5 minutes] --> B[cf-ddns.sh runs]
    B --> C{Check cached IP}
    C -->|IP unchanged| D[Exit — no API call]
    C -->|IP changed or no cache| E[curl api.ipify.org]
    E --> F{Valid IPv4?}
    F -->|no| G[Exit with error]
    F -->|yes| H[Call Cloudflare API]
    H --> I{Record exists?}
    I -->|no| J[Create A record]
    I -->|yes| K{IP matches?}
    K -->|yes| L[No-op]
    K -->|no| M[Update A record]
    J --> N[Write IP to cache]
    M --> N
```

The cache file (`.cf-ddns-last-ip`) is what keeps this efficient. If your IP hasn't changed — which is most of the time — the script exits in milliseconds without hitting the API. You stay well within Cloudflare's free tier limits.

```bash
systemctl list-timers cf-ddns.timer    # when does it next fire?
systemctl status cf-ddns.service       # result of the last run
journalctl -u cf-ddns.service -n 50   # last 50 log lines
sudo systemctl start cf-ddns.service  # force a run right now
```

---

## Security

### Set a permanent password in RustDesk

Without a password, anyone who knows your RustDesk ID and server key can attempt a connection. A strong password stops them.

`RustDesk → ☰ → Security → Permanent password → set a strong password`

### Keep the server updated

```bash
./rustdesk_selfhost.sh update
```

Run this monthly or when a RustDesk security advisory is published.

### Protect the private key

`data/id_ed25519` is the server's identity. If it leaks, someone can impersonate your server. Never share it, never commit it, never upload it anywhere.

### The `.env` file

Your Cloudflare API token lives in `.env`. It's `chmod 600` (only you can read it) and gitignored. The token is scoped to only edit DNS records on your domain — even if it leaks, an attacker can't access any other part of your Cloudflare account.

### Your home IP is public

DNS-only mode means anyone can `dig rdhost.yourdomain.com` and see your home IP. Bots scan residential IP ranges and will find your open ports within hours. This is normal. Your defences are the Ed25519 key (no key = no handshake) and the password (no password = no session).

Use a non-obvious subdomain. Avoid `remote.`, `rdp.`, `desktop.` — these are the first subdomains automated scanners try when they enumerate a domain.

### Rotating the keypair

If you ever suspect the private key was compromised:

```bash
./rustdesk_selfhost.sh nuke    # deletes keypair and all data
./rustdesk_selfhost.sh up      # generates a fresh keypair
./rustdesk_selfhost.sh key     # print new public key
```

Reconfigure every client with the new key. Disruptive, but it completely cuts off anyone using the old key.

---

## Troubleshooting

### Green dot, but "failed to connect via relay server"

**Root cause:** `docker-compose.yml` uses `-r hbbr:21117` instead of `-r rdhost.yourdomain.com:21117`.

The container name `hbbr` only resolves inside the Docker network. External clients on the internet can't look it up. The fix:

```bash
# In docker-compose.yml, change:
command: hbbs -r hbbr:21117

# To:
command: hbbs -r rdhost.yourdomain.com:21117

# Then restart:
docker compose down && docker compose up -d
```

Works on home WiFi but not from mobile data? Same cause — WiFi connections go direct via LAN and don't touch the relay.

### Red dot — can't reach ID server at all

```mermaid
flowchart TD
    A[Red dot] --> B{Containers running?}
    B -->|No| C[./rustdesk_selfhost.sh up]
    B -->|Yes| D{DNS resolves correctly?}
    D -->|No| E[./rustdesk_selfhost.sh setup\ncheck Cloudflare token]
    D -->|Yes| F{nc to port 21116\nfrom outside works?}
    F -->|No| G{Router WAN IP\nmatches curl ipify.org?}
    G -->|No| H[CGNAT — call your ISP\nrequest a public IP]
    G -->|Yes| I[Check IPv4 Port Mapping\nin router admin]
    F -->|Yes| J[Wrong server address or key\nin RustDesk client settings]
```

### Key mismatch error

The key in the client doesn't match `data/id_ed25519.pub`. Re-paste it:

```bash
./rustdesk_selfhost.sh key
```

### Slow, laggy video (1–2 fps on fast connection)

`21116/UDP` is blocked. Every session is falling back to the relay instead of P2P.

```bash
# Test from outside your network
nmap -sU -p 21116 rdhost.yourdomain.com
# Should say: open
# If: filtered — the router UDP rule is missing or wrong
```

Fix: check the `RustDesk-21116-UDP` rule in your router's port mapping. Protocol must be **UDP**, not TCP.

### IP changed and clients can't connect

Wait up to 5 minutes for the DDNS timer, or force an immediate update:

```bash
sudo systemctl start cf-ddns.service
./rustdesk_selfhost.sh status   # confirm DNS matches current IP
```

---

## Optional — Tailscale for stronger security

The setup above works well. Its one honest weakness: five ports stay open to the public internet permanently. Bots find them quickly via IP scanners like Shodan. The Ed25519 key is a solid barrier, but it's the only barrier at the network level.

Cloudflare provides no protection here — with DNS-only mode, your home IP is fully exposed and all traffic bypasses Cloudflare entirely.

**Tailscale eliminates the open ports entirely.**

It creates an encrypted private network between your devices using WireGuard. Once set up, RustDesk traffic travels inside the WireGuard tunnel — nothing is reachable from the public internet.

### What changes

| | Open ports setup | Tailscale setup |
|---|---|---|
| Ports open on router | 5 | 0 |
| Home IP visible in DNS | Yes | No |
| Extra step to connect | None | Enable Tailscale VPN on phone |
| VPN needed | No | Yes — but set to always-on |
| Encryption layers | RustDesk | WireGuard + RustDesk |

### Install on Linux PC

```bash
curl -fsSL https://tailscale.com/install.sh | sh
sudo tailscale up
# Opens a URL — log in with Google or GitHub to create your tailnet
tailscale ip -4
# Returns: 100.x.y.z — save this address
```

### Install on iPhone

App Store → **Tailscale** → sign in with the **same account**.

Set to always-on: Tailscale → account icon → **Preferences** → enable **Stay connected**. Once on, it runs in the background silently. WireGuard uses almost no battery.

### Connect via RustDesk

On iPhone RustDesk:
1. **Settings → Network → ID/Relay Server** — clear everything
2. **Settings → Security** → enable **Direct IP access**
3. On the main screen, type the PC's Tailscale IP (`100.x.y.z`) → Connect
4. Enter the RustDesk password

Traffic: iPhone → WireGuard tunnel → PC directly. No relay. No public ports.

### Running both setups together

Keep your hbbs/hbbr running for devices that don't have Tailscale (a colleague's PC, a family member's phone). Use Tailscale IP for your own devices. They don't conflict.

If you want full lockdown — close the router port forwarding rules after Tailscale is confirmed working. Verify from mobile data that `nc -zv rdhost.yourdomain.com 21116` **fails** (expected), then verify Tailscale still connects.

**Protect your Tailscale account.** Once Tailscale is the security layer, your account is the only entry point. Enable 2FA on the Google/GitHub account linked to Tailscale.

---

## Glossary

**hbbs** — RustDesk's ID/rendezvous server. Clients register here when they go online. When you initiate a connection, hbbs is what finds the other device and introduces you.

**hbbr** — RustDesk's relay server. Used when two clients can't connect directly due to strict NAT. Encrypted traffic passes through here as a fallback.

**NAT hole-punching** — A technique where two devices behind separate NATs simultaneously send packets to a server, tricking both NATs into keeping a return path open. When it works, the two devices communicate directly without any relay. Requires UDP/21116 on both ends.

**DDNS** — Dynamic DNS. Automatically updates a DNS record when your IP address changes. Without it, clients would cache a stale IP and fail to connect after your ISP issues a new one.

**DNS-only / grey cloud** — Cloudflare mode where the DNS record simply returns your IP address, with no traffic proxying. Required for RustDesk because Cloudflare's proxy doesn't support raw TCP/UDP.

**CGNAT** — Carrier-Grade NAT. Your ISP puts multiple customers behind a single public IP using NAT at the ISP level. Your router gets a private WAN IP (`10.x` or `100.64.x`). Port forwarding is physically impossible — you need to request a real public IP from your ISP.

**Ed25519 keypair** — The cryptographic identity of your server. The public key (`id_ed25519.pub`) is shared with clients so they can verify they're connecting to your server and not an impostor. The private key (`id_ed25519`) must stay secret.

**WireGuard** — The VPN protocol Tailscale uses underneath. Modern, fast, and minimal — roughly 4,000 lines of code versus OpenVPN's 100,000. Widely audited and considered the current gold standard for VPN security.

---

---

## License

MIT License — see [LICENSE](LICENSE) for full text.

© 2026 Iskandar Putra

---

*Tested on Ubuntu 26.04 + Huawei HG8145X6-10.*
