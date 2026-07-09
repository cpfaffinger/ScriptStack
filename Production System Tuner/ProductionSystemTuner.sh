#!/usr/bin/env bash
#
# ProductionSystemTuner.sh
#
# Debian 13 production server tuning for hosts that usually run Docker, nginx
# and MariaDB. Default mode is a dry run with suggestions. Live mode applies
# system-level tuning with backups and avoids service restarts unless requested.
#
# Usage:
#   sudo bash ProductionSystemTuner.sh --dry-run
#   sudo bash ProductionSystemTuner.sh --apply
#   sudo bash ProductionSystemTuner.sh --apply --restart-services
#
# Optional high-risk/security tradeoff:
#   sudo bash ProductionSystemTuner.sh --apply --disable-apparmor
#
set -euo pipefail

MODE="${MODE:-dry-run}"
ASSUME_YES="${ASSUME_YES:-false}"
RESTART_SERVICES="${RESTART_SERVICES:-false}"
DISABLE_APPARMOR="${DISABLE_APPARMOR:-false}"
ENABLE_NOATIME="${ENABLE_NOATIME:-true}"
TUNE_DOCKER="${TUNE_DOCKER:-true}"
TUNE_SERVICE_LIMITS="${TUNE_SERVICE_LIMITS:-true}"
TUNE_THP="${TUNE_THP:-true}"
TUNE_CPU_GOVERNOR="${TUNE_CPU_GOVERNOR:-true}"
TUNE_IO_SCHEDULER="${TUNE_IO_SCHEDULER:-true}"
ENABLE_FSTRIM="${ENABLE_FSTRIM:-true}"
LIMIT_JOURNALD="${LIMIT_JOURNALD:-true}"

SCRIPT_NAME="$(basename "$0")"
BACKUP_DIR="/root/production-tuner-backups/$(date +%Y%m%d-%H%M%S)"
SYSCTL_FILE="/etc/sysctl.d/99-production-performance.conf"
FS_NR_OPEN_TARGET="2097152"
FS_FILE_MAX_TARGET="2097152"
SOMAXCONN_TARGET="65535"
TCP_MAX_SYN_BACKLOG_TARGET="65535"
NETDEV_MAX_BACKLOG_TARGET="250000"
RMEM_MAX_TARGET="134217728"
WMEM_MAX_TARGET="134217728"
VM_MAX_MAP_COUNT_TARGET="262144"
INOTIFY_WATCHES_TARGET="1048576"
INOTIFY_INSTANCES_TARGET="1024"
INOTIFY_QUEUED_EVENTS_TARGET="32768"
PID_MAX_TARGET="4194304"

log() {
  printf '\n\033[1;36m== %s ==\033[0m\n' "$*"
}

ok() {
  printf '\033[1;32mOK\033[0m  %s\n' "$*"
}

plan() {
  printf '\033[1;34mPLAN\033[0m %s\n' "$*"
}

warn() {
  printf '\033[1;33mWARN\033[0m %s\n' "$*" >&2
}

die() {
  printf 'ERROR %s\n' "$*" >&2
  exit 1
}

usage() {
  cat <<EOF
Usage:
  sudo bash ${SCRIPT_NAME} [--dry-run|--apply] [options]

Modes:
  --dry-run              Print detection results and planned changes. Default.
  --apply                Apply tuning live where safe.

Options:
  --yes                  Do not ask for confirmation in --apply mode.
  --restart-services     Restart docker/nginx/mariadb after writing drop-ins.
  --disable-apparmor     Disable AppArmor service and add apparmor=0 for next boot.
  --skip-noatime         Do not add noatime to selected local ext4/xfs mounts.
  --skip-docker          Do not tune /etc/docker/daemon.json.
  --skip-service-limits  Do not write systemd service/global limit drop-ins.
  --skip-thp             Do not disable Transparent Huge Pages.
  --skip-cpu-governor    Do not force performance CPU governor.
  --skip-io-scheduler    Do not tune disk schedulers.
  --skip-fstrim          Do not enable fstrim.timer.
  --skip-journald        Do not limit journald disk usage.
  -h, --help             Show this help.

Environment equivalents:
  MODE=apply ASSUME_YES=true RESTART_SERVICES=true DISABLE_APPARMOR=true
EOF
}

parse_args() {
  MODE="${MODE:-dry-run}"
  ASSUME_YES="${ASSUME_YES:-false}"
  RESTART_SERVICES="${RESTART_SERVICES:-false}"
  DISABLE_APPARMOR="${DISABLE_APPARMOR:-false}"

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --dry-run) MODE="dry-run" ;;
      --apply) MODE="apply" ;;
      --yes|-y) ASSUME_YES="true" ;;
      --restart-services) RESTART_SERVICES="true" ;;
      --disable-apparmor) DISABLE_APPARMOR="true" ;;
      --skip-noatime) ENABLE_NOATIME="false" ;;
      --skip-docker) TUNE_DOCKER="false" ;;
      --skip-service-limits) TUNE_SERVICE_LIMITS="false" ;;
      --skip-thp) TUNE_THP="false" ;;
      --skip-cpu-governor) TUNE_CPU_GOVERNOR="false" ;;
      --skip-io-scheduler) TUNE_IO_SCHEDULER="false" ;;
      --skip-fstrim) ENABLE_FSTRIM="false" ;;
      --skip-journald) LIMIT_JOURNALD="false" ;;
      -h|--help) usage; exit 0 ;;
      *) die "Unknown option: $1" ;;
    esac
    shift
  done

  case "$MODE" in
    dry-run|apply) ;;
    *) die "MODE must be dry-run or apply" ;;
  esac
}

