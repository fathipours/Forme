#!/usr/bin/env bash
set -euo pipefail

# ===== Defaults (editable) =====
DNS1="${DNS1:-1.1.1.1}"
DNS2="${DNS2:-1.0.0.1}"
SWAP_GB="${SWAP_GB:-2}"            # 0 = skip
SWAPPINESS="${SWAPPINESS:-10}"

QDISC="${QDISC:-fq}"               # fq / fq_codel / cake(if available)
CC="${CC:-bbr}"                    # bbr / cubic / hybla
TCP_FASTOPEN="${TCP_FASTOPEN:-3}"

ADD_GITHUB_HOSTS="${ADD_GITHUB_HOSTS:-0}" # 1 = pin github/raw IPs (not recommended long-term)
APPLY_MSS_CLAMP="${APPLY_MSS_CLAMP:-1}"   # 1 = enable MSS clamp rules (recommended)
MSS_VALUE="${MSS_VALUE:-1360}"            # safe-ish baseline
OPEN_BBR_CHECK="${OPEN_BBR_CHECK:-1}"

XRAY_SERVICE_CANDIDATES=("xray" "xray.service" "Xray" "v2ray" "v2ray.service")

# ===== Helpers =====
log(){ echo -e "\n\033[1;32m[+] $*\033[0m"; }
warn(){ echo -e "\033[1;33m[!] $*\033[0m"; }
die(){ echo -e "\033[1;31m[x] $*\033[0m"; exit 1; }

need_root(){ [[ $EUID -eq 0 ]] || die "Run as root: sudo bash $0"; }
is_debian_like(){ [[ -f /etc/debian_version ]] && command -v apt >/dev/null 2>&1; }

backup_file(){
  local f="$1"
  [[ -f "$f" ]] || return 0
  local ts; ts="$(date +%F_%H%M%S)"
  cp -a "$f" "${f}.bak.${ts}"
}

detect_iface(){
  ip route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}'
}

sysctl_set(){
  local k="$1" v="$2"
  grep -qE "^${k}\s*=" /etc/sysctl.d/99-xray-tune.conf 2>/dev/null \
    && sed -i "s|^${k}\s*=.*|${k} = ${v}|" /etc/sysctl.d/99-xray-tune.conf \
    || echo "${k} = ${v}" >> /etc/sysctl.d/99-xray-tune.conf
}

check_qdisc_support(){
  local q="$1"
  tc qdisc add dev lo root "$q" >/dev/null 2>&1 && tc qdisc del dev lo root >/dev/null 2>&1
}

apply_qdisc_runtime(){
  local iface; iface="$(detect_iface || true)"
  [[ -n "${iface}" ]] || { warn "Could not detect main interface; skipping tc qdisc."; return 0; }

  if check_qdisc_support "$QDISC"; then
    log "Applying qdisc=$QDISC on $iface"
    tc qdisc del dev "$iface" root >/dev/null 2>&1 || true
    tc qdisc add dev "$iface" root "$QDISC"
  else
    warn "QDISC=$QDISC not supported. Falling back to fq."
    QDISC="fq"
    sysctl_set "net.core.default_qdisc" "fq"
    sysctl --system >/dev/null
    tc qdisc del dev "$iface" root >/dev/null 2>&1 || true
    tc qdisc add dev "$iface" root fq || true
  fi
}

detect_xray_service(){
  for s in "${XRAY_SERVICE_CANDIDATES[@]}"; do
    if systemctl list-unit-files | awk '{print $1}' | grep -qx "$s"; then
      echo "$s"; return 0
    fi
  done
  for s in "${XRAY_SERVICE_CANDIDATES[@]}"; do
    if systemctl status "$s" >/dev/null 2>&1; then
      echo "$s"; return 0
    fi
  done
  echo ""
}

pause(){ read -r -p "Enter to continue... " _; }

iptables_persistent_installed(){
  dpkg -s iptables-persistent >/dev/null 2>&1
}

