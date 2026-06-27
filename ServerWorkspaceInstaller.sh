#!/usr/bin/env bash
#
# ServerWorkspaceInstaller.sh
#
# Remote workstation access for a Debian minimal server.
#
# Final access model:
#   Door 1: direct RDP on 3389/tcp via xrdp -> the persistent TigerVNC desktop.
#   Door 2: browser access on 443/tcp via nginx -> noVNC/websockify -> the same
#           persistent TigerVNC desktop.
#
# This intentionally does not tunnel RDP through HTTPS. In an open network you
# use an RDP client directly. In a locked-down network you use HTTPS/noVNC.
#
# Run as root:
#   sudo bash ServerWorkspaceInstaller.sh
#
# Every important value is prompted interactively. For unattended runs you can
# preseed the same names as environment variables, for example:
#   TARGET_USER=cp SERVER_NAME=desk.example.com USE_LETSENCRYPT=true \
#   CERTBOT_EMAIL=you@example.com sudo -E bash ServerWorkspaceInstaller.sh
#
# Performance flags can also be preseeding, for example:
#   APPLY_PERFORMANCE_TUNING=true DISABLE_APPARMOR=true ENABLE_NOATIME=false
#
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

# Defaults. Values can be overridden by environment variables or prompts.
TARGET_USER="${TARGET_USER:-}"
SERVER_NAME="${SERVER_NAME:-}"
USE_LETSENCRYPT="${USE_LETSENCRYPT:-}"
CERTBOT_EMAIL="${CERTBOT_EMAIL:-}"
WEB_USER="${WEB_USER:-}"
WEB_PASSWORD="${WEB_PASSWORD:-}"
VNC_PASSWORD="${VNC_PASSWORD:-}"
SET_LINUX_PASSWORD="${SET_LINUX_PASSWORD:-}"
LINUX_PASSWORD="${LINUX_PASSWORD:-}"
ENABLE_SUDO="${ENABLE_SUDO:-}"
APPLY_PERFORMANCE_TUNING="${APPLY_PERFORMANCE_TUNING:-}"
DISABLE_APPARMOR="${DISABLE_APPARMOR:-}"
SET_CPU_PERFORMANCE_GOVERNOR="${SET_CPU_PERFORMANCE_GOVERNOR:-}"
ENABLE_FSTRIM_TIMER="${ENABLE_FSTRIM_TIMER:-}"
LIMIT_JOURNALD="${LIMIT_JOURNALD:-}"
TUNE_DOCKER_DEFAULTS="${TUNE_DOCKER_DEFAULTS:-}"
DISABLE_UNUSED_SERVICES="${DISABLE_UNUSED_SERVICES:-}"
ENABLE_SYSTEMD_OOMD="${ENABLE_SYSTEMD_OOMD:-}"
ENABLE_NOATIME="${ENABLE_NOATIME:-}"

DISPLAY_NUM="${DISPLAY_NUM:-1}"
GEOMETRY="${GEOMETRY:-1920x1080}"
COLOR_DEPTH="${COLOR_DEPTH:-16}"
RDP_PORT="${RDP_PORT:-3389}"
WSPORT="${WSPORT:-6080}"

TIGERVNC_SERVER_BIN=""
TIGERVNC_PASSWD_BIN=""
SSL_CERT=""
SSL_KEY=""

log() {
  printf '\n\033[1;36m== %s ==\033[0m\n' "$*"
}

warn() {
  printf '\n\033[1;33mWARN: %s\033[0m\n' "$*" >&2
}

die() {
  printf '\nERROR: %s\n' "$*" >&2
  exit 1
}

need_root() {
  [ "$(id -u)" -eq 0 ] || die "Please run as root, for example: sudo bash ServerWorkspaceInstaller.sh"
}

default_target_user() {
  if [ -n "${SUDO_USER:-}" ] && [ "${SUDO_USER:-}" != "root" ]; then
    printf '%s\n' "$SUDO_USER"
    return
  fi

  awk -F: '$3 >= 1000 && $3 < 60000 && $1 != "nobody" { print $1; exit }' /etc/passwd
}

prompt_value() {
  local var_name="$1"
  local question="$2"
  local default_value="$3"
  local current_value="${!var_name:-}"
  local answer=""

  if [ -n "$current_value" ]; then
    return
  fi

  if [ -n "$default_value" ]; then
    read -r -p "$question [$default_value]: " answer
    answer="${answer:-$default_value}"
  else
    read -r -p "$question: " answer
  fi

  printf -v "$var_name" '%s' "$answer"
}

prompt_secret() {
  local var_name="$1"
  local question="$2"
  local current_value="${!var_name:-}"
  local first=""
  local second=""

  if [ -n "$current_value" ]; then
    return
  fi

  while true; do
    read -r -s -p "$question: " first
    printf '\n'
    read -r -s -p "Repeat $question: " second
    printf '\n'

    if [ -n "$first" ] && [ "$first" = "$second" ]; then
      printf -v "$var_name" '%s' "$first"
      return
    fi

    echo "The values did not match, or the value was empty. Try again."
  done
}

yes_no() {
  local var_name="$1"
  local question="$2"
  local default_value="$3"
  local current_value="${!var_name:-}"
  local answer=""

  if [ -n "$current_value" ]; then
    case "${current_value,,}" in
      y|yes|j|ja|true|1) printf -v "$var_name" 'true'; return ;;
      n|no|nein|false|0) printf -v "$var_name" 'false'; return ;;
      *) die "$var_name must be true/false, yes/no, ja/nein, or 1/0" ;;
    esac
  fi

  while true; do
    read -r -p "$question [$default_value]: " answer
    answer="${answer:-$default_value}"
    case "${answer,,}" in
      y|yes|j|ja|true|1) printf -v "$var_name" 'true'; return ;;
      n|no|nein|false|0) printf -v "$var_name" 'false'; return ;;
      *) echo "Please answer yes or no." ;;
    esac
  done
}

