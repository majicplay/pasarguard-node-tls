#!/usr/bin/env bash
set -euo pipefail
umask 077

usage() {
  cat <<'USAGE'
Usage:
  sudo bash pasarguard-node-tls.sh
  sudo bash pasarguard-node-tls.sh DOMAIN [EMAIL] [CONTAINER]
  sudo bash pasarguard-node-tls.sh --copy-only DOMAIN [CONTAINER]

Issues a Let's Encrypt certificate with Certbot HTTP-01 and stages it for
a PasarGuard Node container. With no arguments it prompts for the hostname.
The existing node is auto-detected when exactly one container matches.
For issuance, the DNS-only hostname must reach this server on TCP port 80.
Normal setup installs a Certbot deploy hook and configures the panel.
One-time panel credentials file: /etc/pasarguard-node-tls/panel.json
  {"url":"https://panel.example.com","api_key":"YOUR_KEY"}
Keep this file root-owned and mode 0600. Optional node_id disambiguates nodes.
Copy-only mode stages the current certificate without changing the hook.
USAGE
}

fail() {
  printf 'Error: %s\n' "$*" >&2
  exit 1
}

if [[ ${1:-} == --help || ${1:-} == -h ]]; then
  usage
  exit 0
fi

copy_only=false
if [[ ${1:-} == --copy-only ]]; then
  copy_only=true
  shift
fi

domain=${1:-}
[[ $EUID == 0 ]] || fail 'Run this script with sudo.'
if "$copy_only"; then
  [[ $# == 1 || $# == 2 ]] || { usage >&2; exit 2; }
  container=${2:-node}
else
  [[ $# -le 3 ]] || { usage >&2; exit 2; }
  if [[ $# == 0 ]]; then
    read -r -p 'PasarGuard node hostname: ' domain || fail 'A hostname is required.'
  fi
  email=${2:-}
  container=${3:-}
fi
domain=${domain,,}
label='[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?'
[[ $domain =~ ^($label\.)+[a-z][a-z0-9-]{0,61}[a-z0-9]$ && ${#domain} -le 240 ]] ||
  fail 'Use a fully qualified DNS hostname, such as node.example.com.'
command -v docker >/dev/null || fail 'Install Docker and PasarGuard Node on this server first.'
if [[ -z $container ]]; then
  container=$(docker container ls --all --filter 'volume=/var/lib/pg-node' --format '{{.Names}}') ||
    fail 'Could not list Docker containers.'
  [[ -n $container ]] || fail 'No container with the PasarGuard Node data mount was found.'
  [[ $container != *$'\n'* ]] ||
    fail "Multiple node containers match. Use: $0 $domain '' CONTAINER"
fi
[[ $container =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]] || fail 'Invalid Docker container name.'

mount_format='{{range .Mounts}}{{if eq .Destination "/var/lib/pg-node"}}{{.Source}}{{end}}{{end}}'
host_mount=$(docker inspect --type container --format "$mount_format" "$container") ||
  fail "Docker container '$container' could not be inspected."
[[ $host_mount == /* && -d $host_mount ]] ||
  fail "Container '$container' has no local mount at /var/lib/pg-node."


cert_name="pasarguard-$domain"
source_dir="/etc/letsencrypt/live/$cert_name"
relative_dir="ws-tls/$domain"
node_dir="/var/lib/pg-node/$relative_dir"
host_dir="$host_mount/$relative_dir"

provision_panel() {
  local helper_dir
  helper_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
  [[ -f $helper_dir/pasarguard-node-panel.js ]] ||
    fail 'Keep pasarguard-node-panel.js beside this script.'
  node "$helper_dir/pasarguard-node-panel.js" "$1" "$domain" "$node_dir"
}

# Certbot invokes deploy hooks synchronously. Take the copy lock after Certbot returns.
if ! "$copy_only"; then
  packages=()
  if ! command -v certbot >/dev/null && [[ ! -x /snap/bin/certbot ]]; then packages+=(certbot); fi
  if ! command -v openssl >/dev/null; then packages+=(openssl); fi
  if ! command -v flock >/dev/null; then packages+=(util-linux); fi
  if ! command -v ss >/dev/null || ! command -v ip >/dev/null; then packages+=(iproute2); fi
  if ! command -v node >/dev/null; then packages+=(nodejs); fi
  if (( ${#packages[@]} )); then
    command -v apt-get >/dev/null || fail 'Install the missing dependencies on the node first.'
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y "${packages[@]}"
  fi
fi

for command in openssl flock; do
  command -v "$command" >/dev/null || fail "Install $command first."
done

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
  local hook_id hook_stage hook_path
  hook_id=$(printf '%s\n' "$domain" "$container" | openssl dgst -sha256 -r)
  hook_path="$hook_dir/80-pasarguard-${hook_id%% *}"
  install -d -m 0755 -- "$hook_dir"
  hook_stage=$(mktemp -d "$hook_dir/.stage.XXXXXXXX")
  trap 'rm -f -- "$hook_stage/deploy"; rmdir -- "$hook_stage"' EXIT
  {
    printf '#!/bin/bash\n'
    printf '[[ ${RENEWED_LINEAGE:-} == %q ]] || exit 0\n' "$source_dir"
    printf 'set -- --copy-only %q %q\n' "$domain" "$container"
    cat -- "${BASH_SOURCE[0]}"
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