install_iptables_persistent(){
  log "Installing iptables-persistent (and netfilter-persistent)"
  export DEBIAN_FRONTEND=noninteractive
  # Preseed to avoid interactive prompt
  echo iptables-persistent iptables-persistent/autosave_v4 boolean true | debconf-set-selections
  echo iptables-persistent iptables-persistent/autosave_v6 boolean true | debconf-set-selections
  apt-get update -y
  apt-get install -y iptables-persistent netfilter-persistent
}

save_iptables_rules(){
  log "Saving current iptables rules (v4/v6) via netfilter-persistent"
  if ! iptables_persistent_installed; then
    warn "iptables-persistent not installed. Install it first (menu option)."
    return 0
  fi
  netfilter-persistent save
  systemctl enable netfilter-persistent >/dev/null 2>&1 || true
  systemctl restart netfilter-persistent >/dev/null 2>&1 || true
  log "Saved to: /etc/iptables/rules.v4 and /etc/iptables/rules.v6"
}

# ===== Actions =====
action_update_upgrade(){
  log "APT update/upgrade + cleanup"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -y
  apt-get upgrade -y
  apt-get autoremove -y
  apt-get autoclean -y
}

action_install_tools(){
  log "Installing tools"
  apt-get install -y \
    curl wget git jq ca-certificates gnupg lsb-release \
    htop nload nethogs iftop \
    iperf3 mtr-tiny dnsutils \
    unzip tar \
    chrony haveged \
    net-tools iproute2 iptables nftables \
    conntrack \
    tmux
}

action_dns(){
  log "Setting DNS to ${DNS1}, ${DNS2}"
  if systemctl is-active --quiet systemd-resolved 2>/dev/null; then
    mkdir -p /etc/systemd/resolved.conf.d
    cat >/etc/systemd/resolved.conf.d/99-xray-tune.conf <<EOF
[Resolve]
DNS=${DNS1} ${DNS2}
FallbackDNS=8.8.8.8 8.8.4.4
DNSStubListener=yes
EOF
    systemctl restart systemd-resolved
  else
    backup_file /etc/resolv.conf
    cat >/etc/resolv.conf <<EOF
nameserver ${DNS1}
nameserver ${DNS2}
EOF
  fi
}

action_github_hosts(){
  [[ "$ADD_GITHUB_HOSTS" == "1" ]] || { warn "ADD_GITHUB_HOSTS=0 (skipping)"; return 0; }
  log "Adding optional GitHub/Raw hosts entries (best-effort)"
  backup_file /etc/hosts
  for h in github.com raw.githubusercontent.com; do
    ip4="$(getent ahostsv4 "$h" | awk '{print $1; exit}' || true)"
    if [[ -n "${ip4}" ]]; then
      grep -qE "^\s*${ip4}\s+${h}\s*$" /etc/hosts || echo "${ip4} ${h}" >> /etc/hosts
    else
      warn "Could not resolve ${h} (skipping hosts pin)."
    fi
  done
}

action_swap(){
  [[ "$SWAP_GB" != "0" ]] || { warn "SWAP_GB=0, skipping swap."; return 0; }
  if swapon --show | grep -q '^/swapfile'; then
    log "Swap already exists at /swapfile (skipping)"
    return 0
  fi
  log "Creating swap: ${SWAP_GB}G"
  fallocate -l "${SWAP_GB}G" /swapfile || dd if=/dev/zero of=/swapfile bs=1M count=$((SWAP_GB*1024))
  chmod 600 /swapfile
  mkswap /swapfile
  swapon /swapfile
  grep -q '^/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
  sysctl_set "vm.swappiness" "$SWAPPINESS"
  sysctl --system >/dev/null
}

