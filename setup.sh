#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
[ -z "${INSTALL_DIR:-}" ] || DIR_SET_ENV=1
INSTALL_DIR="${INSTALL_DIR:-/root/slowdns}"
SERVICE=slowdns.service
ARCHIVE=""
DOMAIN=""
LISTENER="auto"
PORT=53
UPSTREAM="127.0.0.1:22"
ACTION=install
UPDATE=0
NEW_KEY=0
ACTION_SET=0
MENU=0
PORT_SET=0; LISTENER_SET=0; UPSTREAM_SET=0
DIR_SET=0
[ "${DIR_SET_ENV:-0}" = 0 ] || DIR_SET=1

say()  { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mPERINGATAN:\033[0m %s\n' "$*" >&2; }
fail() { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
	cat <<EOF
SlowDNS setup

Pemakaian: sudo bash $0 [install|update|reinstall|uninstall|status] [opsi]

  install     Pasang baru; bila sudah terpasang otomatis menjadi update.
  update      Ganti biner, bangun ulang file service (dicadangkan), config & key tetap.
  reinstall   Mulai ulang: config lama dicadangkan lalu dibuat baru (nilai lama jadi
              default, boleh ditimpa dengan -d/-l/-p/-u). Key tetap, kecuali --new-key.

Opsi:
  -d, --domain NAMA      Domain NS SlowDNS (wajib untuk install, ditanya jika kosong)
  -l, --listener IP      IP listener, atau "auto" (default: auto = semua IPv4/IPv6)
  -p, --port PORT        Port UDP (default: 53)
  -u, --upstream H:P     Tujuan SSH di VPS (default: 127.0.0.1:22)
  -a, --archive FILE     Arsip slowdns-linux-amd64*.tar.gz (default: dicari di folder skrip)
  -i, --dir DIR          Folder pemasangan (default: /root/slowdns)
      --new-key          (reinstall) buat key baru; public key berubah, klien harus diperbarui
  -h, --help             Tampilkan bantuan ini
EOF
}

parse_args() {
	while [ "$#" -gt 0 ]; do
		case "$1" in
			install|update|reinstall|uninstall|status) ACTION="$1"; ACTION_SET=1; shift ;;
			--new-key)     NEW_KEY=1; shift ;;
			-d|--domain)   [ "$#" -ge 2 ] || fail "$1 butuh nilai"; DOMAIN="$2"; shift 2 ;;
			-l|--listener) [ "$#" -ge 2 ] || fail "$1 butuh nilai"; LISTENER="$2"; LISTENER_SET=1; shift 2 ;;
			-p|--port)     [ "$#" -ge 2 ] || fail "$1 butuh nilai"; PORT="$2"; PORT_SET=1; shift 2 ;;
			-u|--upstream) [ "$#" -ge 2 ] || fail "$1 butuh nilai"; UPSTREAM="$2"; UPSTREAM_SET=1; shift 2 ;;
			-a|--archive)  [ "$#" -ge 2 ] || fail "$1 butuh nilai"; ARCHIVE="$2"; shift 2 ;;
			-i|--dir)      [ "$#" -ge 2 ] || fail "$1 butuh nilai"; INSTALL_DIR="$2"; DIR_SET=1; shift 2 ;;
			-h|--help)     usage; exit 0 ;;
			*) usage >&2; fail "Opsi tidak dikenal: $1" ;;
		esac
	done
}

check_host() {
	[ "$(id -u)" = 0 ] || fail "Jalankan sebagai root: sudo bash $0"
	[ "$(uname -s)" = Linux ] || fail "Butuh Linux dengan systemd"
	local c
	for c in systemctl ss ip install tar stat; do
		command -v "$c" >/dev/null || fail "Perintah tidak ditemukan: $c"
	done
	[[ "$INSTALL_DIR" =~ ^/[A-Za-z0-9_./-]+$ ]] || fail "Folder pemasangan tidak boleh mengandung spasi/karakter khusus: $INSTALL_DIR"
	case "$INSTALL_DIR" in */../*|*/..) fail "Folder pemasangan tidak valid" ;; esac
}

check_arch() {
	case "$(uname -m)" in
		x86_64|amd64) ;;
		*) fail "Paket ini biner linux/amd64, VPS kamu $(uname -m). Build ulang untuk arsitektur itu." ;;
	esac
}

env_get() { grep -m1 "^$1=" "$INSTALL_DIR/slowdns.env" 2>/dev/null | cut -d= -f2- | sed -e 's/^"//' -e 's/"$//'; }

detect_existing() {
	local wd
	if [ "$DIR_SET" = 0 ]; then
		wd="$(systemctl show "$SERVICE" --property=WorkingDirectory --value 2>/dev/null || true)"
		if [ -n "$wd" ] && [ -f "$wd/slowdns.env" ]; then INSTALL_DIR="$wd"; fi
	fi
	[ -f "$INSTALL_DIR/slowdns.env" ] || return 0
	local old_dom old_udp old_up host
	old_dom="$(env_get SLOWDNS_DOMAIN)"; old_udp="$(env_get SLOWDNS_UDP_ADDR)"; old_up="$(env_get SLOWDNS_UPSTREAM_ADDR)"
	if [ "$ACTION" = reinstall ]; then
		[ -n "$DOMAIN" ] || DOMAIN="$old_dom"
		[ "$UPSTREAM_SET" = 1 ] || UPSTREAM="${old_up:-$UPSTREAM}"
		if [ -n "$old_udp" ]; then
			[ "$PORT_SET" = 1 ] || PORT="${old_udp##*:}"
			host="${old_udp%:*}"
			if [ "$LISTENER_SET" = 0 ]; then
				case "$host" in ''|0.0.0.0|'[::]') LISTENER=auto ;; *) LISTENER="$host" ;; esac
			fi
		fi
		say "Reinstall di $INSTALL_DIR (config lama akan dicadangkan)"
		return 0
	fi
	UPDATE=1
	[ -z "$DOMAIN" ] || [ "$DOMAIN" = "$old_dom" ] || \
		warn "Mode update memakai domain lama ($old_dom). Untuk mengganti domain, edit $INSTALL_DIR/slowdns.env."
	DOMAIN="$old_dom"; UPSTREAM="${old_up:-$UPSTREAM}"
	if [ -n "$old_udp" ]; then
		PORT="${old_udp##*:}"; host="${old_udp%:*}"
		case "$host" in ''|0.0.0.0|'[::]') LISTENER=auto ;; *) LISTENER="$host" ;; esac
	fi
	say "SlowDNS sudah terpasang di $INSTALL_DIR (domain $DOMAIN) -> mode UPDATE, konfigurasi & key lama dipakai"
}

