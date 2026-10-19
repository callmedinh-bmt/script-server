
#!/usr/bin/env bash
# VPS Production Readiness Check - Ubuntu
# Run: sudo bash check-vps.sh
# Read-only: không thay đổi hệ thống

set -uo pipefail

PASS=0
WARN=0
FAIL=0

pass() {
  echo "[PASS] $1"
  ((PASS+=1))
}

warn() {
  echo "[WARN] $1"
  ((WARN+=1))
}

fail() {
  echo "[FAIL] $1"
  ((FAIL+=1))
}

section() {
  echo
  echo "========== $1 =========="
}

if [[ $EUID -ne 0 ]]; then
  echo "Vui lòng chạy bằng sudo."
  exit 1
fi

# 1. SYSTEM
section "SYSTEM"

source /etc/os-release
echo "OS: $PRETTY_NAME"
echo "Kernel: $(uname -r)"
echo "CPU: $(nproc) cores"
echo "Uptime: $(uptime -p)"

if [[ "$ID" == "ubuntu" ]]; then
  pass "Ubuntu detected"
else
  warn "Script được thiết kế cho Ubuntu"
fi

# 2. RESOURCES
section "RESOURCES"

total_ram=$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)
available_ram=$(awk '/MemAvailable/ {print int($2/1024)}' /proc/meminfo)

echo "RAM: ${available_ram}MB available / ${total_ram}MB"

if ((total_ram < 2048)); then
  warn "RAM dưới 2GB; cần đánh giá theo workload"
else
  pass "RAM đạt ngưỡng tham khảo 2GB"
fi

if ((available_ram * 100 < total_ram * 10)); then
  warn "RAM còn dưới 10%"
else
  pass "RAM available >= 10%"
fi

check_disk() {
  local path="$1"
  local usage inode

  usage=$(df -P "$path" | awk 'NR==2 {gsub("%","",$5); print $5}')
  inode=$(df -Pi "$path" | awk 'NR==2 {gsub("%","",$5); print $5}')

  echo "Disk $path: ${usage}% used, inode ${inode}% used"

  if ((usage >= 90 || inode >= 90)); then
    fail "Disk hoặc inode gần đầy: $path"
  elif ((usage >= 80 || inode >= 80)); then
    warn "Disk hoặc inode vượt 80%: $path"
  else
    pass "Disk và inode: $path"
  fi
}

check_disk /

# 3. SSH
section "SSH SECURITY"

if systemctl is-active --quiet ssh ||
   systemctl is-active --quiet ssh.socket ||
   systemctl is-active --quiet sshd; then
  pass "SSH đang hoạt động"
else
  fail "SSH không hoạt động"
fi

if command -v sshd >/dev/null 2>&1; then
  if sshd -t 2>/dev/null; then
    pass "SSH configuration hợp lệ"
  else
    fail "SSH configuration lỗi"
  fi

  ssh_config=$(sshd -T 2>/dev/null || true)

  get_ssh_config() {
    echo "$ssh_config" | awk -v key="$1" '$1 == key {print $2; exit}'
  }

  if [[ "$(get_ssh_config permitrootlogin)" == "no" ]]; then
    pass "Root SSH login đã tắt"
  else
    warn "Root SSH login chưa tắt hoàn toàn"
  fi

  if [[ "$(get_ssh_config passwordauthentication)" == "no" &&
        "$(get_ssh_config kbdinteractiveauthentication)" == "no" ]]; then
    pass "SSH password/interactive authentication đã tắt"
  else
    warn "SSH còn cho phép xác thực tương tác hoặc mật khẩu"
  fi

  if [[ "$(get_ssh_config pubkeyauthentication)" == "yes" ]]; then
    pass "SSH public key authentication"
  else
    fail "SSH public key authentication không bật"
  fi
else
  fail "Không tìm thấy sshd"
fi

# 4. FIREWALL
section "FIREWALL"

if command -v ufw >/dev/null 2>&1 &&
   ufw status | grep -q "^Status: active"; then
  pass "UFW đang bật"
  ufw status verbose
else
  warn "UFW chưa bật; kiểm tra nftables và firewall của VPS provider"
fi

# 5. NETWORK
section "NETWORK PORTS"

echo "TCP listening ports:"
ss -lntp

# Các port không nên public trực tiếp
for port in 2375 3306 5432 6379 27017 9200; do
  if ss -H -lnt |
     awk '{print $4}' |
     grep -Eq "^(0\.0\.0\.0|\[::\]|\*):${port}$"; then
    if [[ "$port" == "2375" ]]; then
      fail "Docker API port 2375 đang lắng nghe công khai"
    else
      warn "Port nhạy cảm $port đang lắng nghe trên mọi interface"
    fi
  fi
