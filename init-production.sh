#!/usr/bin/env bash
# Ubuntu 22.04/24.04 LTS - update APT, install Docker, and configure baseline production host.
# Usage: sudo bash init-production.sh [--ssh-port PORT] [--skip-upgrade] [--skip-docker] [--skip-ufw]
# Safe to re-run (idempotent). Does not delete Docker data, disable SSH password
# authentication, change the SSH port, or reboot the server.
set -Eeuo pipefail
umask 027

SSH_PORT_OVERRIDE=""
SSH_PORT_SET=0
SKIP_UPGRADE=0
SKIP_DOCKER=0
SKIP_UFW=0
SCRIPT_MODULE="init-production"

usage() {
  cat <<'HELP'
Usage:
  sudo bash init-production.sh [options]

Options:
  --ssh-port PORT   Open an additional SSH TCP port in UFW and Fail2ban (e.g. 2222).
  --skip-upgrade    Run apt-get update only; skip apt-get upgrade.
  --skip-docker     Do not install/configure Docker.
  --skip-ufw        Do not change firewall rules or enable UFW.
  -h, --help        Show this message.

Performs APT update/upgrade, installs security/diagnostic tools, enables daily
Ubuntu security updates, configures Fail2ban and UFW, installs Docker from
Docker's official APT repo, adds the invoking sudo user to the docker group,
and configures Docker's rotating 'local' log driver when safe.

WARNING: Review on existing production servers. Docker-published ports can
bypass UFW; do not expose databases or private services with 'ports:'.
HELP
}

while (( $# > 0 )); do
  case "$1" in
    --ssh-port)
      (( $# >= 2 )) || { echo "Missing value for --ssh-port" >&2; exit 2; }
      SSH_PORT_SET=1
      SSH_PORT_OVERRIDE="$2"
      shift 2
      ;;
    --skip-upgrade) SKIP_UPGRADE=1; shift ;;
    --skip-docker) SKIP_DOCKER=1; shift ;;
    --skip-ufw) SKIP_UFW=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 2 ;;
  esac
done

timestamp() { date '+%Y-%m-%dT%H:%M:%S%z'; }
log()  { printf '\n[%s] [INFO] [%s] %s\n' "$(timestamp)" "$SCRIPT_MODULE" "$*"; }
warn() { printf '\n[%s] [WARN] [%s] %s\n' "$(timestamp)" "$SCRIPT_MODULE" "$*" >&2; }
fail() { printf '\n[%s] [ERROR] [%s] %s\n' "$(timestamp)" "$SCRIPT_MODULE" "$*" >&2; exit 1; }

if (( SSH_PORT_SET == 1 )); then
  # Match 1-5 significant digits after optional leading zeros to prevent 64-bit integer overflow.
  [[ "$SSH_PORT_OVERRIDE" =~ ^0*([1-9][0-9]{0,4})$ ]] || fail "Invalid SSH port: $SSH_PORT_OVERRIDE"
  SSH_PORT_OVERRIDE="${BASH_REMATCH[1]}"
  (( SSH_PORT_OVERRIDE >= 1 && SSH_PORT_OVERRIDE <= 65535 )) || fail "SSH port must be 1-65535."
fi

[[ "$EUID" -eq 0 ]] || fail "Run as root: sudo bash $0"
[[ "$(cat /proc/1/comm 2>/dev/null || true)" == "systemd" ]] || fail "Requires an Ubuntu VPS booted with systemd."
[[ -f /etc/os-release ]] || fail "Missing /etc/os-release"
# shellcheck source=/dev/null
. /etc/os-release
[[ "${ID:-}" == "ubuntu" ]] || fail "Only Ubuntu Server is supported."
case "${VERSION_ID:-}" in
  22.04|24.04) ;;
  *) fail "Tested only on Ubuntu 22.04 and 24.04 LTS; got ${VERSION_ID:-unknown}." ;;
esac

export DEBIAN_FRONTEND=noninteractive
LOG_FILE="${VPS_SETUP_LOG_FILE:-/var/log/vps-production-setup.log}"
install -d -m 0755 "$(dirname "$LOG_FILE")"
touch "$LOG_FILE"
chmod 0600 "$LOG_FILE"
exec > >(tee -a "$LOG_FILE") 2>&1
on_err() {
  local code="$1" line="$2"
  printf '\n[%s] [ERROR] [%s] Failed at line %s (exit %s). Inspect %s\n' \
    "$(timestamp)" "$SCRIPT_MODULE" "$line" "$code" "$LOG_FILE" >&2
}
trap 'on_err "$?" "$LINENO"' ERR