validate_inputs() {
	if [ -z "$DOMAIN" ]; then
		[ -t 0 ] || fail "Domain wajib: pakai -d ns.contoh.com"
		read -r -p "Domain NS SlowDNS (mis. ns.contoh.com): " DOMAIN || fail "Input dibatalkan"
	fi
	DOMAIN="${DOMAIN%.}"
	[[ "$DOMAIN" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$ ]] \
		|| fail "Domain tidak valid: '$DOMAIN'"
	case "$DOMAIN" in t.example.com) fail "Isi domain SlowDNS milikmu, bukan contoh" ;; esac
	[[ "$PORT" =~ ^[0-9]{1,5}$ ]] && (( 10#$PORT >= 1 && 10#$PORT <= 65535 )) || fail "Port tidak valid: $PORT"
	PORT="$((10#$PORT))"
	[[ "$UPSTREAM" == *:* && "${UPSTREAM##*:}" =~ ^[0-9]{1,5}$ ]] || fail "Upstream harus berformat alamat:port"
	[[ "$LISTENER" =~ ^(auto|[0-9.]+|[A-Fa-f0-9:.]+)$ ]] || fail "Listener tidak valid: $LISTENER"
}

SRC_DIR=""
TMP=""
cleanup() { [ -z "$TMP" ] || rm -rf -- "$TMP"; }
trap cleanup EXIT

locate_sources() {
	if [ -z "$ARCHIVE" ]; then
		if [ -f "$SCRIPT_DIR/slowdns" ]; then
			SRC_DIR="$SCRIPT_DIR"; return
		fi
		local d f
		for d in "$SCRIPT_DIR" "$PWD"; do
			f="$(ls -t "$d"/slowdns-linux-amd64*.gz 2>/dev/null | head -n1 || true)"
			[ -z "$f" ] || { ARCHIVE="$f"; break; }
		done
		[ -n "$ARCHIVE" ] || fail "Arsip slowdns-linux-amd64*.tar.gz tidak ditemukan di $SCRIPT_DIR. Taruh bersama setup.sh atau pakai -a FILE."
	fi
	[ -f "$ARCHIVE" ] || fail "Arsip tidak ada: $ARCHIVE"
	TMP="$(mktemp -d)"
	tar -xzf "$ARCHIVE" -C "$TMP" --no-same-owner || fail "Gagal mengekstrak $ARCHIVE"
	SRC_DIR="$TMP"
	say "Arsip: $ARCHIVE"
}

deploy_files() {
	[ -f "$SRC_DIR/slowdns" ] || fail "Paket harus berisi berkas biner slowdns"
	install -d -m 0755 -o root -g root "$INSTALL_DIR"
	chown root:root "$INSTALL_DIR"; chmod 0755 "$INSTALL_DIR"
	[ "$(readlink -f "$SRC_DIR/slowdns")" = "$(readlink -f "$INSTALL_DIR/slowdns")" ] || \
		install -m 0755 -o root -g root "$SRC_DIR/slowdns" "$INSTALL_DIR/slowdns"
	embedded_install_sh > "$INSTALL_DIR/install.sh.new"
	chown root:root "$INSTALL_DIR/install.sh.new"; chmod 0755 "$INSTALL_DIR/install.sh.new"
	mv -f "$INSTALL_DIR/install.sh.new" "$INSTALL_DIR/install.sh"
	say "Berkas dipasang di $INSTALL_DIR"
}

wildcard_listener() { case "$LISTENER" in auto|0.0.0.0|::) return 0 ;; *) return 1 ;; esac; }

free_port() {
	[ "$PORT" = 53 ] && wildcard_listener || return 0
	local l others
	l="$(ss -H -lunp 'sport = :53' 2>/dev/null || true)"
	[ -n "$l" ] || return 0
	others="$(printf '%s\n' "$l" | grep -v -e systemd-resolve -e slowdns || true)"
	if [ -n "$others" ]; then
		printf '%s\n' "$others" >&2
		fail "UDP 53 dipakai proses lain (di atas). Hentikan dulu, atau pasang di IP/port lain (-l / -p)."
	fi
	printf '%s\n' "$l" | grep -q systemd-resolve || return 0

	say "UDP 53 dipakai stub systemd-resolved; mematikan stub-nya (DNS VPS tetap jalan)"
	install -d -m 0755 /etc/systemd/resolved.conf.d
	printf '[Resolve]\nDNSStubListener=no\n' > /etc/systemd/resolved.conf.d/slowdns-nostub.conf
	if [ "$(readlink -f /etc/resolv.conf 2>/dev/null || true)" = /run/systemd/resolve/stub-resolv.conf ] \
		&& [ -e /run/systemd/resolve/resolv.conf ]; then
		ln -sf /run/systemd/resolve/resolv.conf /etc/resolv.conf
	fi
	systemctl restart systemd-resolved
	local i
	for i in 1 2 3 4 5; do
		l="$(ss -H -lunp 'sport = :53' 2>/dev/null | grep systemd-resolve || true)"
		[ -z "$l" ] && return 0
		sleep 1
	done
	fail "UDP 53 masih dipakai systemd-resolved setelah stub dimatikan"
}

open_firewall() {
	if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q '^Status: active'; then
		ufw allow "$PORT/udp" >/dev/null && say "ufw: UDP $PORT dibuka"
	else
		warn "Pastikan UDP $PORT terbuka di firewall VPS dan panel penyedia server."
	fi
}