is_apply() {
  [ "$MODE" = "apply" ]
}

need_root_for_apply() {
  if is_apply && [ "$(id -u)" -ne 0 ]; then
    die "--apply must run as root"
  fi
}

confirm_apply() {
  local answer=""

  if ! is_apply; then
    return
  fi

  if [ "$ASSUME_YES" = "true" ]; then
    return
  fi

  cat <<EOF

This will apply system-level production tuning.
Backups will be written to:
  ${BACKUP_DIR}

Services will $( [ "$RESTART_SERVICES" = "true" ] && printf 'be restarted where configured' || printf 'not be restarted automatically' ).

EOF
  read -r -p "Continue? Type 'apply' to proceed: " answer
  [ "$answer" = "apply" ] || die "Aborted"
}

run_or_plan() {
  local description="$1"
  shift

  if is_apply; then
    ok "$description"
    "$@"
  else
    plan "$description"
  fi
}

backup_file() {
  local path="$1"

  [ -e "$path" ] || return 0
  install -d "$BACKUP_DIR$(dirname "$path")"
  cp -a "$path" "$BACKUP_DIR$path"
}

write_file() {
  local path="$1"
  local mode="${2:-0644}"
  local tmp=""

  tmp="$(mktemp)"
  cat > "$tmp"

  if is_apply; then
    backup_file "$path"
    install -d "$(dirname "$path")"
    install -m "$mode" "$tmp" "$path"
  else
    plan "Would write $path"
  fi

  rm -f "$tmp"
}

service_exists() {
  command -v systemctl >/dev/null 2>&1 || return 1
  systemctl list-unit-files "$1" --no-legend 2>/dev/null | grep -q .
}

restart_if_requested() {
  local unit="$1"

  if [ "$RESTART_SERVICES" = "true" ] && service_exists "$unit"; then
    run_or_plan "Restart $unit" systemctl restart "$unit"
  elif service_exists "$unit"; then
    plan "$unit has new/possible tuning; restart manually in a maintenance window"
  fi
}

detect_system() {
  log "Detected System"
  printf 'Hostname:       %s\n' "$(hostname -f 2>/dev/null || hostname)"
  printf 'Kernel:         %s\n' "$(uname -srmo)"
  if [ -r /etc/os-release ]; then
    . /etc/os-release
    printf 'OS:             %s\n' "${PRETTY_NAME:-unknown}"
  fi
  printf 'CPU cores:      %s\n' "$(nproc 2>/dev/null || printf '?')"
  printf 'Memory:         %s\n' "$(awk '/MemTotal/ { printf "%.1f GiB", $2/1024/1024 }' /proc/meminfo)"
  printf 'Swap:           %s\n' "$(awk '/SwapTotal/ { printf "%.1f GiB", $2/1024/1024 }' /proc/meminfo)"
  printf 'Docker:         %s\n' "$(command -v docker >/dev/null 2>&1 && docker --version 2>/dev/null || printf 'not detected')"
  printf 'nginx service:  %s\n' "$(service_exists nginx.service && printf 'detected' || printf 'not detected')"
  printf 'MariaDB service:%s\n' "$(service_exists mariadb.service && printf ' detected' || printf ' not detected')"
}

show_current_hotspots() {
  log "Current Hotspots"
  printf 'somaxconn:              %s\n' "$(sysctl -n net.core.somaxconn 2>/dev/null || printf '?')"
  printf 'tcp_max_syn_backlog:    %s\n' "$(sysctl -n net.ipv4.tcp_max_syn_backlog 2>/dev/null || printf '?')"
  printf 'congestion_control:     %s\n' "$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || printf '?')"
  printf 'default_qdisc:          %s\n' "$(sysctl -n net.core.default_qdisc 2>/dev/null || printf '?')"
  printf 'swappiness:             %s\n' "$(sysctl -n vm.swappiness 2>/dev/null || printf '?')"
  printf 'vfs_cache_pressure:     %s\n' "$(sysctl -n vm.vfs_cache_pressure 2>/dev/null || printf '?')"
  printf 'file-max:               %s\n' "$(sysctl -n fs.file-max 2>/dev/null || printf '?')"
  printf 'max_map_count:          %s\n' "$(sysctl -n vm.max_map_count 2>/dev/null || printf '?')"
  printf 'THP enabled:            %s\n' "$(cat /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null || printf 'not available')"
  printf 'AppArmor service:       %s\n' "$(service_exists apparmor.service && systemctl is-enabled apparmor.service 2>/dev/null || printf 'not detected')"
}

