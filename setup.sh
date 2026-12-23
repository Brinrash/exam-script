#!/usr/bin/env bash
# SysAdmin Hub — Module 1 one-file installer for ALT Linux training lab.
# Configure exactly one selected VM on the machine where this script is running.
set -Eeuo pipefail

VERSION="1.0"
LAB_PASSWORD="${LAB_PASSWORD:-P@ssw0rd}"
BACKUP_DIR="/root/sysadmin-module1-backup-$(date +%Y%m%d-%H%M%S)"

# ---------- Common helpers ----------

log()  { printf '\033[1;32m[INFO]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[WARN]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[ERROR]\033[0m %s\n' "$*" >&2; exit 1; }

trap 'rc=$?; printf "\n[ERROR] Скрипт остановился с кодом %s. Проверьте сообщение выше.\n" "$rc" >&2' ERR

become_root() {
    if [[ "${EUID}" -eq 0 ]]; then
        return
    fi

    if command -v sudo >/dev/null 2>&1; then
        echo "Для настройки требуется root. Сейчас будет запрошен пароль sudo."
        exec sudo -E bash "$0" "$@"
    fi

    die "Нужны права root. На HQ-CLI запустите: sudo bash $0"
}

require_alt() {
    [[ -d /etc/net/ifaces ]] || die \
      "Не найден /etc/net/ifaces. Скрипт рассчитан на ALT Linux со схемой настройки сети через этот каталог."
    command -v systemctl >/dev/null 2>&1 || die "Не найдена systemctl."
}

prepare_backup() {
    mkdir -p "$BACKUP_DIR"
    chmod 0700 "$BACKUP_DIR"
    log "Резервные копии конфигураций: $BACKUP_DIR"
}

backup_file() {
    local src="$1"
    if [[ -e "$src" || -L "$src" ]]; then
        local dest="${BACKUP_DIR}${src}"
        if [[ ! -e "$dest" && ! -L "$dest" ]]; then
            mkdir -p "$(dirname "$dest")"
            cp -a -- "$src" "$dest"
        fi
    fi
}

write_file() {
    local target="$1" mode="${2:-0644}" tmp
    tmp="$(mktemp)"
    cat > "$tmp"
    mkdir -p "$(dirname "$target")"
    backup_file "$target"
    install -m "$mode" "$tmp" "$target"
    rm -f "$tmp"
    log "Записан файл: $target"
}

ensure_line() {
    local file="$1" line="$2"
    mkdir -p "$(dirname "$file")"
    touch "$file"
    if ! grep -Fqx -- "$line" "$file"; then
        backup_file "$file"
        printf '%s\n' "$line" >> "$file"
    fi
}

set_hostname_timezone() {
    hostnamectl set-hostname "$1"
    timedatectl set-timezone Europe/Moscow
}

set_ipv4_forwarding() {
    write_file /etc/sysctl.d/99-forward.conf 0644 <<'EOF'
net.ipv4.ip_forward = 1
EOF
    sysctl -w net.ipv4.ip_forward=1
}

iface_dir() {
    mkdir -p "/etc/net/ifaces/$1"
}

write_eth_dhcp() {
    local iface="$1"
    iface_dir "$iface"
    write_file "/etc/net/ifaces/$iface/options" 0644 <<'EOF'
TYPE=eth
BOOTPROTO=dhcp
ONBOOT=yes
EOF
}

write_eth_static() {
    local iface="$1" address="$2" gateway="${3:-}"
    iface_dir "$iface"
    write_file "/etc/net/ifaces/$iface/options" 0644 <<'EOF'
TYPE=eth
BOOTPROTO=static
ONBOOT=yes
EOF
    if [[ -n "$address" ]]; then
        printf '%s\n' "$address" | write_file "/etc/net/ifaces/$iface/ipv4address" 0644
    fi
    if [[ -n "$gateway" ]]; then
        printf 'default via %s\n' "$gateway" | write_file "/etc/net/ifaces/$iface/ipv4route" 0644
    fi
}