bool_default() {
  local var_name="$1"
  local default_value="$2"
  local current_value="${!var_name:-}"

  if [ -z "$current_value" ]; then
    printf -v "$var_name" '%s' "$default_value"
    return
  fi

  case "${current_value,,}" in
    y|yes|j|ja|true|1) printf -v "$var_name" 'true' ;;
    n|no|nein|false|0) printf -v "$var_name" 'false' ;;
    *) die "$var_name must be true/false, yes/no, ja/nein, or 1/0" ;;
  esac
}

validate_linux_user() {
  [[ "$TARGET_USER" =~ ^[a-z_][a-z0-9_-]*[$]?$ ]] || die "TARGET_USER is not a valid Linux user name"
}

validate_web_user() {
  [ -n "$WEB_USER" ] || die "WEB_USER must not be empty"
  [[ "$WEB_USER" != *:* ]] || die "WEB_USER must not contain ':'"
}

validate_port() {
  local name="$1"
  local value="$2"

  [[ "$value" =~ ^[0-9]+$ ]] || die "$name must be a numeric TCP port"
  [ "$value" -ge 1 ] && [ "$value" -le 65535 ] || die "$name must be between 1 and 65535"
}

password_status() {
  local user="$1"

  passwd -S "$user" 2>/dev/null | awk '{print $2}' || true
}

base64_one_line() {
  base64 | tr -d '\n'
}

collect_parameters() {
  local detected_user=""

  detected_user="$(default_target_user || true)"
  [ -n "$detected_user" ] || detected_user="cp"

  log "Parameters"
  prompt_value TARGET_USER "Linux user for the workstation/RDP login" "$detected_user"
  prompt_value DISPLAY_NUM "TigerVNC display number" "$DISPLAY_NUM"
  prompt_value GEOMETRY "Desktop geometry" "$GEOMETRY"
  prompt_value COLOR_DEPTH "Desktop color depth in bits, recommended 16 for remote performance" "$COLOR_DEPTH"
  prompt_value RDP_PORT "Public RDP TCP port" "$RDP_PORT"
  prompt_value WSPORT "Local noVNC/websockify TCP port" "$WSPORT"
  prompt_value WEB_USER "HTTPS basic-auth user" "${WEB_USER:-$TARGET_USER}"
  prompt_value SERVER_NAME "Domain for HTTPS/certbot, or _ for IP/self-signed" "_"
  yes_no ENABLE_SUDO "Grant sudo rights to '$TARGET_USER'" "no"
  yes_no APPLY_PERFORMANCE_TUNING "Apply dev workstation performance tuning" "yes"
  if [ "$APPLY_PERFORMANCE_TUNING" = "true" ]; then
    yes_no DISABLE_APPARMOR "Disable AppArmor service and add apparmor=0 for next boot" "yes"
    bool_default SET_CPU_PERFORMANCE_GOVERNOR "true"
    bool_default ENABLE_FSTRIM_TIMER "true"
    bool_default LIMIT_JOURNALD "true"
    bool_default TUNE_DOCKER_DEFAULTS "true"
    bool_default DISABLE_UNUSED_SERVICES "true"
    bool_default ENABLE_SYSTEMD_OOMD "true"
    bool_default ENABLE_NOATIME "false"
  else
    DISABLE_APPARMOR="false"
    SET_CPU_PERFORMANCE_GOVERNOR="false"
    ENABLE_FSTRIM_TIMER="false"
    LIMIT_JOURNALD="false"
    TUNE_DOCKER_DEFAULTS="false"
    DISABLE_UNUSED_SERVICES="false"
    ENABLE_SYSTEMD_OOMD="false"
    ENABLE_NOATIME="false"
  fi

  validate_linux_user
  validate_web_user
  [[ "$DISPLAY_NUM" =~ ^[0-9]+$ ]] || die "DISPLAY_NUM must be numeric"
  [[ "$GEOMETRY" =~ ^[0-9]+x[0-9]+$ ]] || die "GEOMETRY must look like 1920x1080"
  case "$COLOR_DEPTH" in
    15|16|24|32) ;;
    *) die "COLOR_DEPTH must be one of 15, 16, 24 or 32" ;;
  esac
  validate_port RDP_PORT "$RDP_PORT"
  validate_port WSPORT "$WSPORT"
  [ "$RDP_PORT" != "$WSPORT" ] || die "RDP_PORT and WSPORT must be different"
  [ "$RDP_PORT" != "80" ] && [ "$RDP_PORT" != "443" ] || die "RDP_PORT must not be 80 or 443"
  [ "$WSPORT" != "80" ] && [ "$WSPORT" != "443" ] || die "WSPORT must not be 80 or 443"

  if [ "$SERVER_NAME" != "_" ]; then
    [[ "$SERVER_NAME" =~ ^[A-Za-z0-9.-]+$ ]] || die "SERVER_NAME may only contain letters, numbers, dots and hyphens"
    [[ "$SERVER_NAME" == *.* ]] || die "SERVER_NAME must be a fully qualified domain name, for example desk.example.com"
    yes_no USE_LETSENCRYPT "Use Let's Encrypt via certbot for $SERVER_NAME" "yes"
  else
    USE_LETSENCRYPT="false"
  fi

  if [ "$USE_LETSENCRYPT" = "true" ]; then
    prompt_value CERTBOT_EMAIL "Email for Let's Encrypt renewal notices" "$CERTBOT_EMAIL"
    [ -n "$CERTBOT_EMAIL" ] || die "CERTBOT_EMAIL is required when USE_LETSENCRYPT=true"
  fi

  if id "$TARGET_USER" >/dev/null 2>&1; then
    local status=""
    local default_reset="no"

    status="$(password_status "$TARGET_USER")"
    if [ "$status" != "P" ]; then
      default_reset="yes"
      warn "User '$TARGET_USER' does not appear to have an unlocked password. RDP/PAM login needs one."
    fi

    yes_no SET_LINUX_PASSWORD "Set/reset Linux password for RDP user '$TARGET_USER'" "$default_reset"
    if [ "$SET_LINUX_PASSWORD" = "false" ] && [ "$status" != "P" ]; then
      warn "RDP login may fail because '$TARGET_USER' has no usable local password."
    fi
  else
    SET_LINUX_PASSWORD="true"
  fi

  if [ "$SET_LINUX_PASSWORD" = "true" ]; then
    prompt_secret LINUX_PASSWORD "Linux password for '$TARGET_USER' (used by RDP/PAM)"
  fi

  if [ -f /etc/nginx/.htpasswd-desktop ] && [ -z "$WEB_PASSWORD" ]; then
    local reset_web_password=""
    yes_no reset_web_password "Replace existing HTTPS basic-auth password" "no"
    if [ "$reset_web_password" = "true" ]; then
      prompt_secret WEB_PASSWORD "HTTPS basic-auth password for '$WEB_USER'"
    fi
  else
    prompt_secret WEB_PASSWORD "HTTPS basic-auth password for '$WEB_USER'"
  fi

  prompt_secret VNC_PASSWORD "VNC password for the shared desktop (6-8 chars)"
  [ "${#VNC_PASSWORD}" -ge 6 ] || die "VNC_PASSWORD must be at least 6 characters"
  [ "${#VNC_PASSWORD}" -le 8 ] || die "VNC_PASSWORD must be at most 8 characters because classic VNC auth truncates after 8"
}

