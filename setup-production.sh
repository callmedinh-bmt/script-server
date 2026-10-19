#!/usr/bin/env bash
# Ubuntu 22.04/24.04 LTS - baseline production host for Docker deployments.
# Usage: sudo bash setup-vps-production.sh [--ssh-port PORT] [--skip-docker] [--skip-ufw]
# This script is safe to re-run. It does not delete Docker data, disable SSH password
# authentication, change the SSH port, or reboot the server.
set -Eeuo pipefail
umask 027

SSH_PORT_OVERRIDE=""
SKIP_DOCKER=0
SKIP_UFW=0

usage() {
  cat <<'HELP'
Usage:
  sudo bash setup-vps-production.sh [options]

Options:
  --ssh-port PORT   Open an additional SSH TCP port in UFW (e.g. 2222).
  --skip-docker     Do not install/configure Docker.
  --skip-ufw        Do not change firewall rules or enable UFW.
  -h, --help        Show this message.

Installs security/diagnostic tools, enables daily Ubuntu security updates,
sets up Fail2ban for SSH, installs Docker from Docker's official APT repo,
and uses Docker's rotating 'local' log driver when safe.

WARNING: Review on existing production servers. Docker-published ports can
bypass UFW; do not expose databases or private services with 'ports:'.
HELP
}

while (( $# > 0 )); do
  case "$1" in
    --ssh-port)
      (( $# >= 2 )) || { echo "Missing value for --ssh-port" >&2; exit 2; }
      SSH_PORT_OVERRIDE="$2"
      shift 2
      ;;
    --skip-docker) SKIP_DOCKER=1; shift ;;
    --skip-ufw) SKIP_UFW=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 2 ;;
  esac
done

log()  { printf '\n[%s] [INFO] %s\n' "$(date '+%F %T')" "$*"; }
warn() { printf '\n[%s] [WARN] %s\n' "$(date '+%F %T')" "$*" >&2; }
fail() { printf '\n[%s] [ERROR] %s\n' "$(date '+%F %T')" "$*" >&2; exit 1; }

[[ "$EUID" -eq 0 ]] || fail "Run as root: sudo bash $0"
[[ "$(cat /proc/1/comm)" == "systemd" ]] || fail "Requires an Ubuntu VPS booted with systemd."
[[ -f /etc/os-release ]] || fail "Missing /etc/os-release"
# shellcheck source=/dev/null
. /etc/os-release
[[ "${ID:-}" == "ubuntu" ]] || fail "Only Ubuntu Server is supported."
case "${VERSION_ID:-}" in
  22.04|24.04) ;;
  *) fail "Tested only on Ubuntu 22.04 and 24.04 LTS; got ${VERSION_ID:-unknown}." ;;
esac

if [[ -n "$SSH_PORT_OVERRIDE" ]]; then
  [[ "$SSH_PORT_OVERRIDE" =~ ^[0-9]+$ ]] || fail "Invalid SSH port."
  (( 10#$SSH_PORT_OVERRIDE >= 1 && 10#$SSH_PORT_OVERRIDE <= 65535 )) || fail "SSH port must be 1-65535."
  SSH_PORT_OVERRIDE="$((10#$SSH_PORT_OVERRIDE))"
fi

export DEBIAN_FRONTEND=noninteractive
LOG_FILE="/var/log/vps-production-setup.log"
touch "$LOG_FILE"
chmod 0600 "$LOG_FILE"
exec > >(tee -a "$LOG_FILE") 2>&1
trap 'code=$?; echo "[ERROR] Failed at line $LINENO (exit $code). Inspect /var/log/vps-production-setup.log" >&2' ERR

# apt-get waits for ordinary dpkg locks; never delete lock files or kill apt processes.
apt_run() { apt-get -o DPkg::Lock::Timeout=300 "$@"; }

is_installed() { dpkg-query -W -f='${db:Status-Abbrev}' "$1" 2>/dev/null | grep -q '^ii'; }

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

log "Host: $(hostname); OS: ${PRETTY_NAME}; arch: $(dpkg --print-architecture)"
log "Checking APT repositories (waits up to 300s for dpkg locks)."
apt_run update

log "Installing base security and operational tools."
install_missing \
  openssh-server ca-certificates curl gnupg ufw \
  unattended-upgrades fail2ban python3-systemd apparmor \
  git jq unzip htop iotop ncdu dnsutils iproute2 tmux restic

systemctl enable --now ssh >/dev/null
systemctl enable --now apparmor >/dev/null || warn "AppArmor unit could not be enabled; inspect systemctl status apparmor."

log "Configuring daily Ubuntu security updates (no automatic reboot)."
auto_config="$(mktemp)"
cat > "$auto_config" <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
Unattended-Upgrade::Automatic-Reboot "false";
EOF
put_config "$auto_config" /etc/apt/apt.conf.d/99-vps-production-updates || true
rm -f "$auto_config"
systemctl enable --now apt-daily.timer apt-daily-upgrade.timer >/dev/null || warn "Check apt timers manually."

log "Detecting SSH listener ports."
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

log "Configuring Fail2ban for SSH."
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
if put_config "$f2b_config" /etc/fail2ban/jail.d/99-vps-production.local; then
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
  systemctl enable --now fail2ban >/dev/null
fi
rm -f "$f2b_config"

if (( SKIP_UFW == 0 )); then
  log "Configuring UFW (allow SSH first, then HTTP/HTTPS)."
  for port in "${SSH_PORTS[@]}"; do
    ufw allow "${port}/tcp" comment 'Production SSH' >/dev/null
  done
  ufw allow 80/tcp comment 'HTTP' >/dev/null
  ufw allow 443/tcp comment 'HTTPS' >/dev/null
  ufw default deny incoming >/dev/null
  # Explicitly keep outbound access allowed (needed for image pulls, DNS, APT).
  # Do not alter an existing outbound policy on a previously configured VPS.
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
  local codename="${UBUNTU_CODENAME:-${VERSION_CODENAME}}"
  log "Setting up official Docker APT repository."
  install -m 0755 -d /etc/apt/keyrings
  curl --retry 3 --fail --silent --show-error --location \
    https://download.docker.com/linux/ubuntu/gpg \
    -o /etc/apt/keyrings/docker.asc
  chmod 0644 /etc/apt/keyrings/docker.asc
  # Match Docker's official DEB822 source format.
  cat > /etc/apt/sources.list.d/docker.sources <<EOF
Types: deb
URIs: https://download.docker.com/linux/ubuntu
Suites: $codename
Components: stable
Architectures: $(dpkg --print-architecture)
Signed-By: /etc/apt/keyrings/docker.asc
EOF
  apt_run update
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
    # Avoid needless package upgrades/restarts of a live Docker installation.
    if ! docker compose version >/dev/null 2>&1 || ! docker buildx version >/dev/null 2>&1; then
      warn "Compose or Buildx is missing. Install missing plugins during a maintenance window."
    fi
  fi
  systemctl enable --now docker >/dev/null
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
    log "Restarting Docker: confirmed no running containers."
    if ! systemctl restart docker; then
      warn "Docker restart failed; restore backup daemon.json if present, inspect journalctl -u docker."
      fail "Could not restart Docker."
    fi
  fi
  rm -f "$tmp"
}

if (( SKIP_DOCKER == 0 )); then
  install_docker
  configure_docker_logging
else
  warn "Docker setup skipped at your request."
fi

log "FINAL VERIFICATION"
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