value_or_unknown() {
  local value="$1"

  if [ -n "$value" ]; then
    printf '%s' "$value"
  else
    printf 'unknown'
  fi
}

sysctl_value() {
  sysctl -n "$1" 2>/dev/null || printf 'unknown'
}

status_exact() {
  local current="$1"
  local target="$2"

  if [ "$current" = "$target" ]; then
    printf 'OK'
  elif [ "$current" = "unknown" ]; then
    printf 'CHECK'
  else
    printf 'CHANGE'
  fi
}

analysis_header() {
  printf '%-36s %-24s %-24s %-8s %s\n' "Setting" "Ist" "Soll" "Status" "Impact"
  printf '%-36s %-24s %-24s %-8s %s\n' "-------" "---" "----" "------" "------"
}

analysis_row() {
  local setting="$1"
  local current="$2"
  local target="$3"
  local status="$4"
  local impact="$5"

  current="$(printf '%s' "$current" | tr '\t\n' ' ' | sed 's/  */ /g; s/^ //; s/ $//')"
  target="$(printf '%s' "$target" | tr '\t\n' ' ' | sed 's/  */ /g; s/^ //; s/ $//')"
  if [ "${#current}" -gt 72 ]; then
    current="${current:0:69}..."
  fi
  if [ "${#target}" -gt 72 ]; then
    target="${target:0:69}..."
  fi
  printf '%-36s %-24s %-24s %-8s %s\n' "$setting" "$current" "$target" "$status" "$impact"
}

sysctl_analysis_row() {
  local key="$1"
  local target="$2"
  local impact="$3"
  local current=""

  current="$(sysctl_value "$key")"
  analysis_row "$key" "$current" "$target" "$(status_exact "$current" "$target")" "$impact"
}

sysctl_min_analysis_row() {
  local key="$1"
  local minimum="$2"
  local impact="$3"
  local current=""

  current="$(sysctl_value "$key")"
  analysis_row "$key" "$current" ">=${minimum}" "$(status_min_numeric "$current" "$minimum")" "$impact"
}

status_min_numeric() {
  local current="$1"
  local minimum="$2"

  if [[ "$current" =~ ^[0-9]+$ ]] && [ "$current" -ge "$minimum" ]; then
    printf 'OK'
  elif [ "$current" = "unknown" ]; then
    printf 'CHECK'
  else
    printf 'CHANGE'
  fi
}

effective_min_sysctl() {
  local key="$1"
  local minimum="$2"
  local current=""

  current="$(sysctl_value "$key")"
  if [[ "$current" =~ ^[0-9]+$ ]] && [ "$current" -gt "$minimum" ]; then
    printf '%s' "$current"
  else
    printf '%s' "$minimum"
  fi
}

unit_property_analysis_row() {
  local setting="$1"
  local unit="$2"
  local prop="$3"
  local target="$4"
  local impact="$5"
  local current=""

  current="$(unit_property "$unit" "$prop")"
  analysis_row "$setting" "$current" "$target" "$(status_exact "$current" "$target")" "$impact"
}

unit_enabled_state() {
  local unit="$1"

  if ! service_exists "$unit"; then
    printf 'not detected'
    return
  fi

  systemctl is-enabled "$unit" 2>/dev/null || printf 'unknown'
}

unit_property() {
  local unit="$1"
  local prop="$2"

  if ! service_exists "$unit"; then
    printf 'not detected'
    return
  fi

  systemctl show "$unit" -p "$prop" --value 2>/dev/null || printf 'unknown'
}

docker_json_value() {
  local key="$1"
  local fallback="${2:-unset}"

  if [ ! -f /etc/docker/daemon.json ]; then
    printf '%s' "$fallback"
    return
  fi

  if ! command -v python3 >/dev/null 2>&1; then
    printf 'unknown'
    return
  fi

  python3 - "$key" "$fallback" <<'PY'
import json
import sys

key = sys.argv[1]
fallback = sys.argv[2]
try:
    with open("/etc/docker/daemon.json", "r", encoding="utf-8") as f:
        data = json.load(f)
    current = data
    for part in key.split("."):
        current = current[part]
    if isinstance(current, bool):
        print(str(current).lower())
    else:
        print(current)
except Exception:
    print(fallback)
PY
}

cpu_governors() {
  local value=""

  value="$(for f in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
    [ -r "$f" ] && cat "$f"
  done 2>/dev/null | sort -u | paste -sd, - || true)"
  value_or_unknown "$value"
}

io_schedulers() {
  local value=""

  value="$(for s in /sys/block/*/queue/scheduler; do
    [ -r "$s" ] || continue
    printf '%s=%s; ' "$(basename "$(dirname "$(dirname "$s")")")" "$(cat "$s")"
  done 2>/dev/null | sed 's/[[:space:]]*$//' || true)"
  value_or_unknown "$value"
}