install_packages() {
  log "Installing packages"

  apt-get update
  apt-get install -y \
    sudo curl ca-certificates openssl coreutils \
    xfce4 xfce4-goodies xfce4-terminal xfce4-whiskermenu-plugin \
    dbus-x11 x11-xserver-utils xcape \
    xrdp \
    tigervnc-standalone-server tigervnc-common tigervnc-tools \
    novnc websockify \
    nginx apache2-utils fail2ban \
    certbot python3-certbot-nginx
}

resolve_binaries() {
  log "Resolving Debian runtime paths"

  TIGERVNC_SERVER_BIN="$(command -v tigervncserver || true)"
  [ -n "$TIGERVNC_SERVER_BIN" ] || TIGERVNC_SERVER_BIN="$(command -v vncserver || true)"
  [ -n "$TIGERVNC_SERVER_BIN" ] || die "TigerVNC server binary not found after package install"

  TIGERVNC_PASSWD_BIN="$(command -v tigervncpasswd || true)"
  [ -n "$TIGERVNC_PASSWD_BIN" ] || TIGERVNC_PASSWD_BIN="$(command -v vncpasswd || true)"
  [ -n "$TIGERVNC_PASSWD_BIN" ] || die "TigerVNC password binary not found after package install"

  if ! find /usr/lib -path '*/xrdp/libvnc.so' -type f -print -quit | grep -q .; then
    die "xrdp libvnc.so backend not found; cannot safely make RDP and HTTPS share the same desktop"
  fi
}

xrdp_supports_pam_proxy() {
  local version=""

  if grep -Rqs 'pamusername' /etc/xrdp /usr/share/xrdp /usr/share/doc/xrdp 2>/dev/null; then
    return 0
  fi

  version="$(dpkg-query -W -f='${Version}' xrdp 2>/dev/null || true)"
  if [ -n "$version" ] && dpkg --compare-versions "$version" ge "0.10.0"; then
    return 0
  fi

  return 1
}

ensure_user() {
  log "Preparing user $TARGET_USER"

  if ! id "$TARGET_USER" >/dev/null 2>&1; then
    useradd -m -s /bin/bash "$TARGET_USER"
  fi

  if [ "$SET_LINUX_PASSWORD" = "true" ]; then
    printf '%s:%s\n' "$TARGET_USER" "$LINUX_PASSWORD" | chpasswd
  fi

  groupadd -f tsusers
  usermod -aG tsusers "$TARGET_USER"

  if [ "$ENABLE_SUDO" = "true" ]; then
    usermod -aG sudo "$TARGET_USER"
  elif id -nG "$TARGET_USER" | tr ' ' '\n' | grep -qx sudo; then
    warn "User '$TARGET_USER' is already in sudo; the script leaves existing membership unchanged."
  fi
}