action_sysctl_xray(){
  log "Writing sysctl tuning for Xray (/etc/sysctl.d/99-xray-tune.conf)"
  cat >/etc/sysctl.d/99-xray-tune.conf <<'EOF'
# --- Xray / Proxy VPS tuning ---

# File handles
fs.file-max = 2097152

# Backlog / queues
net.core.somaxconn = 65535
net.core.netdev_max_backlog = 250000

# Socket buffers
net.core.rmem_max = 134217728
net.core.wmem_max = 134217728
net.core.rmem_default = 1048576
net.core.wmem_default = 1048576
net.ipv4.udp_rmem_min = 16384
net.ipv4.udp_wmem_min = 16384
net.ipv4.tcp_rmem = 4096 87380 134217728
net.ipv4.tcp_wmem = 4096 65536 134217728

# TCP performance
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_mtu_probing = 1

# Keepalives / timeouts
net.ipv4.tcp_keepalive_time = 120
net.ipv4.tcp_keepalive_intvl = 30
net.ipv4.tcp_keepalive_probes = 6
net.ipv4.tcp_fin_timeout = 15
net.ipv4.tcp_tw_reuse = 1

# Basic hardening
net.ipv4.tcp_syncookies = 1
net.ipv4.tcp_max_syn_backlog = 8192

# Conntrack (important if you do NAT or many concurrent connections)
net.netfilter.nf_conntrack_max = 1048576
net.netfilter.nf_conntrack_tcp_timeout_established = 600
EOF

  sysctl_set "net.core.default_qdisc" "$QDISC"
  sysctl_set "net.ipv4.tcp_congestion_control" "$CC"
  sysctl_set "net.ipv4.tcp_fastopen" "$TCP_FASTOPEN"
  sysctl_set "vm.swappiness" "$SWAPPINESS"

  sysctl --system >/dev/null

  if [[ "$OPEN_BBR_CHECK" == "1" ]]; then
    if ! sysctl net.ipv4.tcp_available_congestion_control | grep -qw "$CC"; then
      warn "Congestion control '$CC' not available on this kernel."
      warn "Available: $(sysctl -n net.ipv4.tcp_available_congestion_control || true)"
    fi
  fi
}

action_limits(){
  log "Setting nofile limits"
  cat >/etc/security/limits.d/99-xray-tune.conf <<'EOF'
* soft nofile 1048576
* hard nofile 1048576
root soft nofile 1048576
root hard nofile 1048576
EOF
}

action_xray_systemd_limits(){
  local svc; svc="$(detect_xray_service)"
  [[ -n "$svc" ]] || { warn "Could not detect xray service. Skipping systemd limits."; return 0; }

  log "Applying systemd limits for service: $svc"
  mkdir -p "/etc/systemd/system/${svc}.d"
  cat >"/etc/systemd/system/${svc}.d/99-limits.conf" <<'EOF'
[Service]
LimitNOFILE=1048576
LimitNPROC=1048576
TasksMax=infinity
EOF
  systemctl daemon-reload
  systemctl restart "$svc" || warn "Restart failed; check service name/status."
}

action_qdisc_cc(){
  log "Setting CC=$CC and QDISC=$QDISC"
  sysctl_set "net.ipv4.tcp_congestion_control" "$CC"
  sysctl_set "net.core.default_qdisc" "$QDISC"
  sysctl --system >/dev/null
  apply_qdisc_runtime
}

action_install_iptables_persistent(){
  install_iptables_persistent
}