missing_noatime_mounts() {
  findmnt -rn -t ext2,ext3,ext4,xfs -o TARGET,OPTIONS 2>/dev/null \
    | awk '$1 !~ /^\/(boot|run|proc|sys|dev)(\/|$)/ && $2 !~ /(^|,)noatime(,|$)/ { print $1 }' \
    | paste -sd, - || true
}

show_tuning_analysis() {
  local thp_current=""
  local thp_status="CHANGE"
  local apparmor_current=""
  local apparmor_target="unchanged"
  local apparmor_status="INFO"
  local fstrim_current=""
  local noatime_missing=""
  local noatime_current="OK"
  local cpu_current=""
  local io_current=""
  local docker_current=""

  log "Ist/Soll Analysis"
  analysis_header

  sysctl_min_analysis_row "net.core.somaxconn" "$SOMAXCONN_TARGET" "nginx accept backlog"
  sysctl_min_analysis_row "net.ipv4.tcp_max_syn_backlog" "$TCP_MAX_SYN_BACKLOG_TARGET" "SYN burst handling"
  sysctl_min_analysis_row "net.core.netdev_max_backlog" "$NETDEV_MAX_BACKLOG_TARGET" "packet backlog under bursts"
  sysctl_min_analysis_row "net.core.rmem_max" "$RMEM_MAX_TARGET" "large receive buffers"
  sysctl_min_analysis_row "net.core.wmem_max" "$WMEM_MAX_TARGET" "large send buffers"
  sysctl_analysis_row "net.core.default_qdisc" "fq" "lower latency with BBR"
  sysctl_analysis_row "net.ipv4.tcp_congestion_control" "bbr" "WAN throughput/latency"
  sysctl_analysis_row "net.ipv4.tcp_rmem" "4096 87380 134217728" "TCP receive autotuning"
  sysctl_analysis_row "net.ipv4.tcp_wmem" "4096 65536 134217728" "TCP send autotuning"
  sysctl_analysis_row "net.ipv4.tcp_fastopen" "3" "faster TCP handshakes where supported"
  sysctl_analysis_row "net.ipv4.tcp_fin_timeout" "15" "faster dead-connection cleanup"
  sysctl_analysis_row "net.ipv4.tcp_keepalive_time" "600" "detect dead peers earlier"
  sysctl_analysis_row "net.ipv4.tcp_keepalive_intvl" "60" "keepalive retry interval"
  sysctl_analysis_row "net.ipv4.tcp_keepalive_probes" "5" "keepalive retry count"
  sysctl_analysis_row "net.ipv4.tcp_mtu_probing" "1" "path MTU resilience"
  sysctl_analysis_row "net.ipv4.tcp_slow_start_after_idle" "0" "avoid idle throughput ramp-up"
  sysctl_analysis_row "net.ipv4.tcp_synack_retries" "3" "faster half-open cleanup"
  sysctl_analysis_row "net.ipv4.tcp_tw_reuse" "2" "kernel default: loopback-only reuse"
  sysctl_analysis_row "net.ipv4.ip_local_port_range" "1024 65535" "more outbound ports"
  sysctl_analysis_row "vm.swappiness" "1" "prefer RAM/cache over swap"
  sysctl_analysis_row "vm.vfs_cache_pressure" "50" "keep inode/dentry cache longer"
  sysctl_analysis_row "vm.dirty_background_bytes" "67108864" "predictable writeback start"
  sysctl_analysis_row "vm.dirty_bytes" "536870912" "cap dirty page bursts"
  sysctl_min_analysis_row "fs.file-max" "$FS_FILE_MAX_TARGET" "many sockets/files"
  sysctl_min_analysis_row "fs.nr_open" "$FS_NR_OPEN_TARGET" "upper nofile ceiling"
  sysctl_min_analysis_row "vm.max_map_count" "$VM_MAX_MAP_COUNT_TARGET" "DB/search/dev runtime mappings"
  sysctl_min_analysis_row "fs.inotify.max_user_watches" "$INOTIFY_WATCHES_TARGET" "many watched project files"
  sysctl_min_analysis_row "fs.inotify.max_user_instances" "$INOTIFY_INSTANCES_TARGET" "many watcher processes"
  sysctl_min_analysis_row "fs.inotify.max_queued_events" "$INOTIFY_QUEUED_EVENTS_TARGET" "watch event burst handling"
  sysctl_min_analysis_row "kernel.pid_max" "$PID_MAX_TARGET" "container/process headroom"

  thp_current="$(cat /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null || printf 'not available')"
  if printf '%s' "$thp_current" | grep -q '\[never\]'; then
    thp_status="OK"
  elif [ "$TUNE_THP" != "true" ]; then
    thp_status="SKIP"
  fi
  analysis_row "transparent_hugepage" "$thp_current" "never" "$thp_status" "MariaDB latency stability"

  cpu_current="$(cpu_governors)"
  analysis_row "CPU governor" "$cpu_current" "performance" "$(status_exact "$cpu_current" "performance")" "reduce latency spikes"

  io_current="$(io_schedulers)"
  analysis_row "I/O scheduler" "$io_current" "none or mq-deadline" "CHECK" "NVMe/SCSI queue efficiency"

  fstrim_current="$(unit_enabled_state fstrim.timer)"
  analysis_row "fstrim.timer" "$fstrim_current" "enabled" "$(status_exact "$fstrim_current" "enabled")" "SSD/NVMe free-block hygiene"

  noatime_missing="$(missing_noatime_mounts)"
  if [ -n "$noatime_missing" ]; then
    noatime_current="missing on ${noatime_missing}"
  fi
  analysis_row "filesystem noatime" "$noatime_current" "noatime" "$( [ "$noatime_current" = "OK" ] && printf 'OK' || printf 'CHANGE' )" "less metadata write I/O"

  if service_exists docker.service || command -v docker >/dev/null 2>&1; then
    docker_current="$(docker_json_value "live-restore")"
    analysis_row "docker live-restore" "$docker_current" "true" "$(status_exact "$docker_current" "true")" "daemon restart resilience"
    docker_current="$(docker_json_value "userland-proxy")"
    analysis_row "docker userland-proxy" "$docker_current" "false" "$(status_exact "$docker_current" "false")" "less proxy overhead"
    docker_current="$(docker_json_value "log-opts.max-size")"
    analysis_row "docker log max-size" "$docker_current" "100m" "$(status_exact "$docker_current" "100m")" "avoid disk/log blowups"
    docker_current="$(docker_json_value "default-ulimits.nofile.Hard")"
    analysis_row "docker default nofile" "$docker_current" "1048576" "$(status_exact "$docker_current" "1048576")" "container socket/file headroom"
  fi

  if service_exists nginx.service; then
    unit_property_analysis_row "nginx LimitNOFILE" "nginx.service" "LimitNOFILE" "1048576" "worker connection ceiling"
  fi
  if service_exists mariadb.service; then
    unit_property_analysis_row "mariadb LimitNOFILE" "mariadb.service" "LimitNOFILE" "1048576" "DB file/socket ceiling"
  fi
  if service_exists docker.service; then
    unit_property_analysis_row "docker LimitNOFILE" "docker.service" "LimitNOFILE" "1048576" "container daemon file ceiling"
  fi

  apparmor_current="$(unit_enabled_state apparmor.service)"
  if [ "$DISABLE_APPARMOR" = "true" ]; then
    apparmor_target="disabled + apparmor=0"
    apparmor_status="$( [ "$apparmor_current" = "disabled" ] || [ "$apparmor_current" = "not detected" ] && printf 'OK' || printf 'CHANGE' )"
  fi
  analysis_row "AppArmor" "$apparmor_current" "$apparmor_target" "$apparmor_status" "security/perf tradeoff"
}

