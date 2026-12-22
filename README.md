# PasarGuard Node WS/TLS setup

Run this on an Ubuntu server with Docker and an existing PasarGuard Node registered in the panel. It was written for PasarGuard Panel v5.6.0. The hostname must resolve directly to addresses on this server, and public TCP port 80 must be free for Let's Encrypt HTTP-01. The script chooses an available WS/TLS port from 8443–8499. Allow that port through your server and provider firewall if needed.

## One-time API setup

In PasarGuard, create an API key with read access to nodes, cores, and Hosts, plus permission to update the node and create cores and Hosts. The script clones the node's current Xray core into a dedicated core and assigns only that node. The original core is preserved. A failed startup or TLS WebSocket check triggers an attempt to restore the previous assignment.

Keep the API credentials on the node. Create the configuration directory and an empty private file if needed:

```bash
sudo install -d -m 0700 /etc/pasarguard-node-tls
sudo touch /etc/pasarguard-node-tls/panel.json
sudo chmod 0600 /etc/pasarguard-node-tls/panel.json
sudoedit /etc/pasarguard-node-tls/panel.json
```

Enter JSON like this, replacing both placeholders:

```json
{
  "url": "https://panel.example.com",
  "api_key": "YOUR_PASARGUARD_API_KEY"
}
```

Use the HTTPS origin without `/dashboard`. If more than one panel entry uses the same IP, add its numeric `node_id`. Keep the file owned by root and mode 0600.

## Run

Download both script files into the same directory and run:

```bash
sudo bash pasarguard-node-tls.sh
```

Enter the hostname. The script installs missing dependencies, issues or renews the certificate, stages the certificate and key, creates the dedicated inbound and Host, then tests the TLS WebSocket on the node. A new ACME account uses email-free registration by default. To supply an email or specify a Docker container, use the optional arguments:

```bash
sudo bash pasarguard-node-tls.sh node.example.com admin@example.com node
```

The Certbot deploy hook refreshes the node's certificate copies. An already-running Xray instance may require a separate reload to present the renewed certificate. A Host appears in subscriptions only for groups with access to its inbound. The script leaves group membership unchanged.

A successful local TLS WebSocket check verifies the certificate and listener. Test public reachability and VLESS authentication from a client after giving its group access.