write_vlan_static() {
    local iface="$1" parent="$2" vid="$3" address="${4:-}"
    iface_dir "$iface"
    write_file "/etc/net/ifaces/$iface/options" 0644 <<EOF
TYPE=vlan
HOST=$parent
VID=$vid
BOOTPROTO=static
ONBOOT=yes
EOF
    if [[ -n "$address" ]]; then
        printf '%s\n' "$address" | write_file "/etc/net/ifaces/$iface/ipv4address" 0644
    fi
}

write_gre() {
    local local_ip="$1" remote_ip="$2" tunnel_ip="$3"
    iface_dir gre1
    write_file /etc/net/ifaces/gre1/options 0644 <<EOF
TYPE=iptun
TUNTYPE=gre
TUNLOCAL=$local_ip
TUNREMOTE=$remote_ip
TUNTTL=64
TUNOPTIONS='ttl 64'
BOOTPROTO=static
ONBOOT=yes
EOF
    printf '%s\n' "$tunnel_ip" | write_file /etc/net/ifaces/gre1/ipv4address 0644
}

restart_network() {
    warn "Перезапуск network может оборвать удалённое подключение. Запускайте через консоль Proxmox."
    systemctl restart network
}

ensure_lab_user() {
    local username="$1" uid="${2:-}"
    if ! id "$username" >/dev/null 2>&1; then
        if [[ -n "$uid" ]] && getent passwd "$uid" >/dev/null; then
            die "UID $uid уже занят. Проверьте пользователей вручную."
        fi
        if [[ -n "$uid" ]]; then
            useradd -m -u "$uid" -s /bin/bash "$username"
        else
            useradd -m -s /bin/bash "$username"
        fi
    fi

    printf '%s:%s\n' "$username" "$LAB_PASSWORD" | chpasswd
    if getent group wheel >/dev/null 2>&1; then
        usermod -aG wheel "$username"
    else
        warn "Группа wheel не найдена; $username не добавлен в wheel."
    fi

    mkdir -p /etc/sudoers.d
    write_file "/etc/sudoers.d/$username" 0440 <<EOF
$username ALL=(ALL) NOPASSWD: ALL
EOF
    if command -v visudo >/dev/null 2>&1; then
        visudo -cf "/etc/sudoers.d/$username"
    fi
    warn "$username получил NOPASSWD: ALL — только для учебного стенда."
}

ensure_ssh_settings() {
    local cfg="/etc/openssh/sshd_config"
    [[ -f "$cfg" ]] || die "Не найден $cfg. Проверьте установку OpenSSH."
    backup_file "$cfg"

    # Replace active directives if present; append only if absent.
    local key value
    for pair in "Port 2027" "AllowUsers sshuser" "MaxAuthTries 2" "Banner /etc/issue.net"; do
        key="${pair%% *}"
        value="${pair#* }"
        if grep -Eq "^[[:space:]]*${key}[[:space:]]+" "$cfg"; then
            sed -i -E "s|^[[:space:]]*${key}[[:space:]].*|${key} ${value}|" "$cfg"
        elif ! grep -Fqx "${key} ${value}" "$cfg"; then
            printf '%s %s\n' "$key" "$value" >> "$cfg"
        fi
    done

    printf '%s\n' "Authorized access only" | write_file /etc/issue.net 0644
    if command -v sshd >/dev/null 2>&1; then
        sshd -t -f "$cfg"
    else
        warn "Команда sshd не найдена — проверка конфига пропущена."
    fi
    systemctl restart sshd
}

enable_ospfd() {
    local file="/etc/frr/daemons"
    [[ -f "$file" ]] || die "Не найден $file. Возможно, FRR не установлен."
    backup_file "$file"
    if grep -qE '^[[:space:]]*ospfd=' "$file"; then
        sed -i -E 's/^[[:space:]]*ospfd=.*/ospfd=yes/' "$file"
    else
        printf '%s\n' "ospfd=yes" >> "$file"
    fi
}

save_iptables() {
    command -v iptables >/dev/null 2>&1 || die "iptables не найден."
    mkdir -p /etc/sysconfig
    backup_file /etc/sysconfig/iptables
    iptables-save > /etc/sysconfig/iptables
    systemctl enable --now iptables
}

ensure_nat_rule() {
    command -v iptables >/dev/null 2>&1 || die "iptables не найден."
    if ! iptables -t nat -C "$@" 2>/dev/null; then
        iptables -t nat -A "$@"
        log "Добавлено NAT-правило: $*"
    else
        log "NAT-правило уже существует."
    fi
}