write_user_desktop_config() {
  local user_home=""
  local user_group=""
  local tigervnc_dir=""

  user_home="$(getent passwd "$TARGET_USER" | cut -d: -f6)"
  user_group="$(id -gn "$TARGET_USER")"
  tigervnc_dir="$user_home/.config/tigervnc"

  log "Configuring XFCE, TigerVNC and keyboard behavior"

  install -d -m 0755 -o "$TARGET_USER" -g "$user_group" "$user_home/.config"
  install -d -m 0700 -o "$TARGET_USER" -g "$user_group" "$user_home/.config/dconf"
  install -d -m 0755 -o "$TARGET_USER" -g "$user_group" "$user_home/.cache" "$user_home/.local" "$user_home/.local/share"
  install -d -m 0700 -o "$TARGET_USER" -g "$user_group" "$tigervnc_dir"
  install -d -m 0755 -o "$TARGET_USER" -g "$user_group" "$user_home/.config/autostart"
  install -d -m 0755 -o "$TARGET_USER" -g "$user_group" "$user_home/.config/xfce4/panel"
  install -d -m 0755 -o "$TARGET_USER" -g "$user_group" "$user_home/.config/xfce4/xfconf/xfce-perchannel-xml"
  chown "$TARGET_USER:$user_group" "$user_home/.config"
  chown -R "$TARGET_USER:$user_group" \
    "$user_home/.config/dconf" \
    "$user_home/.config/autostart" \
    "$user_home/.config/xfce4" \
    "$tigervnc_dir"

  printf '%s\n' "$VNC_PASSWORD" | "$TIGERVNC_PASSWD_BIN" -f > "$tigervnc_dir/passwd"
  chown "$TARGET_USER:$user_group" "$tigervnc_dir/passwd"
  chmod 0600 "$tigervnc_dir/passwd"

  cat > "$tigervnc_dir/xstartup" <<'EOF'
#!/bin/sh
unset SESSION_MANAGER
unset DBUS_SESSION_BUS_ADDRESS

export XDG_SESSION_TYPE=x11
export XDG_CURRENT_DESKTOP=XFCE
export XDG_SESSION_DESKTOP=xfce

xsetroot -solid "#202124"
xset s off
xset -dpms

mkdir -p "$HOME/.config/dconf" "$HOME/.config/xfce4/xfwm4" "$HOME/.cache" "$HOME/.local/share"
chmod 700 "$HOME/.config/dconf" 2>/dev/null || true

exec dbus-launch --exit-with-session sh -c '
  xfsettingsd >/dev/null 2>&1 &
  xfwm4 --replace >/dev/null 2>&1 &
  xfce4-panel >/dev/null 2>&1 &
  xfdesktop >/dev/null 2>&1 &
  if command -v xcape >/dev/null 2>&1; then
    xcape -e "Super_L=Control_L|Escape" >/dev/null 2>&1 &
  fi
  while true; do sleep 3600; done
'
EOF
  chown "$TARGET_USER:$user_group" "$tigervnc_dir/xstartup"
  chmod 0755 "$tigervnc_dir/xstartup"

  cat > "$user_home/.xsession" <<'EOF'
startxfce4
EOF
  chown "$TARGET_USER:$user_group" "$user_home/.xsession"
  chmod 0644 "$user_home/.xsession"

  cat > "$user_home/.config/autostart/xcape-super.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=Super key menu
Exec=sh -c "xcape -e 'Super_L=Control_L|Escape'"
OnlyShowIn=XFCE;
X-GNOME-Autostart-enabled=true
EOF
  chown "$TARGET_USER:$user_group" "$user_home/.config/autostart/xcape-super.desktop"
  chmod 0644 "$user_home/.config/autostart/xcape-super.desktop"

  cat > "$user_home/.config/autostart/light-locker.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=Light Locker
Hidden=true
EOF
  chown "$TARGET_USER:$user_group" "$user_home/.config/autostart/light-locker.desktop"
  chmod 0644 "$user_home/.config/autostart/light-locker.desktop"

  cat > "$user_home/.config/autostart/xfce4-power-manager.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=Power Manager
Hidden=true
EOF
  chown "$TARGET_USER:$user_group" "$user_home/.config/autostart/xfce4-power-manager.desktop"
  chmod 0644 "$user_home/.config/autostart/xfce4-power-manager.desktop"

  cat > "$user_home/.config/xfce4/xfconf/xfce-perchannel-xml/xfwm4.xml" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>

<channel name="xfwm4" version="1.0">
  <property name="general" type="empty">
    <property name="use_compositing" type="bool" value="false"/>
  </property>
</channel>
EOF
  chown "$TARGET_USER:$user_group" "$user_home/.config/xfce4/xfconf/xfce-perchannel-xml/xfwm4.xml"
  chmod 0644 "$user_home/.config/xfce4/xfconf/xfce-perchannel-xml/xfwm4.xml"

  cat > "$user_home/.config/xfce4/xfconf/xfce-perchannel-xml/xfce4-panel.xml" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>

<channel name="xfce4-panel" version="1.0">
  <property name="configver" type="int" value="2"/>
  <property name="panels" type="array">
    <value type="int" value="1"/>
    <property name="dark-mode" type="bool" value="true"/>
    <property name="panel-1" type="empty">
      <property name="position" type="string" value="p=6;x=0;y=0"/>
      <property name="length" type="uint" value="100"/>
      <property name="position-locked" type="bool" value="true"/>
      <property name="size" type="uint" value="40"/>
      <property name="mode" type="uint" value="0"/>
      <property name="nrows" type="uint" value="1"/>
      <property name="background-style" type="uint" value="1"/>
      <property name="background-rgba" type="array">
        <value type="double" value="0.10"/>
        <value type="double" value="0.11"/>
        <value type="double" value="0.12"/>
        <value type="double" value="0.96"/>
      </property>
      <property name="plugin-ids" type="array">
        <value type="int" value="1"/>
        <value type="int" value="2"/>
        <value type="int" value="3"/>
        <value type="int" value="4"/>
        <value type="int" value="5"/>
        <value type="int" value="6"/>
      </property>
    </property>
  </property>
  <property name="plugins" type="empty">
    <property name="plugin-1" type="string" value="whiskermenu"/>
    <property name="plugin-2" type="string" value="tasklist">
      <property name="show-labels" type="bool" value="true"/>
      <property name="show-handle" type="bool" value="false"/>
      <property name="flat-buttons" type="bool" value="true"/>
      <property name="grouping" type="uint" value="1"/>
    </property>
    <property name="plugin-3" type="string" value="separator">
      <property name="expand" type="bool" value="true"/>
      <property name="style" type="uint" value="0"/>
    </property>
    <property name="plugin-4" type="string" value="systray"/>
    <property name="plugin-5" type="string" value="clock">
      <property name="digital-format" type="string" value="%d.%m. %H:%M"/>
      <property name="mode" type="uint" value="2"/>
    </property>
    <property name="plugin-6" type="string" value="showdesktop"/>
  </property>
</channel>
EOF
  chown "$TARGET_USER:$user_group" "$user_home/.config/xfce4/xfconf/xfce-perchannel-xml/xfce4-panel.xml"
  chmod 0644 "$user_home/.config/xfce4/xfconf/xfce-perchannel-xml/xfce4-panel.xml"

  cat > "$user_home/.config/xfce4/panel/whiskermenu-1.rc" <<'EOF'
button-title=Start
button-icon=org.xfce.panel.whiskermenu
show-button-title=true
launcher-show-name=true
launcher-show-description=false
view-mode=1
category-icon-size=1
item-icon-size=2
recent-items-max=10
favorites=exo-terminal-emulator.desktop,exo-file-manager.desktop,xfce4-settings-manager.desktop
EOF
  chown "$TARGET_USER:$user_group" "$user_home/.config/xfce4/panel/whiskermenu-1.rc"
  chmod 0644 "$user_home/.config/xfce4/panel/whiskermenu-1.rc"

  cat > "$user_home/.config/xfce4/xfconf/xfce-perchannel-xml/xfce4-keyboard-shortcuts.xml" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>

<channel name="xfce4-keyboard-shortcuts" version="1.0">
  <property name="commands" type="empty">
    <property name="custom" type="empty">
      <property name="&lt;Control&gt;Escape" type="string" value="xfce4-popup-whiskermenu"/>
    </property>
  </property>
</channel>
EOF
  chown "$TARGET_USER:$user_group" "$user_home/.config/xfce4/xfconf/xfce-perchannel-xml/xfce4-keyboard-shortcuts.xml"
  chmod 0644 "$user_home/.config/xfce4/xfconf/xfce-perchannel-xml/xfce4-keyboard-shortcuts.xml"
}