apply_sysctl_tuning() {
  local fs_file_max_effective_target=""
  local fs_nr_open_effective_target=""
  local somaxconn_effective_target=""
  local tcp_max_syn_backlog_effective_target=""
  local netdev_max_backlog_effective_target=""
  local rmem_max_effective_target=""
  local wmem_max_effective_target=""
  local vm_max_map_count_effective_target=""
  local inotify_watches_effective_target=""
  local inotify_instances_effective_target=""
  local inotify_queued_events_effective_target=""
  local pid_max_effective_target=""

  fs_file_max_effective_target="$(effective_min_sysctl fs.file-max "$FS_FILE_MAX_TARGET")"
  fs_nr_open_effective_target="$(effective_min_sysctl fs.nr_open "$FS_NR_OPEN_TARGET")"
  somaxconn_effective_target="$(effective_min_sysctl net.core.somaxconn "$SOMAXCONN_TARGET")"
  tcp_max_syn_backlog_effective_target="$(effective_min_sysctl net.ipv4.tcp_max_syn_backlog "$TCP_MAX_SYN_BACKLOG_TARGET")"
  netdev_max_backlog_effective_target="$(effective_min_sysctl net.core.netdev_max_backlog "$NETDEV_MAX_BACKLOG_TARGET")"
  rmem_max_effective_target="$(effective_min_sysctl net.core.rmem_max "$RMEM_MAX_TARGET")"
  wmem_max_effective_target="$(effective_min_sysctl net.core.wmem_max "$WMEM_MAX_TARGET")"
  vm_max_map_count_effective_target="$(effective_min_sysctl vm.max_map_count "$VM_MAX_MAP_COUNT_TARGET")"
  inotify_watches_effective_target="$(effective_min_sysctl fs.inotify.max_user_watches "$INOTIFY_WATCHES_TARGET")"
  inotify_instances_effective_target="$(effective_min_sysctl fs.inotify.max_user_instances "$INOTIFY_INSTANCES_TARGET")"
  inotify_queued_events_effective_target="$(effective_min_sysctl fs.inotify.max_queued_events "$INOTIFY_QUEUED_EVENTS_TARGET")"
  pid_max_effective_target="$(effective_min_sysctl kernel.pid_max "$PID_MAX_TARGET")"

  log "Kernel and Network Tuning"
  write_file "$SYSCTL_FILE" 0644 <<EOF
# Production performance tuning for Docker/nginx/MariaDB hosts.
# Keep this file small and explicit; app-specific sizing still belongs in the
# respective nginx/MariaDB/Docker configs.

fs.file-max = ${fs_file_max_effective_target}
fs.nr_open = ${fs_nr_open_effective_target}

net.core.default_qdisc = fq
net.core.somaxconn = ${somaxconn_effective_target}
net.core.netdev_max_backlog = ${netdev_max_backlog_effective_target}
net.core.rmem_max = ${rmem_max_effective_target}
net.core.wmem_max = ${wmem_max_effective_target}
net.ipv4.tcp_congestion_control = bbr
net.ipv4.tcp_rmem = 4096 87380 134217728
net.ipv4.tcp_wmem = 4096 65536 134217728
net.ipv4.tcp_max_syn_backlog = ${tcp_max_syn_backlog_effective_target}
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_fin_timeout = 15
net.ipv4.tcp_keepalive_time = 600
net.ipv4.tcp_keepalive_intvl = 60
net.ipv4.tcp_keepalive_probes = 5
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_synack_retries = 3
net.ipv4.tcp_tw_reuse = 2
net.ipv4.ip_local_port_range = 1024 65535

vm.swappiness = 1
vm.vfs_cache_pressure = 50
vm.dirty_background_bytes = 67108864
vm.dirty_bytes = 536870912
vm.max_map_count = ${vm_max_map_count_effective_target}

fs.inotify.max_user_watches = ${inotify_watches_effective_target}
fs.inotify.max_user_instances = ${inotify_instances_effective_target}
fs.inotify.max_queued_events = ${inotify_queued_events_effective_target}

kernel.pid_max = ${pid_max_effective_target}
EOF

  if is_apply; then
    if modprobe tcp_bbr >/dev/null 2>&1; then
      write_file /etc/modules-load.d/tcp_bbr.conf 0644 <<'EOF'
tcp_bbr
EOF
    else
      warn "Could not load tcp_bbr now; sysctl will still try to use BBR if available"
    fi
    sysctl --system >/dev/null || warn "sysctl --system reported an error; inspect ${SYSCTL_FILE}"
  fi
}