finish_checks() {
    echo
    log "Текущие IP-адреса:"
    ip -brief address || true
    log "Таблица маршрутизации:"
    ip route || true
    echo
    warn "Сверьте адреса интерфейсов, VLAN-теги Proxmox и доступность соседних ВМ."
}

confirm_profile() {
    local profile="$1" current
    current="$(hostnamectl --static 2>/dev/null || hostname)"
    echo
    echo "Выбран профиль: $profile"
    echo "Текущий hostname: $current"
    echo "Настройки будут применены к ЭТОЙ виртуальной машине."
    echo "Резервная копия файлов будет сохранена в: $BACKUP_DIR"
    echo
    read -r -p "Для продолжения введите APPLY-$profile: " answer
    [[ "$answer" == "APPLY-$profile" ]] || die "Отменено. Никаких изменений не выполнено."
}

# ---------- Machine profiles ----------

configure_isp() {
    set_hostname_timezone isp.au-team.irpo
    set_ipv4_forwarding
    write_eth_dhcp ens18
    write_eth_static ens19 172.16.1.1/28
    write_eth_static ens20 172.16.2.1/28
    restart_network

    ensure_nat_rule POSTROUTING -s 172.16.1.0/28 -o ens18 -j MASQUERADE
    ensure_nat_rule POSTROUTING -s 172.16.2.0/28 -o ens18 -j MASQUERADE
    save_iptables
}

configure_hq_rtr() {
    set_hostname_timezone hq-rtr.au-team.irpo
    ensure_lab_user net_admin
    set_ipv4_forwarding

    write_eth_static ens19 172.16.1.2/28 172.16.1.1
    iface_dir ens20
    write_file /etc/net/ifaces/ens20/options 0644 <<'EOF'
TYPE=eth
BOOTPROTO=static
ONBOOT=yes
EOF
    write_vlan_static ens20.100 ens20 100 192.168.1.1/27
    write_vlan_static ens20.200 ens20 200 192.168.2.1/28
    # VLAN 999 is created as in the supplied шпаргалка; no IP was specified there.
    write_vlan_static ens20.999 ens20 999 192.168.3.1/29
    write_gre 172.16.1.2 172.16.2.2 10.10.10.1/30
    restart_network

    ensure_nat_rule POSTROUTING -s 192.168.0.0/16 -o ens19 -j MASQUERADE
    save_iptables

    mkdir -p /etc/sysconfig /etc/dhcp
    write_file /etc/sysconfig/dhcpd 0644 <<'EOF'
DHCPDARGS=ens20.200
EOF
    write_file /etc/dhcp/dhcpd.conf 0644 <<'EOF'
ddns-update-style none;
default-lease-time 600;
max-lease-time 7200;
authoritative;
subnet 192.168.2.0 netmask 255.255.255.240 {
    range 192.168.2.2 192.168.2.14;
    option routers 192.168.2.1;
    option domain-name-servers 192.168.1.2;
    option domain-name "au-team.irpo";
}
EOF
    systemctl enable --now dhcpd

    enable_ospfd
    write_file /etc/frr/frr.conf 0640 <<'EOF'
frr defaults traditional
hostname hq-rtr.au-team.irpo
interface gre1
 no ip ospf passive
 ip ospf authentication message-digest
 ip ospf message-digest-key 1 md5 P@ssw0rd
router ospf
 passive-interface default
 network 10.10.10.0/30 area 0
 network 192.168.1.0/27 area 0
 network 192.168.2.0/28 area 0
 network 192.168.3.0/29 area 0
EOF
    chown frr:frr /etc/frr/frr.conf
    systemctl enable --now frr
    systemctl restart frr
}