migrate_env() {
	local f="$INSTALL_DIR/slowdns.env" cur new tmp
	[ -f "$f" ] || return 0
	cur="$(env_get SLOWDNS_EXTRA_ARGS || true)"
	case " $cur " in
		*" -record-type "*|*" -record-type="*|*" --record-type "*|*" --record-type="*) return 0 ;;
	esac
	new="${cur:+$cur }-record-type auto"
	[ -e "$f.bak-setup" ] || cp -p "$f" "$f.bak-setup"
	tmp="$(mktemp)"
	if grep -q '^SLOWDNS_EXTRA_ARGS=' "$f"; then
		awk -v n="$new" '/^SLOWDNS_EXTRA_ARGS=/ && !d { print "SLOWDNS_EXTRA_ARGS=\"" n "\""; d=1; next } { print }' "$f" > "$tmp"
	else
		{ cat "$f"; printf 'SLOWDNS_EXTRA_ARGS="%s"\n' "$new"; } > "$tmp"
	fi
	cat "$tmp" > "$f"; rm -f "$tmp"
	say "slowdns.env diperbarui: SLOWDNS_EXTRA_ARGS=\"$new\" (cadangan: $f.bak-setup)"
}

run_install() {
	say "Menjalankan install.sh"
	if [ "$UPDATE" = 1 ]; then
		migrate_env
		bash "$INSTALL_DIR/install.sh" update </dev/null
	else
		local mode=install
		[ "$ACTION" != reinstall ] || mode=reinstall
		printf '%s\n' "$LISTENER" "$PORT" "$DOMAIN" "$UPSTREAM" | bash "$INSTALL_DIR/install.sh" "$mode"
	fi
}

verify_client() {
	sleep 2
	local log
	log="$(journalctl -u "$SERVICE" --since '2 minutes ago' --no-pager 2>/dev/null || true)"
	if printf '%s' "$log" | grep -q 'verification enabled'; then
		say "Verifikasi klien AKTIF: hanya app resmi yang bisa connect"
	else
		warn "Tidak ada baris 'verification enabled' di log."
		warn "Biner ini kemungkinan dibangun TANPA secret key build, jadi server menerima semua klien."
		warn "Cek: journalctl -u slowdns -n 50"
	fi
}

summary() {
	local pub=""
	[ ! -f "$INSTALL_DIR/server.pub" ] || pub="$(tr -d '[:space:]' < "$INSTALL_DIR/server.pub")"
	cat <<EOF

================ SlowDNS terpasang ================
Domain / NameServer : $DOMAIN
Port UDP            : $PORT
Upstream            : $UPSTREAM
Public key server   : ${pub:-(lihat $INSTALL_DIR/server.pub)}

Di app SuryaVPN, tab SlowDNS:
  NameServer (NS)   : $DOMAIN
  Public Key        : isi di atas (64 hex)
  Verifikasi SuryaVPN : NYALAKAN

DNS: pastikan record NS untuk $DOMAIN mengarah ke hostname
yang A/AAAA-nya menunjuk ke IP VPS ini (delegasi DNS).

Perintah berguna:
  systemctl status slowdns
  journalctl -u slowdns -f
  sudo bash $0 uninstall
===================================================
EOF
}

do_install() {
	check_host; check_arch
	detect_existing
	[ "$UPDATE" = 1 ] || validate_inputs
	check_host
	locate_sources
	deploy_files
	free_port
	open_firewall
	run_install
	verify_client
	summary
}

prompt() {
	local reply
	read -r -p "$1 [$2]: " reply || fail "Input dibatalkan"
	printf -v "$3" '%s' "${reply:-$2}"
}

prompt_reinstall_values() {
	local newkey
	prompt "Listener IP (auto = semua IPv4/IPv6)" "$LISTENER" LISTENER
	prompt "Port UDP" "$PORT" PORT
	prompt "Domain NS SlowDNS" "$DOMAIN" DOMAIN
	prompt "Tujuan SSH di VPS" "$UPSTREAM" UPSTREAM
	prompt "Buat key baru juga? (public key berubah, klien harus diperbarui) y/n" n newkey
	case "$newkey" in [Yy]*) NEW_KEY=1 ;; esac
}

installed_dir() {
	local wd
	if [ "$DIR_SET" = 0 ]; then
		wd="$(systemctl show "$SERVICE" --property=WorkingDirectory --value 2>/dev/null || true)"
		if [ -n "$wd" ] && [ -f "$wd/slowdns.env" ]; then INSTALL_DIR="$wd"; fi
	fi
	[ -f "$INSTALL_DIR/slowdns.env" ]
}

choose_action() {
	installed_dir || return 0
	local dom state choice
	dom="$(env_get SLOWDNS_DOMAIN)"
	state="$(systemctl is-active "$SERVICE" 2>/dev/null || true)"
	printf '\nSlowDNS sudah terpasang di %s\n' "$INSTALL_DIR"
	printf 'Domain : %s\nStatus : %s\n\n' "${dom:-?}" "${state:-tidak diketahui}"
	printf '  1) Update         ganti biner & bangun ulang service (config dan key tetap)\n'
	printf '  2) Install ulang  config dibuat ulang (config lama dicadangkan), key tetap\n'
	printf '  3) Status\n'
	printf '  4) Hapus layanan  (uninstall)\n'
	printf '  0) Keluar\n\n'
	prompt "Pilih" 1 choice
	case "$choice" in
		1|update) ACTION=update ;;
		2|reinstall) ACTION=reinstall; MENU=1 ;;
		3|status) ACTION=status ;;
		4|uninstall) ACTION=uninstall ;;
		0|q|keluar) exit 0 ;;
		*) fail "Pilihan tidak dikenal: $choice" ;;
	esac
}

do_reinstall() {
	check_host; check_arch
	detect_existing
	[ -f "$INSTALL_DIR/slowdns.env" ] || say "Belum ada instalasi lama; dijalankan sebagai instalasi baru"
	[ "$MENU" = 0 ] || prompt_reinstall_values
	validate_inputs
	locate_sources
	deploy_files
	if [ "$NEW_KEY" = 1 ] && [ -f "$INSTALL_DIR/server.key" ]; then
		local ts; ts="$(date +%Y%m%d%H%M%S)"
		mv -f "$INSTALL_DIR/server.key" "$INSTALL_DIR/server.key.bak.$ts"
		[ ! -f "$INSTALL_DIR/server.pub" ] || mv -f "$INSTALL_DIR/server.pub" "$INSTALL_DIR/server.pub.bak.$ts"
		warn "Key lama dicadangkan (*.bak.$ts); key baru dibuat. Perbarui Public Key di semua klien."
	fi
	free_port
	open_firewall
	run_install
	verify_client
	summary
}