apply_system_limits() {
  if [ "$TUNE_SERVICE_LIMITS" != "true" ]; then
    plan "Skipping systemd/global service limits"
    return
  fi

  log "Systemd and Process Limits"
  write_file /etc/security/limits.d/99-production-performance.conf 0644 <<'EOF'
* soft nofile 1048576
* hard nofile 1048576
* soft nproc 262144
* hard nproc 262144
root soft nofile 1048576
root hard nofile 1048576
EOF

  write_file /etc/systemd/system.conf.d/99-production-performance.conf 0644 <<'EOF'
[Manager]
DefaultLimitNOFILE=1048576
DefaultLimitNPROC=262144
DefaultTasksMax=infinity
EOF

  write_file /etc/systemd/user.conf.d/99-production-performance.conf 0644 <<'EOF'
[Manager]
DefaultLimitNOFILE=1048576
DefaultLimitNPROC=262144
DefaultTasksMax=infinity
EOF

  service_limit_dropin docker.service
  service_limit_dropin nginx.service
  service_limit_dropin mariadb.service
  service_limit_dropin mysql.service

  if is_apply; then
    systemctl daemon-reload
  fi
}

service_limit_dropin() {
  local unit="$1"
  local dir="/etc/systemd/system/${unit}.d"

  if ! service_exists "$unit"; then
    return
  fi

  write_file "${dir}/99-production-performance.conf" 0644 <<'EOF'
[Service]
LimitNOFILE=1048576
LimitNPROC=262144
TasksMax=infinity
EOF
}

apply_thp_tuning() {
  if [ "$TUNE_THP" != "true" ]; then
    plan "Skipping Transparent Huge Pages tuning"
    return
  fi

  log "Transparent Huge Pages"
  write_file /etc/systemd/system/disable-thp.service 0644 <<'EOF'
[Unit]
Description=Disable Transparent Huge Pages for database latency
DefaultDependencies=no
After=sysinit.target local-fs.target
Before=mariadb.service mysql.service docker.service

[Service]
Type=oneshot
ExecStart=/bin/sh -c '[ -w /sys/kernel/mm/transparent_hugepage/enabled ] && echo never > /sys/kernel/mm/transparent_hugepage/enabled || true; [ -w /sys/kernel/mm/transparent_hugepage/defrag ] && echo never > /sys/kernel/mm/transparent_hugepage/defrag || true'
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

  if is_apply; then
    systemctl daemon-reload
    systemctl enable --now disable-thp.service >/dev/null 2>&1 || warn "Could not enable disable-thp.service"
  fi
}