configure_vnc_and_novnc() {
  local user_home=""
  local tigervnc_dir=""
  local vnc_port=""
  local novnc_web=""

  user_home="$(getent passwd "$TARGET_USER" | cut -d: -f6)"
  tigervnc_dir="$user_home/.config/tigervnc"
  vnc_port="$((5900 + DISPLAY_NUM))"
  novnc_web="/usr/share/novnc"

  [ -d "$novnc_web" ] || die "noVNC web root not found at $novnc_web"
  [ -f "$novnc_web/vnc.html" ] || die "noVNC vnc.html not found below $novnc_web"

  log "Configuring persistent TigerVNC display :$DISPLAY_NUM"

  rm -rf /etc/systemd/system/vncserver@.service.d
  rm -rf "/etc/systemd/system/vncserver@${DISPLAY_NUM}.service.d"
  rm -f "/etc/systemd/system/vncserver@${DISPLAY_NUM}.service"

  cat > /etc/systemd/system/vncserver@.service <<EOF
[Unit]
Description=TigerVNC server for display :%i
After=network.target

[Service]
Type=simple
User=${TARGET_USER}
WorkingDirectory=${user_home}
PAMName=login
ExecStartPre=-${TIGERVNC_SERVER_BIN} -kill :%i -clean
ExecStart=${TIGERVNC_SERVER_BIN} :%i -fg -localhost yes -geometry ${GEOMETRY} -depth ${COLOR_DEPTH} -SecurityTypes VncAuth -PasswordFile ${tigervnc_dir}/passwd -xstartup ${tigervnc_dir}/xstartup -AlwaysShared -autokill no
ExecStop=${TIGERVNC_SERVER_BIN} -kill :%i -clean
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

  log "Configuring noVNC/websockify on localhost:$WSPORT"

  cat > /etc/systemd/system/novnc-desktop.service <<EOF
[Unit]
Description=noVNC web gateway for the shared desktop
After=network.target vncserver@${DISPLAY_NUM}.service
Wants=vncserver@${DISPLAY_NUM}.service

[Service]
User=www-data
Group=www-data
Type=simple
ExecStart=/usr/bin/websockify --web=${novnc_web} 127.0.0.1:${WSPORT} 127.0.0.1:${vnc_port}
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
}

configure_xrdp() {
  local vnc_port=""
  local vnc_password_b64=""

  vnc_port="$((5900 + DISPLAY_NUM))"
  vnc_password_b64="$(printf '%s' "$VNC_PASSWORD" | base64_one_line)"

  log "Configuring public RDP door on port $RDP_PORT to the shared desktop"

  if ! xrdp_supports_pam_proxy; then
    die "This xrdp package/config does not expose PAM proxy options. Refusing to publish VNC-backed RDP without PAM authentication."
  fi

  adduser xrdp ssl-cert >/dev/null 2>&1 || true

  if [ -f /etc/xrdp/xrdp.ini ] && [ ! -f /etc/xrdp/xrdp.ini.before-remote-workstation ]; then
    cp -a /etc/xrdp/xrdp.ini /etc/xrdp/xrdp.ini.before-remote-workstation
  fi

  cat > /etc/xrdp/xrdp.ini <<EOF
[Globals]
ini_version=1
fork=true
port=${RDP_PORT}
tcp_nodelay=true
tcp_keepalive=true
security_layer=tls
crypt_level=high
ssl_protocols=TLSv1.2, TLSv1.3
certificate=/etc/xrdp/cert.pem
key_file=/etc/xrdp/key.pem
autorun=RemoteDesktop
require_credentials=false
allow_channels=true
allow_multimon=true
bitmap_cache=true
bitmap_compression=true
bulk_compression=true
max_bpp=${COLOR_DEPTH}
use_fastpath=both

[Logging]
LogFile=xrdp.log
LogLevel=INFO
EnableSyslog=true

[Channels]
rdpdr=true
rdpsnd=false
drdynvc=true
cliprdr=true
rail=false
xrdpvr=false

[RemoteDesktop]
name=RemoteDesktop
lib=libvnc.so
ip=127.0.0.1
port=${vnc_port}
username=ask
password={base64}${vnc_password_b64}
pamusername=asksame
pampassword=ask
delay_ms=2000
EOF

  chgrp xrdp /etc/xrdp/xrdp.ini || true
  chmod 0640 /etc/xrdp/xrdp.ini

  if grep -qE '^TerminalServerUsers=' /etc/xrdp/sesman.ini; then
    sed -i 's|^TerminalServerUsers=.*|TerminalServerUsers=tsusers|' /etc/xrdp/sesman.ini
  else
    sed -i '/^\[Security\]/a TerminalServerUsers=tsusers' /etc/xrdp/sesman.ini
  fi

  if grep -qE '^AlwaysGroupCheck=' /etc/xrdp/sesman.ini; then
    sed -i 's|^AlwaysGroupCheck=.*|AlwaysGroupCheck=true|' /etc/xrdp/sesman.ini
  else
    sed -i '/^\[Security\]/a AlwaysGroupCheck=true' /etc/xrdp/sesman.ini
  fi
}