do_status() {
	check_host
	systemctl --no-pager status "$SERVICE" || true
	journalctl -u "$SERVICE" -n 20 --no-pager 2>/dev/null || true
}

do_uninstall() {
	check_host
	[ -f "$INSTALL_DIR/install.sh" ] || fail "Tidak ada $INSTALL_DIR/install.sh"
	bash "$INSTALL_DIR/install.sh" uninstall
	say "Layanan dihapus. Konfigurasi, key, dan biner tetap di $INSTALL_DIR"
	[ ! -f /etc/systemd/resolved.conf.d/slowdns-nostub.conf ] || \
		warn "Stub systemd-resolved masih dimatikan. Untuk mengembalikan: rm /etc/systemd/resolved.conf.d/slowdns-nostub.conf && systemctl restart systemd-resolved"
}

embedded_install_sh() {
	cat <<'SLOWDNS_INSTALL_SH_EOF'
#!/usr/bin/env bash
set -euo pipefail

WORK_DIR="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
SCRIPT_FILE="$WORK_DIR/$(basename -- "${BASH_SOURCE[0]}")"
SYSTEMD_DIR=/etc/systemd/system
SERVICE=slowdns.service
ENV_FILE="$WORK_DIR/slowdns.env"
KEY_FILE="$WORK_DIR/server.key"
BINARY=""
UDP_ADDR=""
DOMAIN=""
UPSTREAM=127.0.0.1:22
EXTRA_ARGS=""
DEFAULT_EXTRA_ARGS="-record-type auto"
MIGRATE_ARGS=""
REGEN_UNIT=0
RESET_CONFIG=0
MIGRATE_UPSTREAM=""
DIRECT_IP=""
INTERFACE=""
DIRECT_BINDINGS=""
LISTENER_BINDINGS=""
TEMP_DIR=""

fail() { printf 'Error: %s\n' "$*" >&2; exit 1; }

help() {
	cat <<EOF
SlowDNS installer

Usage: bash $SCRIPT_FILE [install|update|reinstall|uninstall]
  No argument   Show the menu.
  install       Install or restart using the saved configuration and keys.
  update        Use the new binary: rebuild the service file (backup kept), keep the
                configuration and keys, then restart. Use this when install fails with
                "The existing service arguments differ".
  reinstall     Start over: back up and re-ask the configuration (the old values are the
                defaults) and rebuild the service file. Keys are kept, so the public key
                does not change. Delete server.key/server.pub first to get a new key.
  uninstall     Remove the service; keep the configuration, keys, and binary.
  -h, -help, --help
                Show this help without making changes.

Examples:
  sudo bash $SCRIPT_FILE install
  sudo bash $SCRIPT_FILE update
  sudo bash $SCRIPT_FILE reinstall
  sudo bash $SCRIPT_FILE uninstall

Place the slowdns binary beside this installer. Linux with systemd is required.
Settings: $ENV_FILE
Keys:     $WORK_DIR/server.key and $WORK_DIR/server.pub

The first install asks for the listener IP, UDP port (53), domain, and upstream.
Use auto (default) for available IPv4 and IPv6, or enter one VPS IP address.
Direct UDP 53 uses scoped iptables/ip6tables NOTRACK rules for those addresses.
The rules are removed when the service stops. Other services are not stopped.
Other ports do not use NOTRACK. No NAT or firewall allow rules are added.
Allow the chosen UDP port in your firewall and set up the DNS delegation.
Keep this installer in place while the service is installed.
EOF
}

ask() {
	local reply
	read -r -p "$1 [$2]: " reply || fail "Input cancelled"
	printf -v "$3" '%s' "${reply:-$2}"
}

check_host() {
	[ "$(id -u)" = 0 ] || fail "Run with sudo bash $SCRIPT_FILE"
	[ "$(uname -s)" = Linux ] || fail "This installer requires Linux with systemd"
	local command
	for command in systemctl ss ip install stat; do
		command -v "$command" >/dev/null || fail "Required command not found: $command"
	done
	[[ "$SCRIPT_FILE" =~ ^/[A-Za-z0-9_./-]+$ ]] || fail "Use an installer path without spaces or special characters"
}

check_owned_files() {
	local file owner mode
	for file in "$@"; do
		[ ! -L "$file" ] || fail "Use regular files in the installation folder, not symbolic links"
		[ -e "$file" ] || continue
		read -r owner mode <<< "$(stat -Lc '%u %a' "$file")"
		[[ "$owner" = 0 && "$mode" =~ ^[0-7]{3,4}$ ]] && (( (8#$mode & 022) == 0 )) ||
			fail "Keep the installation folder and files owned by root and not writable by other users"
	done
}

check_unit() {
	local fragment dropins file="$SYSTEMD_DIR/$SERVICE"
	fragment="$(systemctl show "$SERVICE" --property=FragmentPath --value)"
	dropins="$(systemctl show "$SERVICE" --property=DropInPaths --value)"
	[ -z "$dropins" ] || fail "The service has drop-ins; review them before reinstalling"
	[ -z "$fragment" ] || [ "$fragment" = "$file" ] || fail "The existing service was not created by this installer"
	[ ! -L "$file" ] || fail "The existing service is a symbolic link; review it before continuing"
	[ ! -f "$file" ] || {
		[ -f "$ENV_FILE" ] || fail "The existing service configuration is missing"
		grep -Fxq "WorkingDirectory=$WORK_DIR" "$file" && grep -Fxq "EnvironmentFile=$ENV_FILE" "$file" ||
			fail "The existing service uses a different installation folder or configuration"
	}
}

read_config() {
	local name value seen=" "
	while IFS='=' read -r name value || [ -n "$name" ]; do
		case "$name" in
			SLOWDNS_BINARY|SLOWDNS_UDP_ADDR|SLOWDNS_DOMAIN|SLOWDNS_UPSTREAM_ADDR|SLOWDNS_PRIVKEY_FILE|SLOWDNS_EXTRA_ARGS|SLOWDNS_DIRECT_IPV4|SLOWDNS_DIRECT_INTERFACE|SLOWDNS_DIRECT_BINDINGS) ;;
			*) continue ;;
		esac
		[[ "$seen" != *" $name "* ]] || fail "Duplicate setting: $name"
		seen+="$name "
		case "$value" in \"*\"|\'*\') value="${value:1:${#value}-2}" ;; esac
		case "$value" in *[\"\'\\\$\`%]*|*[[:cntrl:]]*) fail "Unsupported value for $name; configuration was not changed" ;; esac
		case "$name" in
			SLOWDNS_BINARY) BINARY="$value" ;; SLOWDNS_UDP_ADDR) UDP_ADDR="$value" ;;
			SLOWDNS_DOMAIN) DOMAIN="$value" ;; SLOWDNS_UPSTREAM_ADDR) UPSTREAM="$value" ;;
			SLOWDNS_PRIVKEY_FILE) KEY_FILE="$value" ;; SLOWDNS_EXTRA_ARGS) EXTRA_ARGS="$value" ;;
			SLOWDNS_DIRECT_IPV4) DIRECT_IP="$value" ;; SLOWDNS_DIRECT_INTERFACE) INTERFACE="$value" ;;
			SLOWDNS_DIRECT_BINDINGS) DIRECT_BINDINGS="$value" ;;
		esac
	done < "$ENV_FILE"
	case "$KEY_FILE" in /*) ;; *) KEY_FILE="$WORK_DIR/$KEY_FILE" ;; esac
	[ -s "$KEY_FILE" ] || [ "$RESET_CONFIG" = 1 ] || fail "The existing private key is missing or empty; no replacement was created"
}

new_config() {
	local address port
	ask 'Listener IP (auto = available IPv4 and IPv6)' auto address
	ask 'UDP port' 53 port
	ask 'SlowDNS domain' '' DOMAIN
	ask 'SSH/upstream destination' "$UPSTREAM" UPSTREAM
	EXTRA_ARGS="$DEFAULT_EXTRA_ARGS"
	case "$address" in auto) address="" ;; \[*\]) ;; *:*) address="[$address]" ;; esac
	UDP_ADDR="$address:$port"
}

reset_config() {
	local address port old_addr="${UDP_ADDR%:*}" old_port="${UDP_ADDR##*:}"
	case "$old_addr" in ''|0.0.0.0|'[::]') old_addr=auto ;; \[*\]) old_addr="${old_addr:1:${#old_addr}-2}" ;; esac
	[[ "$old_port" =~ ^[0-9]+$ ]] || old_port=53
	ask 'Listener IP (auto = available IPv4 and IPv6)' "$old_addr" address
	ask 'UDP port' "$old_port" port
	ask 'SlowDNS domain' "$DOMAIN" DOMAIN
	ask 'SSH/upstream destination' "$UPSTREAM" UPSTREAM
	EXTRA_ARGS="$DEFAULT_EXTRA_ARGS"
	DIRECT_IP=""; INTERFACE=""; DIRECT_BINDINGS=""
	case "$address" in auto) address="" ;; \[*\]) ;; *:*) address="[$address]" ;; esac
	UDP_ADDR="$address:$port"
}

regen_files() {
	local ts file="$SYSTEMD_DIR/$SERVICE"
	ts="$(date +%Y%m%d%H%M%S)"
	if [ "$RESET_CONFIG" = 1 ] && [ -f "$ENV_FILE" ]; then
		install -m 0600 "$ENV_FILE" "$ENV_FILE.bak.$ts"
		rm -f "$ENV_FILE"
		printf 'Konfigurasi lama dicadangkan: %s\n' "$ENV_FILE.bak.$ts"
	fi
	if [ "$REGEN_UNIT" = 1 ] && [ -f "$file" ]; then
		install -m 0644 "$file" "$file.bak.$ts"
		rm -f "$file"
		printf 'Service lama dicadangkan: %s\n' "$file.bak.$ts"
	fi
}

migrate_config() {
	[ -f "$ENV_FILE" ] || return 0
	local args="$EXTRA_ARGS" upstream="$UPSTREAM" answer
	case " $args " in
		*" -record-type "*|*" -record-type="*|*" --record-type "*|*" --record-type="*) ;;
		*) args="${args:+$args }-record-type auto" ;;
	esac
	case "$upstream" in *:*) [ "${upstream##*:}" = 22 ] || upstream="${upstream%:*}:22" ;; esac
	[ "$args" != "$EXTRA_ARGS" ] || [ "$upstream" != "$UPSTREAM" ] || return 0
	printf 'Perbaikan konfigurasi SlowDNS yang akan diterapkan di %s:\n' "$ENV_FILE"
	[ "$args" = "$EXTRA_ARGS" ] || printf '  SLOWDNS_EXTRA_ARGS    : "%s" -> "%s"\n' "$EXTRA_ARGS" "$args"
	[ "$upstream" = "$UPSTREAM" ] || printf '  SLOWDNS_UPSTREAM_ADDR : "%s" -> "%s"\n' "$UPSTREAM" "$upstream"
	if [ -t 0 ]; then
		ask 'Terapkan perbaikan ini? (y/n)' y answer
		[[ "$answer" =~ ^[Yy]$ ]] || { printf 'Dilewati; konfigurasi tidak diubah.\n'; return 0; }
	fi
	MIGRATE_ARGS="$args"
	MIGRATE_UPSTREAM="$upstream"
	EXTRA_ARGS="$args"
	UPSTREAM="$upstream"
}

apply_migration() {
	[ -n "$MIGRATE_ARGS$MIGRATE_UPSTREAM" ] || return 0
	local backup="$ENV_FILE.bak.$(date +%Y%m%d%H%M%S)"
	install -m 0600 "$ENV_FILE" "$backup"
	awk -v args="$EXTRA_ARGS" -v up="$UPSTREAM" '
		/^SLOWDNS_EXTRA_ARGS=/ { print "SLOWDNS_EXTRA_ARGS=\"" args "\""; next }
		/^SLOWDNS_UPSTREAM_ADDR=/ { print "SLOWDNS_UPSTREAM_ADDR=\"" up "\""; next }
		{ print }' "$ENV_FILE" > "$TEMP_DIR/environment.new"
	install -m 0600 "$TEMP_DIR/environment.new" "$ENV_FILE"
	printf 'Konfigurasi diperbarui. Cadangan: %s\n' "$backup"
}

address_bindings() {
	local host="${1%:*}" family rows query=()
	host="${host#\[}"; host="${host%\]}"
	case "$host" in ''|0.0.0.0|::) host="" ;; esac
	for family in 4 6; do
		query=(-o -"$family" address show scope global)
		if [ -n "$host" ]; then
			if [[ "$host" == *:* ]]; then
				[ "$family" = 6 ] || continue
				[[ "$host" =~ ^[A-Fa-f0-9:.]+$ ]] || return 1
				query+=(to "$host/128")
			else
				[ "$family" = 4 ] || continue
				[[ "$host" =~ ^[0-9.]+$ ]] || return 1
				query+=(to "$host/32")
			fi
		fi
		rows="$(ip "${query[@]}")" || return 1
		printf '%s\n' "$rows" | awk '
			($3=="inet" || $3=="inet6") && $0 !~ / (tentative|dadfailed) / {
				sub(/@.*/, "", $2); split($4, addr, "/"); print addr[1] "," $2
			}'
	done
}