apply_cpu_governor() {
  if [ "$TUNE_CPU_GOVERNOR" != "true" ]; then
    plan "Skipping CPU governor tuning"
    return
  fi

  log "CPU Governor"
  write_file /etc/systemd/system/cpu-performance-governor.service 0644 <<'EOF'
[Unit]
Description=Set CPU governor to performance
After=multi-user.target

[Service]
Type=oneshot
ExecStart=/bin/sh -c 'for f in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do [ -w "$f" ] && echo performance > "$f" || true; done'
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

  if is_apply; then
    systemctl daemon-reload
    systemctl enable --now cpu-performance-governor.service >/dev/null 2>&1 || warn "Could not enable cpu-performance-governor.service"
  fi
}

apply_io_scheduler() {
  if [ "$TUNE_IO_SCHEDULER" != "true" ]; then
    plan "Skipping I/O scheduler tuning"
    return
  fi

  log "I/O Scheduler"
  write_file /etc/systemd/system/io-scheduler-performance.service 0644 <<'EOF'
[Unit]
Description=Set performant I/O schedulers for block devices
After=multi-user.target

[Service]
Type=oneshot
ExecStart=/bin/sh -c 'for s in /sys/block/*/queue/scheduler; do case "$s" in */loop*|*/ram*|*/fd*) continue ;; esac; [ -w "$s" ] || continue; if grep -qw none "$s"; then echo none > "$s"; elif grep -qw mq-deadline "$s"; then echo mq-deadline > "$s"; fi; done'
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

  if is_apply; then
    systemctl daemon-reload
    systemctl enable --now io-scheduler-performance.service >/dev/null 2>&1 || warn "Could not enable io-scheduler-performance.service"
  fi
}

apply_fstrim() {
  if [ "$ENABLE_FSTRIM" != "true" ]; then
    plan "Skipping fstrim.timer"
    return
  fi

  log "SSD/NVMe Trim"
  if service_exists fstrim.timer; then
    if is_apply; then
      if systemctl enable --now fstrim.timer >/dev/null 2>&1; then
        ok "Enabled fstrim.timer"
      else
        warn "Could not enable fstrim.timer"
      fi
    else
      plan "Enable fstrim.timer"
    fi
  else
    warn "fstrim.timer not found; install util-linux if this host needs scheduled trim"
  fi
}

apply_noatime() {
  local mounts=""

  if [ "$ENABLE_NOATIME" != "true" ]; then
    plan "Skipping noatime mount tuning"
    return
  fi

  log "Filesystem noatime"
  mounts="$(findmnt -rn -t ext2,ext3,ext4,xfs -o TARGET,OPTIONS | awk '$1 !~ /^\/(boot|run|proc|sys|dev)(\/|$)/ && $2 !~ /(^|,)noatime(,|$)/ { print $1 }' || true)"

  if [ -z "$mounts" ]; then
    ok "No ext/xfs mounts need noatime"
    return
  fi

  printf '%s\n' "$mounts" | while IFS= read -r mp; do
    [ -n "$mp" ] || continue
    if is_apply; then
      if mount -o remount,noatime "$mp"; then
        ok "Remounted $mp with noatime"
      else
        warn "Could not remount $mp with noatime"
      fi
    else
      plan "Remount $mp with noatime"
    fi
  done

  if is_apply && [ -f /etc/fstab ]; then
    backup_file /etc/fstab
    awk '
      BEGIN { OFS="\t" }
      /^[[:space:]]*#/ || NF < 4 { print; next }
      $2 !~ /^\/(boot|run|proc|sys|dev)(\/|$)/ && $3 ~ /^(ext[234]|xfs)$/ {
        if ($4 !~ /(^|,)noatime(,|$)/) {
          $4 = $4 ",noatime"
        }
      }
      { print }
    ' /etc/fstab > /etc/fstab.production-tuner
    mv /etc/fstab.production-tuner /etc/fstab
    ok "Updated /etc/fstab with noatime for ext/xfs mounts"
  else
    plan "Would add noatime to matching /etc/fstab ext/xfs entries"
  fi
}

apply_journald_limits() {
  if [ "$LIMIT_JOURNALD" != "true" ]; then
    plan "Skipping journald limits"
    return
  fi

  log "journald Limits"
  write_file /etc/systemd/journald.conf.d/99-production-performance.conf 0644 <<'EOF'
[Journal]
SystemMaxUse=2G
RuntimeMaxUse=512M
MaxFileSec=1month
Compress=yes
EOF

  if is_apply; then
    systemctl restart systemd-journald >/dev/null 2>&1 || warn "Could not restart systemd-journald"
  fi
}

merge_docker_daemon_json() {
  local path="/etc/docker/daemon.json"

  if ! command -v python3 >/dev/null 2>&1; then
    warn "python3 not available; cannot safely merge Docker JSON"
    return 1
  fi

  python3 - "$path" <<'PY'
import json
import os
import sys

path = sys.argv[1]
data = {}
if os.path.exists(path) and os.path.getsize(path) > 0:
    with open(path, "r", encoding="utf-8") as f:
        data = json.load(f)

data.setdefault("live-restore", True)
data.setdefault("userland-proxy", False)
data.setdefault("max-concurrent-downloads", 10)
data.setdefault("max-concurrent-uploads", 10)

if "log-driver" not in data:
    data["log-driver"] = "json-file"
if data.get("log-driver") == "json-file":
    log_opts = data.setdefault("log-opts", {})
    log_opts.setdefault("max-size", "100m")
    log_opts.setdefault("max-file", "5")

default_ulimits = data.setdefault("default-ulimits", {})
default_ulimits.setdefault("nofile", {
    "Name": "nofile",
    "Hard": 1048576,
    "Soft": 1048576,
})

tmp = path + ".production-tuner"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2, sort_keys=True)
    f.write("\n")
