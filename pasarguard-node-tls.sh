#!/usr/bin/env bash
set -euo pipefail
umask 077

PANEL_DIR="/etc/pasarguard-node-tls"
PANEL_FILE="$PANEL_DIR/panel.json"

usage() {
  cat <<'USAGE'
Usage:
  sudo pasarguard-node-tls
  sudo bash pasarguard-node-tls.sh [--reconfigure]
  sudo bash pasarguard-node-tls.sh [--reconfigure] DOMAIN [EMAIL] [CONTAINER]
  sudo bash pasarguard-node-tls.sh --copy-only DOMAIN [CONTAINER]

Interactive one-command setup for PasarGuard Node WS/TLS:
  - Configures /etc/pasarguard-node-tls/panel.json if missing (or with --reconfigure)
  - Installs missing dependencies (certbot, openssl, util-linux, iproute2, nodejs)
  - Issues or renews a Let's Encrypt certificate via Certbot HTTP-01
  - Stages the certificate and key for the PasarGuard Node Docker container
  - Installs a Certbot deploy hook and enables certbot.timer
  - Creates a dedicated Xray core inbound and Host in PasarGuard and verifies WS/TLS

Copy-only mode stages the current certificate without changing the hook or panel.
USAGE
}

fail() {
  printf 'Error: %s\n' "$*" >&2
  exit 1
}

read_tty() {
  local prompt=$1
  local var_name=$2
  local silent=${3:-false}
  local input=""
  if [[ ! -t 0 && ! -r /dev/tty ]]; then
    fail "Interactive input required for: $prompt"
  fi
  if [[ "$silent" == true ]]; then
    if [[ -t 0 ]]; then
      read -r -s -p "$prompt" input || return 1
    else
      read -r -s -p "$prompt" input </dev/tty || return 1
    fi
    printf '\n' >&2
  else
    if [[ -t 0 ]]; then
      read -r -p "$prompt" input || return 1
    else
      read -r -p "$prompt" input </dev/tty || return 1
    fi
  fi
  printf -v "$var_name" '%s' "$input"
}

if [[ ${1:-} == --help || ${1:-} == -h ]]; then
  usage
  exit 0
fi

copy_only=false
reconfigure=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    --copy-only)
      copy_only=true
      shift
      ;;
    --reconfigure)
      reconfigure=true
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    --)
      shift
      break
      ;;
    -*)
      fail "Unknown option: $1"
      ;;
    *)
      break
      ;;
  esac
done

[[ $EUID == 0 ]] || fail 'Run this script with sudo.'

interactive=false
domain=""
email=""
container=""