prepare_listener() {
	local host="${UDP_ADDR%:*}" address port="${UDP_ADDR##*:}"
	LISTENER_BINDINGS="$(address_bindings "$UDP_ADDR" | sort -u)" || fail "Could not inspect listener addresses"
	[ -n "$LISTENER_BINDINGS" ] || fail "Choose a VPS IP assigned to this host (not loopback or link-local)"
	LISTENER_BINDINGS="${LISTENER_BINDINGS//$'\n'/ }"
	[ ! -f "$ENV_FILE" ] || return 0
	port="$((10#$port))"
	case "$host" in ''|0.0.0.0|'[::]') UDP_ADDR=":$port" ;;
		*) address="${LISTENER_BINDINGS%%,*}"
			case "$address" in *:*) UDP_ADDR="[$address]:$port" ;; *) UDP_ADDR="$address:$port" ;; esac ;;
	esac
	[ "$port" != 53 ] || DIRECT_BINDINGS="$LISTENER_BINDINGS"
}

resolve_binary() {
	local arch
	if [ -z "$BINARY" ]; then
		BINARY=slowdns
		if [ ! -f "$WORK_DIR/$BINARY" ]; then
			case "$(uname -m)" in
				x86_64) arch=amd64 ;; i?86) arch=386 ;; aarch64|arm64) arch=arm64 ;; armv7l) arch=arm ;;
				*) fail "Unsupported Linux architecture" ;;
			esac
			BINARY="slowdns-$arch"
		fi
	fi
	case "$BINARY" in slowdns|slowdns-386|slowdns-amd64|slowdns-arm|slowdns-arm64) ;;
		*) fail "Use a slowdns binary that matches the VPS architecture" ;;
	esac
	[ -f "$WORK_DIR/$BINARY" ] || fail "Place the slowdns binary for your VPS architecture beside the installer"
}