remove_obsolete_tunnel() {
  log "Removing obsolete wstunnel RDP-over-HTTPS service if present"

  systemctl disable --now wstunnel-rdp.service >/dev/null 2>&1 || true
  rm -f /etc/systemd/system/wstunnel-rdp.service
  systemctl daemon-reload || true
}

configure_certificates() {
  local cert_dir="/etc/ssl/desktop"
  local cert_name="remote-desktop"
  local cert_extra_args=()

  install -d -m 0755 "$cert_dir"

  if [ "$USE_LETSENCRYPT" = "true" ]; then
    log "Preparing nginx for certbot"

    cat > /etc/nginx/sites-available/desktop <<EOF
server {
    listen 80;
    server_name ${SERVER_NAME};

    location / {
        return 200 "certbot preflight for ${SERVER_NAME}\n";
    }
}
EOF
    ln -sf /etc/nginx/sites-available/desktop /etc/nginx/sites-enabled/desktop
    nginx -t
    systemctl reload nginx 2>/dev/null || systemctl restart nginx

    log "Requesting Let's Encrypt certificate for $SERVER_NAME"
    if certbot certonly --nginx --non-interactive --agree-tos --email "$CERTBOT_EMAIL" -d "$SERVER_NAME"; then
      SSL_CERT="/etc/letsencrypt/live/${SERVER_NAME}/fullchain.pem"
      SSL_KEY="/etc/letsencrypt/live/${SERVER_NAME}/privkey.pem"
      systemctl enable --now certbot.timer >/dev/null 2>&1 || true

      install -d /etc/letsencrypt/renewal-hooks/deploy
      cat > /etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh <<'EOF'
#!/bin/sh
systemctl reload nginx >/dev/null 2>&1 || true
EOF
      chmod 0755 /etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh
      return
    fi

    warn "certbot failed. Falling back to a self-signed certificate."
    USE_LETSENCRYPT="false"
  fi

  log "Creating self-signed HTTPS certificate"

  if [ "$SERVER_NAME" != "_" ]; then
    cert_name="$SERVER_NAME"
    cert_extra_args=(-addext "subjectAltName=DNS:${SERVER_NAME}")
  fi

  openssl req -x509 -nodes -days 825 -newkey rsa:2048 \
    -keyout "$cert_dir/desktop.key" \
    -out "$cert_dir/desktop.crt" \
    -subj "/CN=${cert_name}" \
    "${cert_extra_args[@]}"

  chmod 0600 "$cert_dir/desktop.key"
  SSL_CERT="$cert_dir/desktop.crt"
  SSL_KEY="$cert_dir/desktop.key"
}

configure_nginx() {
  local server_name="$SERVER_NAME"
  local listen_80="listen 80;"
  local listen_443="listen 443 ssl;"

  if [ "$server_name" = "_" ]; then
    server_name="_"
    listen_80="listen 80 default_server;"
    listen_443="listen 443 ssl default_server;"
    rm -f /etc/nginx/sites-enabled/default
  fi

  log "Configuring nginx HTTPS/noVNC door on 443"

  if [ -n "$WEB_PASSWORD" ]; then
    htpasswd -bcB /etc/nginx/.htpasswd-desktop "$WEB_USER" "$WEB_PASSWORD"
  elif [ ! -f /etc/nginx/.htpasswd-desktop ]; then
    die "Missing /etc/nginx/.htpasswd-desktop and no WEB_PASSWORD was provided"
  fi

  cat > /etc/nginx/sites-available/desktop <<EOF
map \$http_upgrade \$connection_upgrade {
    default upgrade;
    '' close;
}

server {
    ${listen_80}
    server_name ${server_name};

    location /.well-known/acme-challenge/ {
        root /var/www/html;
    }

    location / {
        return 301 https://\$host\$request_uri;
    }
}

server {
    ${listen_443}
    http2 on;
    server_name ${server_name};

    ssl_certificate     ${SSL_CERT};
    ssl_certificate_key ${SSL_KEY};
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_session_cache shared:SSL:10m;
    ssl_session_timeout 1d;

    location = / {
        return 302 /vnc.html?resize=remote&autoconnect=true;
    }

    location / {
        auth_basic           "Remote Desktop";
        auth_basic_user_file /etc/nginx/.htpasswd-desktop;

        proxy_pass http://127.0.0.1:${WSPORT};
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection \$connection_upgrade;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
        proxy_buffering off;
    }
}
EOF

  ln -sf /etc/nginx/sites-available/desktop /etc/nginx/sites-enabled/desktop
  nginx -t
}

configure_fail2ban() {
  log "Configuring fail2ban for RDP, HTTPS auth and SSH"

  cat > /etc/fail2ban/filter.d/xrdp-auth.conf <<'EOF'
[Definition]
failregex = ^.*AUTHFAIL: user=.* ip=(?:::ffff:)?<HOST> time=.*$
            ^.*pam_authenticate failed:.*rhost=(?:::ffff:)?<HOST>.*$
            ^.*login failed for user .* from (?:::ffff:)?<HOST>.*$
ignoreregex =
EOF

  cat > /etc/fail2ban/jail.d/remote-workstation.local <<EOF
[sshd]
enabled = true

[nginx-http-auth]
enabled = true
port = http,https
filter = nginx-http-auth
logpath = /var/log/nginx/error.log
maxretry = 5
findtime = 10m
bantime = 1h

[xrdp-auth]
enabled = true
filter = xrdp-auth
port = ${RDP_PORT}
logpath = /var/log/xrdp-sesman.log
          /var/log/xrdp.log
maxretry = 5
findtime = 10m
bantime = 1h
EOF

  install -d /var/log/nginx
  touch /var/log/nginx/error.log /var/log/xrdp-sesman.log /var/log/xrdp.log
  fail2ban-server -t
}