if "$copy_only"; then
  [[ $# == 1 || $# == 2 ]] || { usage >&2; exit 2; }
  domain=$1
  container=${2:-node}
else
  [[ $# -le 3 ]] || { usage >&2; exit 2; }
  if [[ $# == 0 ]]; then
    interactive=true
  else
    domain=${1:-}
    email=${2:-}
    container=${3:-}
  fi
fi

command -v docker >/dev/null || fail 'Install Docker and PasarGuard Node on this server first.'

# Install dependencies early in normal mode so node is available for panel.json setup.
if ! "$copy_only"; then
  packages=()
  if ! command -v certbot >/dev/null && [[ ! -x /snap/bin/certbot ]]; then packages+=(certbot); fi
  if ! command -v openssl >/dev/null; then packages+=(openssl); fi
  if ! command -v flock >/dev/null; then packages+=(util-linux); fi
  if ! command -v ss >/dev/null || ! command -v ip >/dev/null; then packages+=(iproute2); fi
  if ! command -v node >/dev/null; then packages+=(nodejs); fi
  if (( ${#packages[@]} )); then
    command -v apt-get >/dev/null || fail 'Install the missing dependencies on the node first.'
    printf 'Installing dependencies: %s\n' "${packages[*]}"
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y "${packages[@]}"
  fi
fi

for cmd in openssl flock; do
  command -v "$cmd" >/dev/null || fail "Install $cmd first."
done

validate_domain() {
  local d=${1,,}
  local label='[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?'
  [[ $d =~ ^($label\.)+[a-z][a-z0-9-]{0,61}[a-z0-9]$ && ${#d} -le 240 ]]
}

configure_panel_json() {
  local need_config=false
  if "$reconfigure" || [[ ! -f $PANEL_FILE ]]; then
    need_config=true
  elif "$interactive"; then
    local existing_url existing_node_id keep_choice
    existing_url=$(node -e '
      const fs = require("fs");
      try {
        const c = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
        console.log(c.url || "");
      } catch (_) {}
    ' "$PANEL_FILE" 2>/dev/null || true)
    existing_node_id=$(node -e '
      const fs = require("fs");
      try {
        const c = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
        if (c.node_id !== undefined) console.log(c.node_id);
      } catch (_) {}
    ' "$PANEL_FILE" 2>/dev/null || true)
    if [[ -n $existing_url ]]; then
      printf 'Found existing panel config: %s' "$existing_url"
      [[ -n $existing_node_id ]] && printf ' (node_id: %s)' "$existing_node_id"
      printf '\n'
      read_tty 'Use existing panel credentials? [Y/n]: ' keep_choice || fail 'Aborted.'
      if [[ ${keep_choice,,} == n || ${keep_choice,,} == no ]]; then
        need_config=true
      fi
    else
      need_config=true
    fi
  fi

  if ! "$need_config"; then
    return 0
  fi

  printf '\n--- PasarGuard Panel API Configuration ---\n'
  local raw_url normalized_url api_key node_id_input

  while true; do
    read_tty 'PasarGuard Panel URL (e.g. https://panel.example.com): ' raw_url || fail 'Panel URL is required.'
    raw_url=${raw_url// /}
    if [[ -z $raw_url ]]; then
      printf 'Panel URL cannot be empty.\n' >&2
      continue
    fi
    if [[ $raw_url != https://* && $raw_url != http://* ]]; then
      raw_url="https://$raw_url"
    fi
    normalized_url=$(node -e '
      try {
        const u = new URL(process.argv[1]);
        if (u.protocol !== "https:" || u.username || u.password) process.exit(1);
        console.log(u.origin);
      } catch (_) {
        process.exit(1);
      }
    ' "$raw_url" 2>/dev/null || true)
    if [[ -n $normalized_url ]]; then
      if [[ $normalized_url != "$raw_url" && "${normalized_url}/" != "$raw_url" ]]; then
        printf 'Normalized Panel URL to: %s\n' "$normalized_url"
      fi
      break
    fi
    printf 'Invalid URL. Enter an HTTPS origin such as https://panel.example.com.\n' >&2
  done

  while true; do
    read_tty 'PasarGuard API key (input hidden): ' api_key true || fail 'API key is required.'
    if [[ -n $api_key && ! $api_key =~ [[:space:]] ]]; then
      break
    fi
    printf 'API key must be non-empty and contain no spaces.\n' >&2
  done

  while true; do
    read_tty 'Optional Node ID (press Enter to auto-detect): ' node_id_input || fail 'Aborted.'
    node_id_input=${node_id_input// /}
    if [[ -z $node_id_input || $node_id_input =~ ^[1-9][0-9]*$ ]]; then
      break
    fi
    printf 'Node ID must be a positive integer or empty.\n' >&2
  done

  install -d -m 0700 -o root -g root "$PANEL_DIR"
  local tmp_json
  tmp_json=$(mktemp "$PANEL_DIR/.panel.json.XXXXXXXX")
  chmod 0600 "$tmp_json"
  chown root:root "$tmp_json"
  node -e '
    const fs = require("fs");
    const [file, url, apiKey, nodeId] = process.argv.slice(1);
    const data = { url, api_key: apiKey };
    if (nodeId) data.node_id = Number(nodeId);
    fs.writeFileSync(file, JSON.stringify(data, null, 2) + "\n", { mode: 0o600 });
  ' "$tmp_json" "$normalized_url" "$api_key" "$node_id_input"
  mv -fT -- "$tmp_json" "$PANEL_FILE"
  chmod 0600 "$PANEL_FILE"
  chown root:root "$PANEL_FILE"
  printf 'Saved panel configuration to %s (mode 0600).\n\n' "$PANEL_FILE"
}

if ! "$copy_only"; then
  configure_panel_json

  if [[ -z $domain ]]; then
    while true; do
      read_tty 'PasarGuard node hostname (e.g. node.example.com): ' domain || fail 'A hostname is required.'
      domain=${domain// /}
      domain=${domain,,}
      if validate_domain "$domain"; then
        break
      fi
      printf 'Use a fully qualified DNS hostname, such as node.example.com.\n' >&2
    done
  else
    domain=${domain,,}
    validate_domain "$domain" || fail 'Use a fully qualified DNS hostname, such as node.example.com.'
  fi

  if "$interactive"; then
    read_tty "Let's Encrypt email (optional, press Enter to skip): " email || fail 'Aborted.'
    email=${email// /}
  fi
else
  domain=${domain,,}
  validate_domain "$domain" || fail 'Use a fully qualified DNS hostname, such as node.example.com.'
fi

if [[ -z $container ]]; then
  mapfile -t containers < <(docker container ls --all --filter 'volume=/var/lib/pg-node' --format '{{.Names}}') ||
    fail 'Could not list Docker containers.'
  if (( ${#containers[@]} == 0 )); then
    fail 'No container with the PasarGuard Node data mount (/var/lib/pg-node) was found.'
  elif (( ${#containers[@]} == 1 )); then
    container=${containers[0]}
    if ! "$copy_only"; then
      printf 'Detected PasarGuard Node container: %s\n' "$container"
    fi
  else
    if "$interactive"; then
      printf '\nMultiple PasarGuard Node containers found:\n'
      for i in "${!containers[@]}"; do
        printf '  %d) %s\n' "$((i + 1))" "${containers[$i]}"
      done
      while true; do
        read_tty "Select container [1-${#containers[@]}]: " selection || fail 'Aborted.'
        if [[ $selection =~ ^[0-9]+$ ]] && (( selection >= 1 && selection <= ${#containers[@]} )); then
          container=${containers[$((selection - 1))]}
          break
        fi
        printf 'Invalid selection.\n' >&2
      done
    else
      fail "Multiple node containers match (${containers[*]}). Pass CONTAINER as the 3rd argument."
    fi
  fi
fi

[[ $container =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]] || fail 'Invalid Docker container name.'

mount_format='{{range .Mounts}}{{if eq .Destination "/var/lib/pg-node"}}{{.Source}}{{end}}{{end}}'
host_mount=$(docker inspect --type container --format "$mount_format" "$container") ||
  fail "Docker container '$container' could not be inspected."
[[ $host_mount == /* && -d $host_mount ]] ||
  fail "Container '$container' has no local mount at /var/lib/pg-node."

if "$interactive" && ! "$copy_only"; then
  printf '\n--- Setup Summary ---\n'
  printf 'Hostname:   %s\n' "$domain"
  printf 'Email:      %s\n' "${email:-none (email-free ACME)}"
  printf 'Container:  %s\n' "$container"
  printf 'Panel file: %s\n\n' "$PANEL_FILE"
  read_tty 'Proceed with setup? [Y/n]: ' confirm || fail 'Aborted.'
  if [[ ${confirm,,} == n || ${confirm,,} == no ]]; then
    printf 'Cancelled.\n'
    exit 0
  fi
fi

cert_name="pasarguard-$domain"
source_dir="/etc/letsencrypt/live/$cert_name"
relative_dir="ws-tls/$domain"
node_dir="/var/lib/pg-node/$relative_dir"
host_dir="$host_mount/$relative_dir"

provision_panel() {
  local helper_dir
  helper_dir=$(cd -- "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")" && pwd -P)
  [[ -f $helper_dir/pasarguard-node-panel.js ]] ||
    fail 'Keep pasarguard-node-panel.js beside this script.'
  node "$helper_dir/pasarguard-node-panel.js" "$1" "$domain" "$node_dir"
}

# Certbot invokes deploy hooks synchronously. Take the copy lock after Certbot returns.
if ! "$copy_only"; then
  provision_panel check
  certbot_cmd=$(command -v certbot || true)
  if [[ -z $certbot_cmd && -x /snap/bin/certbot ]]; then certbot_cmd=/snap/bin/certbot; fi
  [[ -n $certbot_cmd ]] || fail 'Certbot could not be located.'
  if [[ -f /etc/letsencrypt/renewal/$cert_name.conf ]]; then
    "$certbot_cmd" renew --non-interactive --cert-name "$cert_name"
  else
    listeners=$(ss -H -ltn 'sport = :80')
    [[ -z $listeners ]] || fail 'TCP port 80 is already in use. Standalone HTTP-01 needs a free listener.'
    contact=(--register-unsafely-without-email)
    if [[ -n $email ]]; then contact=(--email "$email"); fi
    "$certbot_cmd" certonly --standalone --preferred-challenges http --non-interactive \
      --agree-tos "${contact[@]}" --cert-name "$cert_name" --domain "$domain"
  fi
fi

[[ -r $source_dir/fullchain.pem && -r $source_dir/privkey.pem ]] ||
  fail "Certbot certificate or key missing in $source_dir. Run issuance first."

install -d -m 0700 -- "$host_dir"
exec 9>"$host_dir/.deploy.lock"
flock 9

stage=$(mktemp -d "$host_dir/.stage.XXXXXXXX")
trap 'rm -f -- "$stage/fullchain.pem" "$stage/privkey.pem"; rmdir -- "$stage"' EXIT
install -m 0644 -- "$source_dir/fullchain.pem" "$stage/fullchain.pem"
install -m 0600 -- "$source_dir/privkey.pem" "$stage/privkey.pem"

openssl verify -purpose sslserver -verify_hostname "$domain" \
  -untrusted "$stage/fullchain.pem" "$stage/fullchain.pem" >/dev/null ||
  fail 'The certificate chain or hostname failed validation.'
cert_public=$(openssl x509 -in "$stage/fullchain.pem" -pubkey -noout)
key_public=$(openssl pkey -in "$stage/privkey.pem" -pubout)
[[ $cert_public == "$key_public" ]] || fail 'The certificate and private key do not match.'

mv -fT -- "$stage/fullchain.pem" "$host_dir/fullchain.pem"
mv -fT -- "$stage/privkey.pem" "$host_dir/privkey.pem"
running=$(docker inspect --type container --format '{{.State.Running}}' "$container")
if [[ $running == true ]]; then
  docker exec "$container" test -r "$node_dir/fullchain.pem" ||
    fail 'The node container cannot read the staged full chain.'
  docker exec "$container" test -r "$node_dir/privkey.pem" ||
    fail 'The node container cannot read the staged private key.'
else
  printf 'Certificate staged. Container %s is stopped; readability will depend on its runtime user.\n' "$container"
fi

install_renewal_hook() (
  local hook_dir=/etc/letsencrypt/renewal-hooks/deploy
  local hook_id hook_stage hook_path script_real
  script_real=$(readlink -f -- "${BASH_SOURCE[0]}")
  hook_id=$(printf '%s\n' "$domain" "$container" | openssl dgst -sha256 -r)
  hook_path="$hook_dir/80-pasarguard-${hook_id%% *}"
  install -d -m 0755 -- "$hook_dir"
  hook_stage=$(mktemp -d "$hook_dir/.stage.XXXXXXXX")
  trap 'rm -f -- "$hook_stage/deploy"; rmdir -- "$hook_stage"' EXIT
  {
    printf '#!/bin/bash\n'
    printf '[[ ${RENEWED_LINEAGE:-} == %q ]] || exit 0\n' "$source_dir"
    printf 'set -- --copy-only %q %q\n' "$domain" "$container"
    cat -- "$script_real"
  } > "$hook_stage/deploy"
  chmod 0755 "$hook_stage/deploy"
  mv -fT -- "$hook_stage/deploy" "$hook_path"
  printf 'Installed Certbot deploy hook: %s\n' "$hook_path"
)

if ! "$copy_only"; then
  install_renewal_hook
  if command -v systemctl >/dev/null && systemctl cat certbot.timer >/dev/null 2>&1; then
    systemctl enable --now certbot.timer
  fi
  provision_panel apply
fi

printf '\nCertificate file: %s/fullchain.pem\n' "$node_dir"
printf 'Key file:         %s/privkey.pem\n' "$node_dir"
