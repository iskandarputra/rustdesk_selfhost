# Self-Hosted RustDesk Server — Complete Guide

> Your own remote desktop server. Free. Private. Runs on the PC you already own.
> No subscriptions. No third-party relay. Your screen pixels never touch anyone else's server.

---

## What this is

[RustDesk](https://rustdesk.com/) is an open-source remote desktop app — like TeamViewer or AnyDesk, but you run the server yourself. This guide sets up that server on a Linux home PC using Docker.

The setup wizard supports **two network modes** you choose at install time:

| Mode | Access from | Ports open to internet | Extra requirement |
|---|---|---|---|
| **Public IP + Cloudflare DDNS** | Anywhere | Yes (21115–21117) | Domain + Cloudflare account |
| **Tailscale** | Tailscale network only | None | Tailscale account (free) |

Built and tested on **Time Internet Malaysia** with a **Huawei HG8145X6** router. Works on any residential ISP that gives you a real public IP (for public mode) or any ISP at all (for Tailscale mode).

**Total cost: RM 0.** RustDesk, Docker, Cloudflare DNS, and Tailscale are all free.

---

## Choosing your network mode

Read this before running setup.

### Public IP mode

Your server is reachable from the open internet. Anyone with the correct key and password can connect from any device on any network — no VPN, no extra app.

The trade-off: five ports stay open on your public IP permanently. Bots will find them. The Ed25519 key is a strong barrier at the protocol level, but there is nothing blocking the network layer before that handshake.

**Choose this if:** you want to connect from devices you don't control (a colleague's PC, a family member's phone) or from networks where you can't install extra software.

Requires: a domain name, a Cloudflare account (free), and a router that supports port forwarding.

### Tailscale mode

Your server is only reachable through your private Tailscale network (WireGuard-based VPN). Zero ports open on your home router. Your public IP never appears in DNS. Bots scanning the internet find nothing.

The trade-off: every device that needs to connect must have Tailscale installed and joined to your tailnet.

**Choose this if:** you are connecting only your own devices (your phone, your work laptop) and you are willing to install Tailscale on each of them. This is the more secure option.

Requires: a Tailscale account (free, sign in with Google or GitHub). The wizard installs Tailscale for you.

---

## What you need

### For Public IP mode

| Requirement | Notes |
|---|---|
| Linux PC (Ubuntu/Debian) | The machine to access remotely — keep it on |
| A domain name | Any registrar. You need DNS control, not a web host. |
| Cloudflare account (free) | For DNS management and DDNS. Free tier is enough. |
| Public IP from your ISP | See below — Time Internet gives this free on request |
| Router with port forwarding | Most home routers support this |

### For Tailscale mode

| Requirement | Notes |
|---|---|
| Linux PC (Ubuntu/Debian) | The machine to access remotely — keep it on |
| Tailscale account (free) | Sign up at tailscale.com with Google or GitHub |

No domain name. No Cloudflare. No port forwarding. The wizard installs Tailscale automatically.

---

## Before you start — public IP (skip if using Tailscale)

This is the step most guides skip. **Without a real public IP, port forwarding cannot work.**

Malaysian residential ISPs (including Time Internet) sometimes put customers behind Carrier-Grade NAT (CGNAT) — a shared IP pool at the ISP level. If you're CGNATed, your router's WAN IP is a private address (`10.x.x.x` or `100.64.x.x`) and the internet cannot reach you directly.

**Check if you're behind CGNAT:**

```bash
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

### Public IP mode — full picture

```mermaid
graph TD
    Internet([🌍 Internet])
    CF[Cloudflare DNS\nrdhost.yourdomain.com\nA record → YOUR_PUBLIC_IP]
    Router[Home Router\nHuawei HG8145X6 / any router\nport forwarding active]
    PC[Your Linux PC\nLAN IP: 192.168.1.x]
    hbbs[Docker: hbbs\nports 21115 21116 TCP+UDP\nbound to 0.0.0.0]
    hbbr[Docker: hbbr\nport 21117\nbound to 0.0.0.0]
    DDNS[cf-ddns.sh\nsystemd timer\nevery 5 min]

    Internet -->|DNS query| CF
    CF -->|returns YOUR_PUBLIC_IP| Internet
    Internet -->|TCP/UDP| Router
    Router -->|port-forward| PC
    PC --> hbbs
    PC --> hbbr
    DDNS -->|keeps A record current| CF
```

### Tailscale mode — full picture

```mermaid
graph TD
    Phone[📱 Your Phone\nTailscale installed]
    TS[Tailscale Network\nWireGuard encrypted tunnel]
    PC[Your Linux PC\nTailscale IP: 100.x.x.x]
    hbbs[Docker: hbbs\nports bound to 100.x.x.x only]
    hbbr[Docker: hbbr\nports bound to 100.x.x.x only]

    Phone -->|WireGuard tunnel| TS
    TS -->|private tunnel| PC
    PC --> hbbs
    PC --> hbbr
```

No public ports. No DNS exposure. No router configuration. The Docker containers bind exclusively to your Tailscale IP (`100.x.x.x`) — traffic arriving on your public IP cannot reach them.

### What happens when you connect (public IP mode)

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

Your home IP changes occasionally — residential plans don't give you a static address. The `cf-ddns.sh` script runs every 5 minutes and updates the Cloudflare DNS record whenever your IP changes. Without this, clients would try to reach a stale IP and fail silently.

---

## Why Cloudflare Proxy won't help here

*(Public IP mode only — irrelevant for Tailscale mode)*

The orange cloud in Cloudflare DNS looks like protection. For RustDesk, turn it off.

Cloudflare's proxy only handles HTTP and HTTPS. RustDesk speaks raw TCP and UDP on ports 21115–21117. Proxied traffic gets silently dropped — your clients time out with no useful error.

| Cloudflare mode | Works for RustDesk? | Cost |
|---|---|---|
| DNS-only (grey cloud ☁️) | ✅ Yes — this is what to use | Free |
| Proxy (orange cloud 🟠) | ❌ No — HTTP only | Free but broken |
| Spectrum (TCP/UDP proxy) | ✅ Yes | Enterprise only — very expensive |
| Tunnel (cloudflared) | ❌ No — UDP not supported | Free but broken |

Use DNS-only. The trade-off: your home IP is visible in DNS. Anyone who runs `dig rdhost.yourdomain.com` sees it. This is unavoidable with the public IP setup. The [security section](#security) explains how to handle it.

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

**The one everyone misses: `21116/UDP`.** Without it, hole-punching never works and every session routes through the relay. The connection works but feels like 1–2 fps even on a fast connection.

In **Tailscale mode**, you never open these ports on your router — they bind to the Tailscale interface only (`100.x.x.x`). The UDP hole-punch still happens, but within the WireGuard tunnel.

---

## Project files

```
rustdesk_selfhost/
├── rustdesk_selfhost.sh  ← the only script you need
├── cf-ddns.sh            ← DDNS updater (public mode only, exits immediately in Tailscale mode)
├── docker-compose.yml    ← defines hbbs and hbbr containers
├── .env                  ← your config + secrets (never commit this)
├── .env.example          ← template showing all supported variables
├── .gitignore            ← keeps .env, data/, and runtime files out of git
├── LICENSE               ← MIT license
├── systemd/
│   ├── cf-ddns.timer            ← fires cf-ddns.service every 5 min (public mode)
│   └── rustdesk-reconcile.timer ← fires reconcile every 5 min (Tailscale mode)
├── backups/              ← created by `backup` (gitignored — holds the private key)
└── data/                 ← created automatically on first start
    ├── id_ed25519        ← server private key — chmod 600, never share this
    ├── id_ed25519.pub    ← server public key — paste into every client
    └── *.db              ← hbbs/hbbr state databases
```

### Environment variables

| Variable | Mode | Purpose |
|---|---|---|
| `NETWORK_MODE` | both | `public` or `tailscale` — set by wizard |
| `RUSTDESK_RELAY_HOST` | both | hostname/IP clients connect to (DNS record or Tailscale hostname) |
| `BIND_ADDR` | tailscale | Docker port bind address — set to `100.x.x.x`, empty means `0.0.0.0` |
| `CF_API_TOKEN` | public | Cloudflare API token for DNS updates |
| `CF_ZONE_NAME` | public | root domain (e.g. `yourdomain.com`) |
| `CF_RECORD_NAME` | public | full subdomain (e.g. `rustdesk.yourdomain.com`) |

`data/` is the only folder that matters long-term. Back it up. Losing `id_ed25519` means every connected client needs to be reconfigured with a new key.

---

## Setup

### Step 1 — Run the setup wizard

```bash
./rustdesk_selfhost.sh setup
```

The wizard always begins by asking which network mode you want. The current mode (if already configured) is shown as the default — press Enter to keep it, or type a different number to switch.

```
  How should clients connect to this server?
    1  Public IP + Cloudflare DDNS  (accessible from the internet)
    2  Tailscale                    (private VPN — no port forwarding needed)
  Choice [1]:
```

---

### Path A — Public IP + Cloudflare DDNS

After choosing option 1, the wizard will ask for (in order):

1. **Your domain** (e.g. `yourdomain.com`) — the root domain managed by Cloudflare
2. **Your record hostname** (e.g. `rustdesk.yourdomain.com`) — the full subdomain for this server
3. **Your Cloudflare API token** — typed invisibly, saved to `.env` at `chmod 600`

Then it automatically:
- Creates the DNS A record pointing your subdomain at your current public IP
- Installs a systemd timer that re-checks your IP every 5 minutes
- Starts hbbs and hbbr containers (ports bound to `0.0.0.0`)
- Generates your Ed25519 keypair and prints the public key

If any of these are already configured, it skips those steps silently.

#### Getting the Cloudflare API token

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

### Step 2 (public mode only) — Port forwarding on your router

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
nc -zv rustdesk.yourdomain.com 21115   # expect: succeeded
nc -zv rustdesk.yourdomain.com 21116   # expect: succeeded
nc -zv rustdesk.yourdomain.com 21117   # expect: succeeded
```

---

### Path B — Tailscale

After choosing option 2, the wizard:

1. **Installs Tailscale** if not already installed (`curl -fsSL https://tailscale.com/install.sh | sudo sh`)
2. **Authenticates** — if not yet connected, prints a login URL, opens a browser auth page, and waits. Sign in with Google or GitHub to join your tailnet.
3. **Auto-detects your Tailscale hostname** (e.g. `myhostname.tail12345.ts.net`) and pre-fills it. Press Enter to accept or type a different hostname/IP.
4. **Locks Docker ports** to your Tailscale IP (`100.x.x.x`) — ports bind exclusively to the WireGuard interface, invisible to the public internet.
5. Starts hbbs and hbbr containers
6. Generates your Ed25519 keypair

No domain name. No Cloudflare. No router configuration. No DDNS timer.

**Verify the ports are Tailscale-only:**
```bash
ss -tlnp | grep '2111'
# Every port should show 100.x.x.x:2111x — not 0.0.0.0
```

---

### Step 3 — Check everything is healthy

```bash
./rustdesk_selfhost.sh status
```

**Public IP mode expected output:**
```
Status

  ✓  hbbs
  ✓  hbbr
  ✓  DDNS timer
  ✓  DNS  rustdesk.yourdomain.com → YOUR_PUBLIC_IP
  ✓  Key  xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx=
```

**Tailscale mode expected output:**
```
Status

  ✓  hbbs
  ✓  hbbr
  ✓  Tailscale  myhostname.tail12345.ts.net
  ✓  Key  xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx=
```

All checks green means you're ready to configure clients.

---

## Configuring RustDesk clients

Every device needs the ID server address and your server's public key. The relay server field stays blank — hbbs broadcasts the relay address automatically.

**Public IP mode:**

| Field | Value |
|---|---|
| ID Server | `rustdesk.yourdomain.com` |
| Relay Server | *(leave blank)* |
| Key | *(your Ed25519 public key — run `./rustdesk_selfhost.sh key`)* |

**Tailscale mode:**

| Field | Value |
|---|---|
| ID Server | `myhostname.tail12345.ts.net` (your Tailscale hostname) |
| Relay Server | *(leave blank)* |
| Key | *(your Ed25519 public key — run `./rustdesk_selfhost.sh key`)* |

> For Tailscale mode: Tailscale must be installed and connected on the client device before RustDesk can reach the server.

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

## Switching modes

You can switch between public IP and Tailscale at any time by re-running setup:

```bash
./rustdesk_selfhost.sh setup
```

The wizard remembers your current mode and shows it as the default. Switching rewrites `.env` and restarts containers with the new port binding. Client configuration (ID Server address) needs to be updated on every device after switching.

---

## Day-to-day operations

The server restarts automatically on reboot (`restart: unless-stopped` in Docker Compose). You shouldn't need to touch anything after initial setup.

| Task | Command |
|---|---|
| Smart default — setup / start / status | `./rustdesk_selfhost.sh` |
| First-time setup / change mode | `./rustdesk_selfhost.sh setup` |
| Start | `./rustdesk_selfhost.sh up` |
| Stop | `./rustdesk_selfhost.sh down` |
| Restart | `./rustdesk_selfhost.sh restart` |
| Update to latest version | `./rustdesk_selfhost.sh update` |
| Health check | `./rustdesk_selfhost.sh status` |
| Print server public key | `./rustdesk_selfhost.sh key` |
| Back up keypair + database | `./rustdesk_selfhost.sh backup` |
| Restore from a backup | `./rustdesk_selfhost.sh restore [file]` |
| Self-heal (refresh DNS / rebind Tailscale IP) | `./rustdesk_selfhost.sh reconcile` |
| Live logs — hbbs | `./rustdesk_selfhost.sh logs hbbs` |
| Live logs — hbbr | `./rustdesk_selfhost.sh logs hbbr` |
| Live logs — DDNS (public mode only) | `./rustdesk_selfhost.sh logs ddns` |
| Wipe keypair + data | `./rustdesk_selfhost.sh nuke` ⚠️ |

### Backups

`backup` writes a `chmod 600` tarball of the keypair and database to `./backups/` (gitignored — it contains the private key, so keep a copy off the machine). `restore` defaults to the newest backup if you don't name a file:

```bash
./rustdesk_selfhost.sh backup
./rustdesk_selfhost.sh restore                       # newest backup
./rustdesk_selfhost.sh restore backups/rustdesk-backup-20260621-020000.tar.gz
```

Restoring the keypair means clients keep working without reconfiguration — the alternative (losing `id_ed25519`) forces a new key on every device.

### Self-recovery

The server restarts on reboot via `restart: unless-stopped`, and both containers now run a `healthcheck` (`status` reports `healthy` rather than just "running", catching a wedged process).

In **Tailscale mode**, a `rustdesk-reconcile.timer` runs every 5 minutes: if the Tailscale IP ever changes it rewrites `BIND_ADDR` and rebinds the containers, and it restarts them if they're down. The one case it *can't* auto-fix is Tailscale node-key expiry (~180 days) — disable key expiry for this node in the Tailscale admin console to avoid a surprise re-login. In **public mode**, the existing `cf-ddns.timer` already covers IP changes.

---

## How the DDNS updater works

*(Public IP mode only. In Tailscale mode, `cf-ddns.sh` exits immediately — no API calls, no DNS updates needed.)*

```mermaid
flowchart TD
    A[systemd timer fires\nevery 5 minutes] --> B[cf-ddns.sh runs]
    B --> C{NETWORK_MODE=tailscale?}
    C -->|yes| Z[Exit 0 — nothing to do]
    C -->|no| D{Check cached IP}
    D -->|IP unchanged| E[Exit — no API call]
    D -->|IP changed or no cache| F[curl api.ipify.org]
    F --> G{Valid IPv4?}
    G -->|no| H[Exit with error]
    G -->|yes| I[Call Cloudflare API]
    I --> J{Record exists?}
    J -->|no| K[Create A record]
    J -->|yes| L{IP matches?}
    L -->|yes| M[No-op]
    L -->|no| N[Update A record]
    K --> O[Write IP to cache]
    N --> O
```

The cache file (`.cf-ddns-last-ip`) keeps this efficient. If your IP hasn't changed — which is most of the time — the script exits in milliseconds without hitting the API.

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

`data/id_ed25519` is the server's identity. If it leaks, someone can impersonate your server. Never share it, never commit it, never upload it anywhere. The script keeps it `chmod 600` (owner-only) automatically on every `up`/`restart`/`update`/`restore`, so other local users on the host can't read it — the container would otherwise create it world-readable.

### Public IP mode — your home IP is visible

DNS-only mode means anyone can `dig rustdesk.yourdomain.com` and see your home IP. Bots scan residential IP ranges and will find your open ports within hours. This is normal. Your defences are the Ed25519 key (no key = no handshake) and the password (no password = no session).

Use a non-obvious subdomain. Avoid `remote.`, `rdp.`, `desktop.` — these are the first subdomains automated scanners try.

### Tailscale mode — network-level isolation

In Tailscale mode, Docker binds to your Tailscale IP (`100.x.x.x`) only. Verify at any time:

```bash
ss -tlnp | grep '2111'
# Every port should show 100.x.x.x — not 0.0.0.0
```

No public ports means no attack surface at the network layer. The only way in is through your Tailscale account — protect it with 2FA on the Google or GitHub account linked to Tailscale.

### The `.env` file

Your credentials live in `.env`. It is `chmod 600` (only you can read it) and gitignored. The Cloudflare API token (public mode) is scoped to only edit DNS records on your domain — even if it leaks, an attacker cannot access any other part of your Cloudflare account.

### Rotating the keypair

If you ever suspect the private key was compromised:

```bash
./rustdesk_selfhost.sh nuke    # deletes keypair and all data
./rustdesk_selfhost.sh up      # generates a fresh keypair
./rustdesk_selfhost.sh key     # print new public key
```

Reconfigure every client with the new key.

---

## Troubleshooting

### Green dot, but "failed to connect via relay server"

**Root cause:** `docker-compose.yml` uses `-r hbbr:21117` instead of `-r RUSTDESK_RELAY_HOST:21117`.

The container name `hbbr` only resolves inside the Docker network. External clients can't look it up. This repo sets it correctly via `${RUSTDESK_RELAY_HOST}` in `docker-compose.yml`. If you see this error, verify your `.env` has `RUSTDESK_RELAY_HOST` set to your public hostname or Tailscale hostname.

Works on home WiFi but not from mobile data? Same cause — WiFi connections go direct via LAN and don't touch the relay.

### Red dot — can't reach ID server at all

```mermaid
flowchart TD
    A[Red dot] --> B{Containers running?}
    B -->|No| C[./rustdesk_selfhost.sh up]
    B -->|Yes| M{Which mode?}
    M -->|Tailscale| T{Tailscale connected\non this device?}
    T -->|No| U[tailscale up\nor install Tailscale]
    T -->|Yes| V{Correct Tailscale\nhostname in client?}
    V -->|No| W[./rustdesk_selfhost.sh key\ncheck ID Server address]
    M -->|Public IP| D{DNS resolves correctly?}
    D -->|No| E[./rustdesk_selfhost.sh setup\ncheck Cloudflare token]
    D -->|Yes| F{nc to port 21116\nfrom outside works?}
    F -->|No| G{Router WAN IP\nmatches curl ipify.org?}
    G -->|No| H[CGNAT — call your ISP\nrequest a public IP]
    G -->|Yes| I[Check IPv4 Port Mapping\nin router admin]
    F -->|Yes| J[Wrong server address or key\nin RustDesk client settings]
```

### Ports still showing 0.0.0.0 after switching to Tailscale

Re-run setup and choose option 2. Setup always refreshes `.env` with the current Tailscale IP and restarts containers:

```bash
./rustdesk_selfhost.sh setup   # choose 2, press Enter to keep hostname
ss -tlnp | grep '2111'         # verify 100.x.x.x
```

### Key mismatch error

The key in the client doesn't match `data/id_ed25519.pub`. Re-paste it:

```bash
./rustdesk_selfhost.sh key
```

### Slow, laggy video (1–2 fps on fast connection)

`21116/UDP` is blocked. Every session is falling back to the relay instead of P2P.

```bash
# Public mode — test from outside your network
nmap -sU -p 21116 rustdesk.yourdomain.com
# Should say: open
# If: filtered — the router UDP rule is missing or wrong
```

In Tailscale mode, UDP hole-punching works through the WireGuard tunnel — no extra router rules needed.

### IP changed and clients can't connect (public mode)

Wait up to 5 minutes for the DDNS timer, or force an immediate update:

```bash
sudo systemctl start cf-ddns.service
./rustdesk_selfhost.sh status   # confirm DNS matches current IP
```

---

## Glossary

**hbbs** — RustDesk's ID/rendezvous server. Clients register here when they go online. When you initiate a connection, hbbs is what finds the other device and introduces you.

**hbbr** — RustDesk's relay server. Used when two clients can't connect directly due to strict NAT. Encrypted traffic passes through here as a fallback.

**NAT hole-punching** — A technique where two devices behind separate NATs simultaneously send packets to a server, tricking both NATs into keeping a return path open. When it works, the two devices communicate directly without any relay. Requires UDP/21116 on both ends.

**DDNS** — Dynamic DNS. Automatically updates a DNS record when your IP address changes. Without it, clients would cache a stale IP and fail to connect after your ISP issues a new one. Only used in public IP mode.

**DNS-only / grey cloud** — Cloudflare mode where the DNS record simply returns your IP address, with no traffic proxying. Required for RustDesk because Cloudflare's proxy doesn't support raw TCP/UDP.

**CGNAT** — Carrier-Grade NAT. Your ISP puts multiple customers behind a single public IP using NAT at the ISP level. Your router gets a private WAN IP (`10.x` or `100.64.x`). Port forwarding is physically impossible — you need to request a real public IP from your ISP. Not an issue with Tailscale mode.

**Ed25519 keypair** — The cryptographic identity of your server. The public key (`id_ed25519.pub`) is shared with clients so they can verify they're connecting to your server and not an impostor. The private key (`id_ed25519`) must stay secret.

**Tailscale** — A VPN service built on WireGuard. Creates a private mesh network between your devices. In Tailscale mode, RustDesk traffic travels inside the encrypted tunnel and the server's ports are invisible to the public internet.

**BIND_ADDR** — The IP address Docker binds the RustDesk ports to. Empty (default `0.0.0.0`) means all interfaces. Set to `100.x.x.x` in Tailscale mode to restrict access to the Tailscale interface only.

**WireGuard** — The VPN protocol Tailscale uses underneath. Modern, fast, and minimal — roughly 4,000 lines of code versus OpenVPN's 100,000. Widely audited and considered the current gold standard for VPN security.

---

## License

MIT License — see [LICENSE](LICENSE) for full text.

© 2026 Iskandar Putra

---

*Tested on Ubuntu 26.04 + Huawei HG8145X6-10.*
