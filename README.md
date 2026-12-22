# PasarGuard Node WS/TLS Setup

Automated Let's Encrypt WS/TLS setup for an Ubuntu server running Docker and an existing PasarGuard Node registered in PasarGuard Panel (v5.6.0+).

## Prerequisites

- Ubuntu server with Docker and a running PasarGuard Node container (`/var/lib/pg-node` mount)
- A DNS record (DNS-only / not proxied) pointing directly to this server's public IP
- Public TCP port `80` free for Let's Encrypt HTTP-01 challenge
- A PasarGuard API key with read access to **nodes**, **cores**, and **Hosts**, plus permission to **update the node** and **create cores and Hosts**
- Firewall open for the chosen WS/TLS port (auto-selected from `8443–8499`)

## One-Command Install & Setup

Replace `YOUR_USERNAME/pasarguard-node-tls` in `install.sh` and the command below with your GitHub repository:

```bash
curl -fsSL https://raw.githubusercontent.com/YOUR_USERNAME/pasarguard-node-tls/main/install.sh | sudo bash
```

You can also override the repository or branch without editing `install.sh`:

```bash
curl -fsSL https://raw.githubusercontent.com/YOUR_USERNAME/pasarguard-node-tls/main/install.sh \
  | sudo REPO_URL="https://github.com/YOUR_USERNAME/pasarguard-node-tls.git" REPO_BRANCH="main" bash
```

### What the Installer Does Automatically

1. Installs `git` if missing and clones/updates the repo to `/opt/pasarguard-node-tls`.
2. Creates the global command `/usr/local/bin/pasarguard-node-tls`.
3. Installs missing dependencies (`certbot`, `openssl`, `util-linux`, `iproute2`, `nodejs`).
4. Interactively prompts for everything required:
   - **PasarGuard Panel URL** (e.g., `https://panel.example.com`)
   - **PasarGuard API key** (hidden input, saved root-owned mode `0600` in `/etc/pasarguard-node-tls/panel.json`)
   - **Optional Node ID** (only needed if multiple panel nodes share the same IP)
   - **Node hostname** (FQDN pointing to this server)
   - **Optional Let's Encrypt email** (leave blank for email-free registration)
   - **Docker container** (auto-detected, or selectable from a numbered menu if multiple exist)
5. Issues or renews the certificate, stages it inside `/var/lib/pg-node/ws-tls/<domain>/`, installs the Certbot renewal deploy hook, enables `certbot.timer`, clones the node's Xray core into a dedicated WS/TLS core + Host, and verifies the live TLS WebSocket connection.

## Re-running After Installation

```bash
# Interactive mode (reuses saved panel.json unless you choose to change it)
sudo pasarguard-node-tls

# Force re-entering panel credentials
sudo pasarguard-node-tls --reconfigure

# Non-interactive mode (uses existing /etc/pasarguard-node-tls/panel.json)
sudo pasarguard-node-tls node.example.com admin@example.com node
```

## Notes

- The Certbot deploy hook refreshes the staged certificate copies automatically on renewal. An already-running Xray instance may require a reload to serve the renewed certificate.
- A Host appears in user subscriptions only for groups granted access to its inbound tag. Group membership is left unchanged.
- If startup or the TLS WebSocket verification fails, the script automatically attempts to restore the node's previous core assignment.