done

# 6. TIME
section "TIME SYNC"

ntp=$(timedatectl show -p NTPSynchronized --value 2>/dev/null || true)

if [[ "$ntp" == "yes" ]]; then
  pass "NTP synchronized"
else
  warn "NTP chưa xác nhận đồng bộ"
fi

# 7. SYSTEM UPDATES
section "SECURITY UPDATES"

if dpkg-query -W -f='${Status}' unattended-upgrades 2>/dev/null |
   grep -q 'install ok installed'; then

  if apt-config dump |
     grep -Eq '^APT::Periodic::Unattended-Upgrade "[1-9][0-9]*";'; then
    pass "Automatic updates enabled"
  else
    warn "unattended-upgrades chưa được bật"
  fi
else
  warn "Chưa cài unattended-upgrades"
fi

if [[ -f /var/run/reboot-required ]]; then
  warn "Hệ thống cần reboot sau cập nhật"
else
  pass "Không có reboot-required flag"
fi

# 8. SYSTEMD SERVICES
section "SYSTEM SERVICES"

failed_services=$(systemctl --failed --no-legend --plain --no-pager |
  awk 'NF {count++} END {print count+0}')

if ((failed_services == 0)); then
  pass "Không có systemd unit bị failed"
else
  fail "$failed_services systemd unit bị failed"
  systemctl --failed --no-pager
fi

# 9. DOCKER
section "DOCKER"

if ! command -v docker >/dev/null 2>&1; then
  warn "Docker chưa được cài đặt"
elif ! docker info >/dev/null 2>&1; then
  fail "Docker Engine không hoạt động hoặc không truy cập được"
else
  pass "Docker Engine hoạt động"

  docker --version

  docker_root=$(docker info --format '{{.DockerRootDir}}')
  echo "Docker data: $docker_root"

  if [[ -d "$docker_root" ]]; then
    check_disk "$docker_root"
  fi

  logging_driver=$(docker info --format '{{.LoggingDriver}}')
  echo "Logging driver: $logging_driver"

  if [[ "$logging_driver" == "json-file" ]]; then
    warn "Kiểm tra log rotation cho Docker json-file"
  fi

  echo
  echo "Running containers:"
  docker ps --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'

  while IFS= read -r container_id; do
    [[ -z "$container_id" ]] && continue

    name=$(docker inspect -f '{{.Name}}' "$container_id")
    privileged=$(docker inspect -f '{{.HostConfig.Privileged}}' "$container_id")
    restart=$(docker inspect -f '{{.HostConfig.RestartPolicy.Name}}' "$container_id")
    health=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$container_id")

    if [[ "$privileged" == "true" ]]; then
      fail "$name chạy privileged"
    fi

    if [[ "$restart" == "no" ]]; then
      warn "$name không có restart policy"
    fi

    if [[ "$health" == "unhealthy" ]]; then
      fail "$name unhealthy"
    elif [[ "$health" == "none" ]]; then
      warn "$name chưa có Docker healthcheck"
    else
      pass "$name health: $health"
    fi

    mounts=$(docker inspect -f '{{range .Mounts}}{{println .Source}}{{end}}' "$container_id")

    if echo "$mounts" | grep -Eq '^(/var)?/run/docker.sock$'; then
      warn "$name mount Docker socket"
    fi

  done < <(docker ps -q)

  # Docker port publishing có thể dùng NAT nên ss không thấy.
  if docker ps --format '{{.Ports}}' |
     grep -Eq '(0\.0\.0\.0:|\[::\]:|:::)(3306|5432|6379|27017|9200)->'; then
    warn "Docker đang publish database/service port lên mọi interface"
  fi

  if docker ps --format '{{.Ports}}' |
     grep -Eq '(0\.0\.0\.0:|\[::\]:|:::)2375->'; then
    fail "Docker publish port 2375 ra public interface"
  fi
fi

# 10. SUMMARY
section "FINAL RESULT"

echo "PASS: $PASS"
echo "WARN: $WARN"
echo "FAIL: $FAIL"

if ((FAIL > 0)); then
  echo "RESULT: NOT READY - có lỗi cần xử lý"
  exit 1
elif ((WARN > 0)); then
  echo "RESULT: REVIEW REQUIRED - cần rà soát cảnh báo"
  exit 2
else
  echo "RESULT: BASELINE CHECKS PASSED"
  exit 0
fi