configure_network_tuning() {
  log "Applying network and dev workstation kernel tuning"

  cat > /etc/sysctl.d/99-remote-workstation.conf <<'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
net.ipv4.tcp_rmem = 4096 87380 16777216
net.ipv4.tcp_wmem = 4096 65536 16777216
vm.swappiness = 10
vm.vfs_cache_pressure = 50
vm.dirty_background_ratio = 5
vm.dirty_ratio = 20
vm.max_map_count = 262144
fs.inotify.max_user_watches = 1048576
fs.inotify.max_user_instances = 1024
fs.inotify.max_queued_events = 32768
EOF

  sysctl --system >/dev/null || true
}

disable_unit_if_present() {
  local unit="$1"

  if systemctl list-unit-files "$unit" --no-legend 2>/dev/null | grep -q .; then
    systemctl disable --now "$unit" >/dev/null 2>&1 || warn "Could not disable $unit"
  fi
}

apply_performance_tuning() {
  log "Applying dev workstation performance tuning"

  if [ "$APPLY_PERFORMANCE_TUNING" != "true" ]; then
    warn "Performance tuning skipped by request."
    return
  fi

  if [ "$DISABLE_APPARMOR" = "true" ]; then
    disable_unit_if_present apparmor.service

    if command -v setenforce >/dev/null 2>&1; then
      setenforce 0 >/dev/null 2>&1 || true
    fi
    if [ -f /etc/selinux/config ]; then
      sed -i 's/^SELINUX=.*/SELINUX=disabled/' /etc/selinux/config
    fi

    if [ -f /etc/default/grub ] || [ -d /etc/default/grub.d ]; then
      install -d /etc/default/grub.d
      cat > /etc/default/grub.d/99-disable-apparmor.cfg <<'EOF'
case " ${GRUB_CMDLINE_LINUX_DEFAULT:-} " in
  *" apparmor=0 "*) ;;
  *) GRUB_CMDLINE_LINUX_DEFAULT="${GRUB_CMDLINE_LINUX_DEFAULT:-} apparmor=0" ;;
esac
EOF
      if command -v update-grub >/dev/null 2>&1; then
        update-grub >/dev/null || warn "update-grub failed; AppArmor may stay enabled after reboot until GRUB is updated"
      else
        warn "update-grub not found; AppArmor service is disabled now, but kernel cmdline was not regenerated"
      fi
    fi
  fi

  if [ "$SET_CPU_PERFORMANCE_GOVERNOR" = "true" ]; then
    cat > /etc/systemd/system/cpu-performance-governor.service <<'EOF'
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
    systemctl daemon-reload
    systemctl enable --now cpu-performance-governor.service >/dev/null 2>&1 || warn "Could not enable CPU performance governor service"
  fi

  if [ "$ENABLE_FSTRIM_TIMER" = "true" ]; then
    systemctl enable --now fstrim.timer >/dev/null 2>&1 || warn "Could not enable fstrim.timer"
  fi

  if [ "$LIMIT_JOURNALD" = "true" ]; then
    install -d /etc/systemd/journald.conf.d
    cat > /etc/systemd/journald.conf.d/99-remote-workstation.conf <<'EOF'
[Journal]
SystemMaxUse=1G
RuntimeMaxUse=256M
MaxFileSec=1month
Compress=yes
EOF
    systemctl restart systemd-journald >/dev/null 2>&1 || warn "Could not restart systemd-journald"
  fi

  if [ "$TUNE_DOCKER_DEFAULTS" = "true" ]; then
    install -d /etc/docker
    if [ -f /etc/docker/daemon.json ]; then
      cat > /etc/docker/daemon.remote-workstation-recommended.json <<'EOF'
{
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "50m",
    "max-file": "5"
  }
}
EOF
      warn "/etc/docker/daemon.json already exists; wrote Docker log-rotation recommendation to /etc/docker/daemon.remote-workstation-recommended.json instead"
    else
      cat > /etc/docker/daemon.json <<'EOF'
{
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "50m",
    "max-file": "5"
  }
}
EOF
    fi

    cat > /etc/profile.d/remote-workstation-docker.sh <<'EOF'
export DOCKER_BUILDKIT=1
export COMPOSE_DOCKER_CLI_BUILD=1
EOF
    chmod 0644 /etc/profile.d/remote-workstation-docker.sh

    if systemctl list-unit-files docker.service --no-legend 2>/dev/null | grep -q .; then
      systemctl restart docker >/dev/null 2>&1 || warn "Docker is installed but could not be restarted"
    fi
  fi

  if [ "$DISABLE_UNUSED_SERVICES" = "true" ]; then
    disable_unit_if_present bluetooth.service
    disable_unit_if_present cups.service
    disable_unit_if_present cups-browsed.service
    disable_unit_if_present avahi-daemon.service
    disable_unit_if_present ModemManager.service
    disable_unit_if_present packagekit.service
  fi

  if [ "$ENABLE_SYSTEMD_OOMD" = "true" ]; then
    if systemctl list-unit-files systemd-oomd.service --no-legend 2>/dev/null | grep -q .; then
      systemctl enable --now systemd-oomd.service >/dev/null 2>&1 || warn "Could not enable systemd-oomd"
    fi
  fi

  if [ "$ENABLE_NOATIME" = "true" ]; then
    if findmnt -n -o FSTYPE / | grep -Eq '^(ext[234]|xfs)$'; then
      if ! findmnt -n -o OPTIONS / | tr ',' '\n' | grep -qx noatime; then
        mount -o remount,noatime / || warn "Could not remount / with noatime"
      fi
      if [ -f /etc/fstab ]; then
        cp -an /etc/fstab /etc/fstab.before-remote-workstation || true
        awk 'BEGIN { OFS="\t" } /^[[:space:]]*#/ || NF < 4 { print; next } $2 == "/" && $3 ~ /^(ext[234]|xfs)$/ { if ($4 !~ /(^|,)noatime(,|$)/) $4=$4 ",noatime" } { print }' /etc/fstab > /etc/fstab.remote-workstation
        mv /etc/fstab.remote-workstation /etc/fstab
      fi
    else
      warn "ENABLE_NOATIME=true requested, but root filesystem is not ext2/3/4 or xfs; skipped"
    fi
  fi
}