check_endpoint() {
	local host="${2%:*}" port="${2##*:}"
	[[ "$2" == *:* && "$port" =~ ^[0-9]{1,5}$ ]] || fail "$1 must use address:port format"
	(( 10#$port >= 1 && 10#$port <= 65535 )) || fail "$1 port must be between 1 and 65535"
	[[ "$host" =~ ^[A-Za-z0-9.-]*$ || "$host" =~ ^\[[A-Fa-f0-9:.]+\]$ ]] || fail "Invalid $1 address"
	[ "$1" != upstream ] || [ -n "$host" ] || fail "The upstream address is empty"
}

check_config() {
	check_endpoint UDP "$UDP_ADDR"
	check_endpoint upstream "$UPSTREAM"
	local label labels name="${DOMAIN%.}"
	[ -n "$name" ] && [ "${#name}" -le 253 ] || fail "Invalid domain"
	case "$name" in .*|*.|*..*|t.example.com) fail "Enter your SlowDNS domain" ;; esac
	IFS=. read -r -a labels <<< "$name"
	for label in "${labels[@]}"; do
		[[ "$label" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]] || fail "Invalid domain label"
	done
	[[ "$KEY_FILE" == "$WORK_DIR/"* && "$KEY_FILE" =~ ^/[A-Za-z0-9_./-]+$ ]] || fail "Keep the private key in the installation folder"
	case "$KEY_FILE" in */../*) fail "Invalid private key path" ;; esac
	case " $EXTRA_ARGS " in *" -udp"*|*" --udp"*|*" -privkey"*|*" --privkey"*|*" -gen-key"*|*" --gen-key"*)
		fail "Set the listener and private key in their own fields, not in SLOWDNS_EXTRA_ARGS" ;;
	esac
	if [ -e "$KEY_FILE" ]; then
		[ -s "$KEY_FILE" ] || fail "The private key is empty; the file was not changed"
	elif [ -e "$WORK_DIR/server.pub" ]; then
		fail "The public key exists without its private key; the key pair was not replaced"
	fi
}

exec_start() {
	printf 'ExecStart=%s/%s -udp ${SLOWDNS_UDP_ADDR} -privkey-file ${SLOWDNS_PRIVKEY_FILE} $SLOWDNS_EXTRA_ARGS ${SLOWDNS_DOMAIN} ${SLOWDNS_UPSTREAM_ADDR}\n' "$WORK_DIR" "$BINARY"
}

network_hooks() {
	if [ -n "$DIRECT_BINDINGS" ]; then
		printf 'ExecStartPre=+/bin/bash %s __network start bindings ${SLOWDNS_UDP_ADDR} $SLOWDNS_DIRECT_BINDINGS\n' "$SCRIPT_FILE"
		printf 'ExecStopPost=+/bin/bash %s __network stop bindings ${SLOWDNS_UDP_ADDR} $SLOWDNS_DIRECT_BINDINGS\n' "$SCRIPT_FILE"
		return
	fi
	[ -n "$DIRECT_IP" ] || return 0
	printf 'ExecStartPre=+/bin/bash %s __network start %s %s ${SLOWDNS_UDP_ADDR}\n' "$SCRIPT_FILE" "$DIRECT_IP" "$INTERFACE"
	printf 'ExecStopPost=+/bin/bash %s __network stop %s %s\n' "$SCRIPT_FILE" "$DIRECT_IP" "$INTERFACE"
}

check_runtime() {
	local file="$SYSTEMD_DIR/$SERVICE" actual
	if [ -f "$file" ] && [ "$REGEN_UNIT" != 1 ]; then
		actual="$(grep '^ExecStart=' "$file" || true)"
		[ "$actual" = "$(exec_start)" ] || fail "The existing service arguments differ; the service was not changed"
		actual="$(grep -E '^Exec(StartPre|StopPost)=' "$file" || true)"
		[ "$actual" = "$(network_hooks)" ] || fail "The existing service hooks differ; review them before reinstalling"
	fi
	[ -n "$DIRECT_IP$INTERFACE$DIRECT_BINDINGS" ] || return 0
	local binding targets="$DIRECT_BINDINGS" bindings=() command checked=" "
	if [ -n "$DIRECT_IP$INTERFACE" ]; then
		[ -z "$targets" ] || fail "Do not mix old and new NOTRACK settings"
		[[ "$DIRECT_IP" =~ ^[0-9.]+$ && "$UDP_ADDR" = "$DIRECT_IP:53" ]] || fail "Invalid direct IPv4 listener"
		targets="$DIRECT_IP,$INTERFACE"
	fi
	[ "${UDP_ADDR##*:}" = 53 ] || fail "NOTRACK requires a direct listener on UDP 53"
	read -r -a bindings <<< "$targets"
	for binding in "${bindings[@]}"; do
		check_binding "$binding"
		[[ " $LISTENER_BINDINGS " == *" $binding "* ]] || fail "The NOTRACK address is not assigned to this listener"
		command=iptables; [[ "$binding" != *:* ]] || command=ip6tables
		[[ "$checked" != *" $command "* ]] || continue
		command -v "$command" >/dev/null || fail "Direct UDP 53 requires $command"
		"$command" -w 5 -t raw -S >/dev/null || fail "Could not check the $command raw table"
		checked+="$command "
	done
}

listeners() {
	local sockets
	sockets="$(ss -H -O -lunpe "sport = :${UDP_ADDR##*:}")" || return 1
	printf '%s\n' "$sockets" | awk -v host="${UDP_ADDR%:*}" '
		$1=="UNCONN" {address=$4; sub(/:[^:]*$/, "", address)
		if(host=="" || host=="0.0.0.0" || host=="[::]" || address==host ||
		   address=="*" || (address=="0.0.0.0" && host !~ /:/) ||
		   (address=="[::]" && (host ~ /:/ || $0 !~ /v6only:1/))) print}'
}

check_port() {
	local sockets pid line owners
	sockets="$(listeners)" || fail "Could not check UDP listeners"
	[ -n "$sockets" ] || return 0
	pid="$(systemctl show "$SERVICE" --property=MainPID --value)"
	[[ "$pid" =~ ^[1-9][0-9]*$ ]] || fail "UDP $UDP_ADDR is already in use by another process"
	while IFS= read -r line; do
		owners="$(printf '%s\n' "$line" | grep -oE 'pid=[0-9]+' | sort -u)" || owners=""
		[ "$owners" = "pid=$pid" ] || fail "UDP $UDP_ADDR conflicts with another service"
	done <<< "$sockets"
}

raw_rule() {
	local action="$1" chain="$2" status
	shift 2
	if "$NET_TOOL" -w 5 -t raw -C "$chain" "$@" 2>/dev/null; then
		[ "$action" = start ] || "$NET_TOOL" -w 5 -t raw -D "$chain" "$@"
	else
		status=$?
		[ "$status" -eq 1 ] || return "$status"
		[ "$action" = stop ] || "$NET_TOOL" -w 5 -t raw -I "$chain" 1 "$@"
	fi
}

network_rules() {
	local action="$1" address="$2" interface="$3" NET_TOOL=iptables marker=slowdns-direct
	[[ "$address" != *:* ]] || NET_TOOL=ip6tables
	raw_rule "$action" PREROUTING -i "$interface" -d "$address" -p udp --dport 53 \
		-m comment --comment "$marker" -j CT --notrack || return $?
	raw_rule "$action" OUTPUT -s "$address" -p udp --sport 53 \
		-m comment --comment "$marker" -j CT --notrack
}

check_binding() {
	[[ "$1" =~ ^[A-Fa-f0-9:.]+,[A-Za-z0-9_][A-Za-z0-9_.:-]*$ ]] || fail "Invalid NOTRACK address or interface"
	case "${1%%,*}" in 0.*|127.*|::|::1) fail "NOTRACK requires a non-loopback VPS IP" ;; esac
}

network_hook() {
	[ "$#" -ge 3 ] || fail "Invalid hook arguments"
	local action="$1" listener binding allowed status=0 bindings=()
	case "$action" in start|stop) ;; *) fail "Invalid hook action" ;; esac
	if [ "$2" = bindings ]; then
		[ "$#" -gt 3 ] || fail "Missing NOTRACK addresses"
		listener="$3"; shift 3; bindings=("$@")
	else
		[ "$#" -le 4 ] || fail "Invalid hook arguments"
		listener="${4:-$2:53}"; bindings=("$2,$3")
		[ "$action" != start ] || [ "$listener" = "$2:53" ] || fail "The NOTRACK listener must use the same IP on UDP 53"
	fi
	[ "${#bindings[@]}" -gt 0 ] || fail "Missing NOTRACK addresses"
	for binding in "${bindings[@]}"; do check_binding "$binding"; done
	if [ "$action" = start ]; then
		[ "${listener##*:}" = 53 ] || fail "NOTRACK requires a direct listener on UDP 53"
		allowed="$(address_bindings "$listener")" || fail "Could not inspect NOTRACK addresses"
		allowed=" ${allowed//$'\n'/ } "
		for binding in "${bindings[@]}"; do
			[[ "$allowed" == *" $binding "* ]] || fail "The NOTRACK address is not assigned to this listener"
		done
	fi
	for binding in "${bindings[@]}"; do
		if network_rules "$action" "${binding%%,*}" "${binding#*,}"; then continue; else status=$?; fi
		if [ "$action" = start ]; then
			for binding in "${bindings[@]}"; do network_rules stop "${binding%%,*}" "${binding#*,}" || true; done
			break
		fi
	done
	return "$status"
}

write_files() {
	if [ ! -f "$KEY_FILE" ]; then
		"$WORK_DIR/$BINARY" -gen-key -privkey-file "$TEMP_DIR/server.key" -pubkey-file "$TEMP_DIR/server.pub"
		install -m 0600 "$TEMP_DIR/server.key" "$KEY_FILE"
		install -m 0644 "$TEMP_DIR/server.pub" "$WORK_DIR/server.pub"
	fi
	if [ ! -f "$ENV_FILE" ]; then
		cat > "$TEMP_DIR/environment" <<EOF
SLOWDNS_BINARY="$BINARY"
SLOWDNS_UDP_ADDR="$UDP_ADDR"
SLOWDNS_PRIVKEY_FILE="$KEY_FILE"
SLOWDNS_DOMAIN="$DOMAIN"
SLOWDNS_UPSTREAM_ADDR="$UPSTREAM"
SLOWDNS_EXTRA_ARGS="$EXTRA_ARGS"
SLOWDNS_DIRECT_IPV4="$DIRECT_IP"
SLOWDNS_DIRECT_INTERFACE="$INTERFACE"
SLOWDNS_DIRECT_BINDINGS="$DIRECT_BINDINGS"
EOF
		install -m 0600 "$TEMP_DIR/environment" "$ENV_FILE"
	fi
	[ ! -f "$SYSTEMD_DIR/$SERVICE" ] || return 0
	cat > "$TEMP_DIR/$SERVICE" <<EOF
[Unit]
Description=SlowDNS server
After=network-online.target
Wants=network-online.target

[Service]
WorkingDirectory=$WORK_DIR
EnvironmentFile=$ENV_FILE
$(exec_start)
$(network_hooks)
Restart=on-failure
RestartSec=5s
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
	install -D -m 0644 "$TEMP_DIR/$SERVICE" "$SYSTEMD_DIR/$SERVICE"
	systemctl daemon-reload
}

verify_listener() {
	local attempt pid sockets binding ready bindings=()
	read -r -a bindings <<< "$LISTENER_BINDINGS"
	for attempt in 1 2 3 4 5; do
		systemctl is-active --quiet "$SERVICE" || fail "The service is not active; check journalctl -u $SERVICE"
		pid="$(systemctl show "$SERVICE" --property=MainPID --value)"
		sockets="$(listeners)" || fail "Could not check the listener"
		if [[ "$pid" =~ ^[1-9][0-9]*$ ]]; then
			sockets="$(printf '%s\n' "$sockets" | grep -E "pid=$pid([,)])" || true)"
			ready=true
			for binding in "${bindings[@]}"; do
				family_listener "$binding" "$sockets" || ready=false
			done
			[ "$ready" = false ] || return 0
		fi
		sleep 1
	done
	fail "The service has no UDP listener verified for every selected IP family at $UDP_ADDR"
}

family_listener() {
	local family=4
	[[ "$1" != *:* ]] || family=6
	printf '%s\n' "$2" | awk -v family="$family" -v ip="${1%%,*}" '
		$1=="UNCONN" {
			address=$4; sub(/:[^:]*$/, "", address)
			dual=(address=="*" || address=="[::]") && $0 ~ /v6only:0([[:space:]]|$)/
			if(family==4 && (address==ip || address=="0.0.0.0" || dual)) ok=1
			if(family==6 && (address=="[" ip "]" || address=="[::]" || dual)) ok=1
		} END {exit !ok}'
}

install_service() {
	check_owned_files "$WORK_DIR" "$SCRIPT_FILE" "$ENV_FILE"
	check_unit
	if [ -f "$ENV_FILE" ]; then
		read_config
		if [ "$RESET_CONFIG" = 1 ]; then reset_config; else migrate_config; fi
	else new_config; fi
	resolve_binary
	check_owned_files "$WORK_DIR/$BINARY" "$KEY_FILE" "$WORK_DIR/server.pub"
	check_config
	prepare_listener
	check_runtime
	check_port
	TEMP_DIR="$(mktemp -d "$WORK_DIR/.slowdns-install.XXXXXX")"
	trap 'rm -rf -- "$TEMP_DIR"' EXIT
	trap 'exit 1' HUP INT TERM
	chmod 0755 "$WORK_DIR/$BINARY"
	apply_migration
	regen_files
	write_files
	systemctl enable "$SERVICE"
	systemctl restart "$SERVICE"
	verify_listener
	printf 'SlowDNS is running: %s\nConfiguration: %s\nPublic key: %s/server.pub\n' "$UDP_ADDR" "$ENV_FILE" "$WORK_DIR"
	printf '%s\n' 'Check your firewall and DNS delegation, then try connecting from HTTP Custom.'
}

uninstall_service() {
	check_unit
	[ -f "$SYSTEMD_DIR/$SERVICE" ] || fail "This folder does not have an installed SlowDNS service"
	systemctl stop "$SERVICE"
	systemctl disable "$SERVICE"
	rm -f "$SYSTEMD_DIR/$SERVICE"
	systemctl daemon-reload
	printf 'Service removed. The binary, configuration, and keys remain in %s\n' "$WORK_DIR"
}

main() {
	local action="${1:-}"
	if [ "$action" = __network ]; then shift; network_hook "$@"; return; fi
	[ "$#" -le 1 ] || fail "Use install, update, reinstall, or uninstall; see --help for examples"
	case "$action" in -h|-help|--help) help; return ;; esac
	check_host
	if [ -z "$action" ]; then
		printf '1. Install\n2. Uninstall\n3. Update\n4. Reinstall\n'
		ask Choice 1 action
	fi
	case "$action" in
		1|install) install_service ;;
		2|uninstall) uninstall_service ;;
		3|update) REGEN_UNIT=1; install_service ;;
		4|reinstall) REGEN_UNIT=1; RESET_CONFIG=1; install_service ;;
		*) fail "Choose Install, Uninstall, Update, or Reinstall" ;;
	esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then main "$@"; fi
SLOWDNS_INSTALL_SH_EOF
}

main() {
	parse_args "$@"
	if [ "$ACTION_SET" = 0 ] && [ -t 0 ] && [ "$(id -u)" = 0 ]; then choose_action; fi
	case "$ACTION" in
		install|update) do_install ;;
		reinstall) do_reinstall ;;
		uninstall) do_uninstall ;;
		status)    do_status ;;
	esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then main "$@"; fi