os.replace(tmp, path)
PY
}

apply_docker_tuning() {
  if [ "$TUNE_DOCKER" != "true" ]; then
    plan "Skipping Docker daemon tuning"
    return
  fi

  log "Docker Daemon"

  if ! command -v docker >/dev/null 2>&1 && ! service_exists docker.service; then
    plan "Docker not detected; no Docker daemon tuning needed now"
    return
  fi

  if is_apply; then
    install -d /etc/docker
    backup_file /etc/docker/daemon.json
    if merge_docker_daemon_json; then
      ok "Merged Docker daemon tuning into /etc/docker/daemon.json"
    else
      warn "Skipped Docker daemon tuning because JSON merge was unavailable"
    fi
  else
    plan "Would merge Docker daemon tuning: live-restore, userland-proxy=false, log rotation, nofile ulimit"
  fi

  restart_if_requested docker.service
}

apply_apparmor_policy() {
  log "AppArmor/SELinux"

  if [ "$DISABLE_APPARMOR" != "true" ]; then
    plan "AppArmor is left unchanged. Use --disable-apparmor if you accept the security tradeoff."
    return
  fi

  if service_exists apparmor.service; then
    run_or_plan "Disable apparmor.service" systemctl disable --now apparmor.service
  else
    ok "apparmor.service not detected"
  fi

  if is_apply; then
    if command -v setenforce >/dev/null 2>&1; then
      setenforce 0 >/dev/null 2>&1 || true
    fi
    if [ -f /etc/selinux/config ]; then
      backup_file /etc/selinux/config
      sed -i 's/^SELINUX=.*/SELINUX=disabled/' /etc/selinux/config
    fi
  else
    plan "Would disable SELinux config if present"
  fi

  if [ -f /etc/default/grub ] || [ -d /etc/default/grub.d ]; then
    write_file /etc/default/grub.d/99-disable-apparmor.cfg 0644 <<'EOF'
case " ${GRUB_CMDLINE_LINUX_DEFAULT:-} " in
  *" apparmor=0 "*) ;;
  *) GRUB_CMDLINE_LINUX_DEFAULT="${GRUB_CMDLINE_LINUX_DEFAULT:-} apparmor=0" ;;
esac
EOF
    if is_apply && command -v update-grub >/dev/null 2>&1; then
      update-grub >/dev/null || warn "update-grub failed; AppArmor may remain enabled after reboot"
    fi
  fi
}

restart_services_summary() {
  log "Service Restart Handling"
  restart_if_requested nginx.service
  restart_if_requested mariadb.service
  restart_if_requested mysql.service
}

print_app_suggestions() {
  log "Application-Level Suggestions Not Applied Automatically"

  cat <<'EOF'
- nginx:
  - Ensure worker_processes auto;
  - Consider worker_rlimit_nofile 1048576;
  - In events: worker_connections 8192 or higher, multi_accept on;
  - Enable sendfile, tcp_nopush and tcp_nodelay where appropriate.

- MariaDB:
  - Size innodb_buffer_pool_size to the actual role of the server.
    Dedicated DB host: often 60-75% RAM. Mixed Docker/nginx host: leave enough
    RAM for containers, filesystem cache and page cache.
  - Keep innodb_flush_method=O_DIRECT or O_DIRECT_NO_FSYNC only after testing
    on your filesystem/storage stack.
  - Avoid query_cache on modern MariaDB workloads unless you know you need it.

- Docker:
  - Existing containers do not inherit new daemon default ulimits until recreated.
  - Docker logging changes only affect containers started after daemon reload/restart.
EOF
}

print_final_summary() {
  log "Summary"

  if is_apply; then
    ok "Applied production tuning. Backups: $BACKUP_DIR"
    if [ "$RESTART_SERVICES" != "true" ]; then
      warn "Service drop-ins and Docker daemon changes may require controlled restarts or a reboot."
    fi
  else
    ok "Dry run complete. Re-run with --apply to make changes."
  fi
}

main() {
  parse_args "$@"
  need_root_for_apply
  detect_system
  show_tuning_analysis
  confirm_apply

  apply_sysctl_tuning
  apply_system_limits
  apply_thp_tuning
  apply_cpu_governor
  apply_io_scheduler
  apply_fstrim
  apply_noatime
  apply_journald_limits
  apply_docker_tuning
  apply_apparmor_policy
  restart_services_summary
  print_app_suggestions
  print_final_summary
}

main "$@"