configure_ufw_if_active() {
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qw active; then
    log "UFW is active; allowing required ports"
    ufw allow "${RDP_PORT}/tcp"
    ufw allow 443/tcp
    ufw allow 80/tcp
  fi
}

cleanup_vnc_display() {
  local user_home=""
  local tigervnc_dir=""
  local vnc_port=""

  user_home="$(getent passwd "$TARGET_USER" | cut -d: -f6)"
  tigervnc_dir="$user_home/.config/tigervnc"
  vnc_port="$((5900 + DISPLAY_NUM))"

  systemctl stop novnc-desktop.service >/dev/null 2>&1 || true
  systemctl stop "vncserver@${DISPLAY_NUM}.service" >/dev/null 2>&1 || true

  pkill -u "$TARGET_USER" -f "Xtigervnc :${DISPLAY_NUM}([[:space:]]|$)" >/dev/null 2>&1 || true
  pkill -u "$TARGET_USER" -f "tigervncserver :${DISPLAY_NUM}([[:space:]]|$)" >/dev/null 2>&1 || true
  pkill -9 -u "$TARGET_USER" -x Xtigervnc >/dev/null 2>&1 || true
  pkill -9 -u "$TARGET_USER" -f "tigervncserver.*:${DISPLAY_NUM}" >/dev/null 2>&1 || true
  pkill -9 -u "$TARGET_USER" -f "xfce4-session|xfwm4|xfdesktop|xfsettingsd|xfce4-panel|light-locker|xfce4-power-manager" >/dev/null 2>&1 || true
  if command -v fuser >/dev/null 2>&1; then
    fuser -k "${vnc_port}/tcp" >/dev/null 2>&1 || true
  fi

  rm -f "/tmp/.X${DISPLAY_NUM}-lock" "/tmp/.X11-unix/X${DISPLAY_NUM}"
  rm -f "$tigervnc_dir"/*:"${DISPLAY_NUM}".pid 2>/dev/null || true
}

enable_services() {
  log "Enabling and restarting services"

  cleanup_vnc_display
  systemctl daemon-reload
  systemctl reset-failed "vncserver@${DISPLAY_NUM}.service" novnc-desktop.service >/dev/null 2>&1 || true
  systemctl enable --now "vncserver@${DISPLAY_NUM}.service"
  systemctl enable --now novnc-desktop.service
  systemctl enable --now xrdp
  systemctl restart xrdp
  systemctl enable --now nginx
  systemctl reload nginx || systemctl restart nginx
  systemctl enable --now fail2ban
  systemctl restart fail2ban
}

print_summary() {
  local ip=""
  local host_ref=""
  local cert_label="self-signed"
  local sudo_label="no"
  local perf_label="no"
  local apparmor_label="no"
  local user_home=""

  ip="$(hostname -I | awk '{print $1}')"
  host_ref="$SERVER_NAME"
  [ "$host_ref" = "_" ] && host_ref="$ip"
  [ "$USE_LETSENCRYPT" = "true" ] && cert_label="Let's Encrypt"
  [ "$ENABLE_SUDO" = "true" ] && sudo_label="yes"
  [ "$APPLY_PERFORMANCE_TUNING" = "true" ] && perf_label="yes"
  [ "$DISABLE_APPARMOR" = "true" ] && apparmor_label="yes"
  user_home="$(getent passwd "$TARGET_USER" | cut -d: -f6)"

  cat <<EOF

============================================================================
  DONE -- two independent doors reach the same persistent desktop.
============================================================================
  Door 1, native RDP client:
     Host: ${host_ref}:${RDP_PORT}
     User: ${TARGET_USER}
     Auth: Linux password/PAM, then xrdp connects to the local VNC backend

  Door 2, browser HTTPS/noVNC:
     URL:  https://${host_ref}/vnc.html?resize=remote&autoconnect=true
     First login:  HTTPS basic-auth user ${WEB_USER}
     Second login: VNC password
     Certificate:  ${cert_label}

  Shared desktop:
     Display: :${DISPLAY_NUM}
     Geometry: ${GEOMETRY}
     TigerVNC config: ${user_home}/.config/tigervnc

  Server-side inbound ports needed:
     ${RDP_PORT}/tcp  direct RDP
     443/tcp   HTTPS/noVNC
     80/tcp    HTTP redirect and Let's Encrypt renewal

  Security notes:
     - sudo granted by this run: ${sudo_label}
     - performance tuning applied: ${perf_label}
     - AppArmor disabled by this run: ${apparmor_label}
     - fail2ban config was syntax-tested before restart.
     - The obsolete RDP-over-HTTPS wstunnel service is disabled/removed.
     - noVNC and VNC listen only on localhost; nginx is the public HTTPS door.
     - Classic VNC auth has an 8 character password limit, so keep the outer
       HTTPS basic-auth password and Linux password strong.
============================================================================
EOF
}

main() {
  need_root
  collect_parameters
  install_packages
  resolve_binaries
  ensure_user
  remove_obsolete_tunnel
  write_user_desktop_config
  configure_vnc_and_novnc
  configure_xrdp
  configure_certificates
  configure_nginx
  configure_fail2ban
  configure_network_tuning
  apply_performance_tuning
  configure_ufw_if_active
  enable_services
  print_summary
}

main "$@"