action_mss_clamp(){
  [[ "$APPLY_MSS_CLAMP" == "1" ]] || { warn "APPLY_MSS_CLAMP=0 (skipping)"; return 0; }
  command -v iptables >/dev/null 2>&1 || { warn "iptables not found. Install tools first."; return 0; }

  log "Applying MSS clamping rules (iptables mangle) MSS=${MSS_VALUE}"

  # Safe clamp to PMTU
  iptables -t mangle -C FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu >/dev/null 2>&1 \
    || iptables -t mangle -A FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu

  iptables -t mangle -C OUTPUT -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu >/dev/null 2>&1 \
    || iptables -t mangle -A OUTPUT -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu

  # Optional fixed MSS cap
  if [[ -n "${MSS_VALUE:-}" ]]; then
    iptables -t mangle -C FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$MSS_VALUE" >/dev/null 2>&1 \
      || iptables -t mangle -A FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$MSS_VALUE"

    iptables -t mangle -C OUTPUT -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$MSS_VALUE" >/dev/null 2>&1 \
      || iptables -t mangle -A OUTPUT -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$MSS_VALUE"
  fi

  if iptables_persistent_installed; then
    save_iptables_rules
  else
    warn "iptables-persistent not installed yet. Install it (menu option) then 'Save rules'."
  fi
}

action_save_rules(){
  save_iptables_rules
}

action_status(){
  log "Quick status"
  echo "iface: $(detect_iface || echo '?')"
  echo "CC available: $(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null || true)"
  echo "CC current  : $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true)"
  echo "QDISC sysctl: $(sysctl -n net.core.default_qdisc 2>/dev/null || true)"
  echo "swappiness  : $(sysctl -n vm.swappiness 2>/dev/null || true)"
  echo
  echo "conntrack max: $(sysctl -n net.netfilter.nf_conntrack_max 2>/dev/null || true)"
  echo "open files max (ulimit -n): $(ulimit -n 2>/dev/null || true)"
  echo
  echo "iptables-persistent installed: $([ -x /usr/sbin/netfilter-persistent ] && echo yes || echo no)"
  echo "saved v4 rules file: $([ -f /etc/iptables/rules.v4 ] && echo /etc/iptables/rules.v4 || echo no)"
  echo
  tc qdisc show 2>/dev/null | head -n 20 || true
}

action_oneclick_safe(){
  log "Running SAFE one-click (no SSH changes)"
  action_update_upgrade
  action_install_tools
  action_dns
  action_swap
  action_sysctl_xray
  action_limits
  action_qdisc_cc
  action_xray_systemd_limits
  action_install_iptables_persistent
  action_mss_clamp
  log "SAFE one-click done."
}

menu(){
  cat <<EOF

========= Xray VPS Menu =========
1) APT update/upgrade + cleanup
2) Install tools
3) Set DNS
4) Create swap
5) Apply sysctl tuning (Xray)
6) Apply limits (nofile)
7) Apply qdisc+cc (fq/bbr etc)
8) Apply systemd limits for Xray service
9) Install iptables-persistent (persist firewall rules)
10) Apply MSS clamping (iptables mangle) + auto-save if persistent installed
11) Save current iptables rules (v4/v6) now
12) Optional GitHub hosts pin (NOT recommended)
13) SAFE one-click (recommended)
14) Status / check
0) Exit
=================================
Current: DNS=$DNS1,$DNS2 | SWAP_GB=$SWAP_GB | CC=$CC | QDISC=$QDISC | MSS=$MSS_VALUE
EOF
}

main(){
  need_root
  is_debian_like || die "This script is for Debian/Ubuntu (apt-based)."

  while true; do
    menu
    read -r -p "Select: " c
    case "$c" in
      1) action_update_upgrade; pause ;;
      2) action_install_tools; pause ;;
      3) action_dns; pause ;;
      4) action_swap; pause ;;
      5) action_sysctl_xray; pause ;;
      6) action_limits; pause ;;
      7) action_qdisc_cc; pause ;;
      8) action_xray_systemd_limits; pause ;;
      9) action_install_iptables_persistent; pause ;;
      10) action_mss_clamp; pause ;;
      11) action_save_rules; pause ;;
      12) ADD_GITHUB_HOSTS=1; action_github_hosts; pause ;;
      13) action_oneclick_safe; pause ;;
      14) action_status; pause ;;
      0) exit 0 ;;
      *) warn "Invalid option";;
    esac
  done
}

main "$@"