configure_br_rtr() {
    set_hostname_timezone br-rtr.au-team.irpo
    ensure_lab_user net_admin
    set_ipv4_forwarding

    write_eth_static ens19 172.16.2.2/28 172.16.2.1
    write_eth_static ens20 192.168.4.1/30
    write_gre 172.16.2.2 172.16.1.2 10.10.10.2/30
    restart_network

    ensure_nat_rule POSTROUTING -s 192.168.0.0/16 -o ens19 -j MASQUERADE
    save_iptables

    enable_ospfd
    write_file /etc/frr/frr.conf 0640 <<'EOF'
frr defaults traditional
hostname br-rtr.au-team.irpo
interface gre1
 no ip ospf passive
 ip ospf authentication message-digest
 ip ospf message-digest-key 1 md5 P@ssw0rd
interface ens20
 no ip ospf passive
router ospf
 passive-interface default
 network 10.10.10.0/30 area 0
 network 192.168.4.0/30 area 0
EOF
    chown frr:frr /etc/frr/frr.conf
    systemctl enable --now frr
    systemctl restart frr
}

configure_br_fw() {
    set_hostname_timezone br-fw.au-team.irpo
    set_ipv4_forwarding
    write_eth_static ens18 192.168.4.2/30 192.168.4.1
    write_eth_static ens19 192.168.5.1/28
    restart_network

    enable_ospfd
    write_file /etc/frr/frr.conf 0640 <<'EOF'
frr defaults traditional
hostname br-fw.au-team.irpo
interface ens18
 no ip ospf passive
router ospf
 passive-interface default
 network 192.168.4.0/30 area 0
 network 192.168.5.0/28 area 0
EOF
    chown frr:frr /etc/frr/frr.conf
    systemctl enable --now frr
    systemctl restart frr
}

configure_hq_srv() {
    set_hostname_timezone hq-srv.au-team.irpo
    ensure_lab_user sshuser 2027
    write_eth_static ens18 192.168.1.2/27 192.168.1.1
    printf '%s\n' "nameserver 127.0.0.1" | write_file /etc/net/ifaces/ens18/resolv.conf 0644
    restart_network
    if command -v resolvconf >/dev/null 2>&1; then
        resolvconf -u
    fi
    ensure_ssh_settings

    mkdir -p /etc/bind/zone
    write_file /etc/bind/options.conf 0644 <<'EOF'
options {
    version "unknown";
    directory "/etc/bind/zone";
    listen-on { 127.0.0.1; 192.168.1.2; };
    allow-query { any; };
    allow-recursion { 127.0.0.1; 192.168.0.0/16; 10.10.10.0/30; };
    forwarders { 77.88.8.7; 77.88.8.3; };
    dnssec-validation no;
};
EOF
    write_file /etc/bind/local.conf 0644 <<'EOF'
zone "au-team.irpo" { type master; file "au-team.irpo.db"; };
zone "1.168.192.in-addr.arpa" { type master; file "1.168.192.db"; };
zone "2.168.192.in-addr.arpa" { type master; file "2.168.192.db"; };
zone "4.168.192.in-addr.arpa" { type master; file "4.168.192.db"; };
zone "5.168.192.in-addr.arpa" { type master; file "5.168.192.db"; };
EOF
    write_file /etc/bind/zone/au-team.irpo.db 0644 <<'EOF'
$TTL 1D
@ IN SOA hq-srv.au-team.irpo. root.au-team.irpo. ( 2026121001 1D 1H 1W 3H )
@ IN NS hq-srv.au-team.irpo.
hq-rtr IN A 192.168.1.1
hq-srv IN A 192.168.1.2
hq-cli IN A 192.168.2.2
br-rtr IN A 192.168.4.1
br-fw IN A 192.168.4.2
br-srv IN A 192.168.5.2
docker IN A 172.16.1.1
web IN A 172.16.2.1
EOF
    write_file /etc/bind/zone/1.168.192.db 0644 <<'EOF'
$TTL 1D
@ IN SOA hq-srv.au-team.irpo. root.au-team.irpo. ( 2026121001 1D 1H 1W 3H )
@ IN NS hq-srv.au-team.irpo.
1 IN PTR hq-rtr.au-team.irpo.
2 IN PTR hq-srv.au-team.irpo.
EOF
    write_file /etc/bind/zone/2.168.192.db 0644 <<'EOF'
$TTL 1D
@ IN SOA hq-srv.au-team.irpo. root.au-team.irpo. ( 2026121001 1D 1H 1W 3H )
@ IN NS hq-srv.au-team.irpo.
2 IN PTR hq-cli.au-team.irpo.
EOF
    write_file /etc/bind/zone/4.168.192.db 0644 <<'EOF'
$TTL 1D
@ IN SOA hq-srv.au-team.irpo. root.au-team.irpo. ( 2026121001 1D 1H 1W 3H )
@ IN NS hq-srv.au-team.irpo.
1 IN PTR br-rtr.au-team.irpo.
2 IN PTR br-fw.au-team.irpo.
EOF
    write_file /etc/bind/zone/5.168.192.db 0644 <<'EOF'
$TTL 1D
@ IN SOA hq-srv.au-team.irpo. root.au-team.irpo. ( 2026121001 1D 1H 1W 3H )
@ IN NS hq-srv.au-team.irpo.
2 IN PTR br-srv.au-team.irpo.
EOF

    if getent passwd named >/dev/null 2>&1; then
        chown -R named:named /etc/bind/zone
    else
        warn "Пользователь named не найден — проверьте установку BIND и владельца файлов."
    fi
    if command -v named-checkconf >/dev/null 2>&1; then
        named-checkconf -z
    else
        warn "named-checkconf не найден; проверка BIND пропущена."
    fi
    systemctl enable --now bind
}