# apt-get waits for ordinary dpkg locks; never delete lock files or kill apt processes.
apt_run() { apt-get -o DPkg::Lock::Timeout=300 "$@"; }

is_installed() {
  local status
  status="$(dpkg-query -W -f='${db:Status-Abbrev}' "$1" 2>/dev/null || true)"
  [[ "$status" == ii* ]]
}

install_missing() {
  local name
  local -a missing=()
  for name in "$@"; do
    if ! is_installed "$name"; then
      missing+=("$name")
    fi
  done
  if (( ${#missing[@]} )); then
    log "Installing: ${missing[*]}"
    apt_run install -y --no-install-recommends "${missing[@]}"
  else
    log "Packages already installed."
  fi
}

# Create a file only when its contents differ, preserving a timestamped backup.
# Returns 0 if changed; 1 if unchanged.
put_config() {
  local src="$1" dest="$2" mode="${3:-0644}"
  install -d -m 0755 "$(dirname "$dest")"
  if [[ -e "$dest" ]] && cmp -s "$src" "$dest"; then
    return 1
  fi
  if [[ -e "$dest" ]]; then
    cp -a "$dest" "${dest}.bak.$(date '+%Y%m%d%H%M%S')"
  fi
  install -o root -g root -m "$mode" "$src" "$dest"
  log "Updated: $dest"
  return 0
}

log "Start: Host=$(hostname); OS=${PRETTY_NAME}; arch=$(dpkg --print-architecture)"

log "[1/5] Updating APT package lists (waits up to 300s for dpkg locks)."
apt_run update

if (( SKIP_UPGRADE == 0 )); then
  log "[1/5] Upgrading installed APT packages (non-interactive, preserving existing configs)."
  apt_run upgrade -y \
    -o Dpkg::Options::="--force-confdef" \
    -o Dpkg::Options::="--force-confold"
else
  warn "APT upgrade skipped at your request."
fi

log "[2/5] Installing base security and operational tools."
install_missing \
  openssh-server ca-certificates curl gnupg ufw \
  unattended-upgrades fail2ban python3-systemd apparmor \
  git jq unzip htop iotop ncdu dnsutils iproute2 tmux restic

systemctl enable --now ssh >/dev/null
systemctl enable --now apparmor >/dev/null || warn "AppArmor unit could not be enabled; inspect systemctl status apparmor."

log "[3/5] Configuring daily Ubuntu security updates (no automatic reboot)."
auto_config="$(mktemp)"
cat > "$auto_config" <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
Unattended-Upgrade::Automatic-Reboot "false";
EOF
put_config "$auto_config" /etc/apt/apt.conf.d/99-vps-production-updates 0644 || true
rm -f "$auto_config"
systemctl enable --now apt-daily.timer apt-daily-upgrade.timer >/dev/null || warn "Check apt timers manually."

log "[3/5] Detecting SSH listener ports."
declare -a SSH_PORTS=()
if [[ -x /usr/sbin/sshd ]]; then
  while IFS= read -r value; do
    [[ "$value" =~ ^[0-9]+$ ]] && SSH_PORTS+=("$value")
  done < <(/usr/sbin/sshd -T 2>/dev/null | awk '$1 == "port" {print $2}' | sort -u)
fi
# SSH_CONNECTION = "client_ip client_port server_ip server_port" (if preserved by sudo).
if [[ -n "${SSH_CONNECTION:-}" ]]; then
  read -r _ _ _ active_ssh_port <<< "$SSH_CONNECTION"
  if [[ "${active_ssh_port:-}" =~ ^[0-9]+$ ]]; then
    SSH_PORTS+=("$active_ssh_port")
  fi
fi
[[ -z "$SSH_PORT_OVERRIDE" ]] || SSH_PORTS+=("$SSH_PORT_OVERRIDE")
if (( ${#SSH_PORTS[@]} == 0 )); then
  warn "SSH listener could not be detected; defaulting to port 22. Use --ssh-port if custom."
  SSH_PORTS=(22)
fi
mapfile -t SSH_PORTS < <(printf '%s\n' "${SSH_PORTS[@]}" | sort -n -u)
log "SSH ports to protect/allow: ${SSH_PORTS[*]}"

log "[3/5] Configuring Fail2ban for SSH."
ssh_port_list="$(IFS=,; echo "${SSH_PORTS[*]}")"
f2b_config="$(mktemp)"
cat > "$f2b_config" <<EOF
[sshd]
enabled = true
backend = systemd
port = $ssh_port_list
maxretry = 5
findtime = 10m
bantime = 1h
EOF
if put_config "$f2b_config" /etc/fail2ban/jail.d/99-vps-production.local 0644; then
  rm -f "$f2b_config"
  if fail2ban-client -t; then
    systemctl enable --now fail2ban >/dev/null
    systemctl restart fail2ban
  else
    # Roll back this config instead of leaving a broken jail in place.
    backup="$(find /etc/fail2ban/jail.d -maxdepth 1 -name '99-vps-production.local.bak.*' -printf '%f\n' | sort | tail -n 1)"
    if [[ -n "$backup" ]]; then
      cp -a "/etc/fail2ban/jail.d/$backup" /etc/fail2ban/jail.d/99-vps-production.local
    else
      rm -f /etc/fail2ban/jail.d/99-vps-production.local
    fi
    fail "Fail2ban validation failed; config rolled back."
  fi
else
  rm -f "$f2b_config"
  systemctl enable --now fail2ban >/dev/null
fi

if (( SKIP_UFW == 0 )); then
  log "[3/5] Configuring UFW (allow SSH first, then HTTP/HTTPS)."
  for port in "${SSH_PORTS[@]}"; do
    ufw allow "${port}/tcp" comment 'Production SSH' >/dev/null
  done
  ufw allow 80/tcp comment 'HTTP' >/dev/null
  ufw allow 443/tcp comment 'HTTPS' >/dev/null
  ufw default deny incoming >/dev/null
  # Keep outbound access allowed without altering an existing outbound policy.
  if [[ "$(ufw status | sed -n '1p')" != "Status: active" ]]; then
    ufw --force enable
  else
    log "UFW already active; keeping existing outbound policy."
  fi
  ufw status verbose
else
  warn "UFW setup skipped at your request."
fi

setup_docker_repo() {
  local codename="${UBUNTU_CODENAME:-${VERSION_CODENAME:-}}"
  local docker_sources
  [[ -n "$codename" ]] || fail "Cannot determine Ubuntu codename from /etc/os-release."
  log "Setting up official Docker APT repository."
  install -m 0755 -d /etc/apt/keyrings
  curl --retry 3 --fail --silent --show-error --location \
    https://download.docker.com/linux/ubuntu/gpg \
    -o /etc/apt/keyrings/docker.asc
  chmod 0644 /etc/apt/keyrings/docker.asc
  # Match Docker's official DEB822 source format; keep 0644 so _apt can read it under umask 027.
  docker_sources="$(mktemp)"
  cat > "$docker_sources" <<EOF
Types: deb
URIs: https://download.docker.com/linux/ubuntu
Suites: $codename
Components: stable
Architectures: $(dpkg --print-architecture)
Signed-By: /etc/apt/keyrings/docker.asc
EOF
  put_config "$docker_sources" /etc/apt/sources.list.d/docker.sources 0644 || true
  rm -f "$docker_sources"
  apt_run update
}

add_sudo_user_to_docker_group() {
  local target_user="${SUDO_USER:-}"
  if [[ -z "$target_user" || "$target_user" == "root" ]]; then
    return
  fi
  if ! id "$target_user" >/dev/null 2>&1; then
    warn "SUDO_USER '$target_user' does not exist; skipping docker group membership."
    return
  fi
  local groups
  groups="$(id -nG "$target_user")"
  if [[ " $groups " == *" docker "* ]]; then
    log "User '$target_user' is already in the docker group."
  else
    usermod -aG docker "$target_user"
    log "Added user '$target_user' to the docker group."
    warn "User '$target_user' must re-login or run 'newgrp docker' to use Docker without sudo."
  fi
}

install_docker() {
  local p
  if ! is_installed docker-ce; then
    # Never uninstall/replace an existing container runtime automatically.
    for p in docker.io docker-compose docker-compose-v2 docker-doc docker-buildx podman-docker containerd runc; do
      if is_installed "$p"; then
        fail "Conflicting package '$p' is installed. Skipping Docker migration to avoid service/data disruption. Run with --skip-docker or migrate manually."
      fi
    done
    [[ ! -x "$(command -v docker || true)" ]] || fail "An existing non-APT Docker was found; refusing to overwrite it."
    setup_docker_repo
    log "Installing Docker Engine, Buildx and Compose."
    apt_run install -y --no-install-recommends \
      docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  else
    log "Official Docker Engine already present. Not upgrading the running daemon."
    if ! docker compose version >/dev/null 2>&1 || ! docker buildx version >/dev/null 2>&1; then
      warn "Compose or Buildx is missing. Install missing plugins during a maintenance window."
    fi
  fi
  systemctl enable --now docker >/dev/null
  add_sudo_user_to_docker_group
}

configure_docker_logging() {
  local dest=/etc/docker/daemon.json tmp running
  install -d -m 0755 /etc/docker
  if [[ -f "$dest" ]] && ! jq -e 'type == "object"' "$dest" >/dev/null; then
    fail "Docker daemon.json is invalid; refusing to modify it."
  fi
  if [[ -f "$dest" ]] && jq -e 'has("log-driver") or has("log-opts")' "$dest" >/dev/null; then
    log "Docker has an explicit logging configuration; preserving it."
    return
  fi
  if ! running="$(docker ps -q 2>/dev/null)"; then
    warn "Cannot inspect running containers; skipping Docker logging configuration."
    return
  fi
  if [[ -n "$running" ]]; then
    warn "Running containers detected. Skipping daemon.json change to avoid an unexpected restart."
    return
  fi
  tmp="$(mktemp)"
  if [[ -f "$dest" ]]; then
    jq '. + {"log-driver":"local"}' "$dest" > "$tmp"
  else
    printf '{\n  "log-driver": "local"\n}\n' > "$tmp"
  fi
  if ! dockerd --validate --config-file "$tmp" >/dev/null; then
    rm -f "$tmp"
    fail "Docker rejected the proposed logging config; current configuration unchanged."
  fi
  if put_config "$tmp" "$dest" 0644; then
    rm -f "$tmp"
    log "Restarting Docker: confirmed no running containers."
    if ! systemctl restart docker; then
      warn "Docker restart failed; restore backup daemon.json if present, inspect journalctl -u docker."
      fail "Could not restart Docker."
    fi
  else
    rm -f "$tmp"
  fi
}

if (( SKIP_DOCKER == 0 )); then
  log "[4/5] Installing and configuring Docker."
  install_docker
  configure_docker_logging
else
  warn "Docker setup skipped at your request."
fi

log "[5/5] FINAL VERIFICATION"
for service in ssh fail2ban docker; do
  if [[ "$service" == docker && "$SKIP_DOCKER" == 1 ]]; then continue; fi
  if systemctl is-active --quiet "$service"; then
    printf '[OK]   %s running\n' "$service"
  else
    printf '[WARN] %s not active\n' "$service"
  fi
done
if (( SKIP_UFW == 0 )); then
  ufw status | sed -n '1,8p'
fi
if (( SKIP_DOCKER == 0 )); then
  docker --version
  docker compose version || true
  docker buildx version || true
  docker info --format 'Docker logging driver: {{.LoggingDriver}}' || true
fi
printf '\n[NOTE] SSH authentication was not changed; configure SSH keys and test a SECOND session before disabling passwords.\n'
printf '[NOTE] Docker published ports may bypass UFW. Bind private ports to 127.0.0.1 or keep them on internal Docker networks.\n'
printf '[NOTE] Restic is installed but backups are NOT configured. Choose an off-site repository and test restores.\n'
printf '[NOTE] Set up TLS reverse proxy, monitoring and secrets per application; not auto-installed here.\n'
printf '[NOTE] No automatic reboot. Check pending restart: test -f /var/run/reboot-required && cat /var/run/reboot-required\n'
printf '[DONE] Log: %s\n' "$LOG_FILE"