configure_br_srv() {
    set_hostname_timezone br-srv.au-team.irpo
    ensure_lab_user sshuser 2027
    write_eth_static ens18 192.168.5.2/28 192.168.5.1
    printf '%s\n' "nameserver 192.168.1.2" | write_file /etc/net/ifaces/ens18/resolv.conf 0644
    restart_network
    if command -v resolvconf >/dev/null 2>&1; then
        resolvconf -u
    fi
    ensure_ssh_settings
}

configure_hq_cli() {
    set_hostname_timezone hq-cli.au-team.irpo
    iface_dir ens18
    backup_file /etc/net/ifaces/ens18/resolv.conf
    backup_file /etc/net/ifaces/ens18/ipv4address
    backup_file /etc/net/ifaces/ens18/ipv4route
    rm -f /etc/net/ifaces/ens18/resolv.conf \
          /etc/net/ifaces/ens18/ipv4address \
          /etc/net/ifaces/ens18/ipv4route
    write_file /etc/net/ifaces/ens18/options 0644 <<'EOF'
TYPE=eth
BOOTPROTO=dhcp
ONBOOT=yes
EOF
    restart_network
    if command -v resolvconf >/dev/null 2>&1; then
        resolvconf -u
    fi
}

# ---------- Menu ----------

show_menu() {
    clear 2>/dev/null || true
    cat <<EOF
=================================================
       SYSADMIN HUB — MODULE 1
       ALT Linux / Demo Exam 09.02.06
=================================================
Текущая машина: $(hostnamectl --static 2>/dev/null || hostname)

Выберите профиль ДЛЯ ЭТОЙ виртуальной машины:

  1. ISP
  2. HQ-RTR
  3. BR-RTR
  4. BR-FW
  5. HQ-SRV
  6. BR-SRV
  7. HQ-CLI

  0. Выход
=================================================
EOF
}

main() {
    become_root "$@"
    require_alt

    local choice profile
    if [[ -n "${1:-}" ]]; then
        choice="$1"
    else
        show_menu
        read -r -p "Ваш выбор [0-7]: " choice
    fi

    case "${choice,,}" in
        1|isp)    profile="ISP"; configure=configure_isp ;;
        2|hq-rtr) profile="HQ-RTR"; configure=configure_hq_rtr ;;
        3|br-rtr) profile="BR-RTR"; configure=configure_br_rtr ;;
        4|br-fw)  profile="BR-FW"; configure=configure_br_fw ;;
        5|hq-srv) profile="HQ-SRV"; configure=configure_hq_srv ;;
        6|br-srv) profile="BR-SRV"; configure=configure_br_srv ;;
        7|hq-cli) profile="HQ-CLI"; configure=configure_hq_cli ;;
        0|q|quit) exit 0 ;;
        *) die "Неизвестный выбор: $choice" ;;
    esac

    prepare_backup
    confirm_profile "$profile"
    log "Начинается настройка профиля $profile"
    "$configure"
    finish_checks
    log "Профиль $profile завершён."
    echo "Резервные копии: $BACKUP_DIR"
}

main "$@"
