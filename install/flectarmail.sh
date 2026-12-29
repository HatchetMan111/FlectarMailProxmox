#!/usr/bin/env bash
# =============================================================================
#  📬  Flectar Mail – One-Click-Installer (Proxmox VE)
#  Repo:  https://github.com/HatchetMan111/FlectarMailProxmox
#  App:   https://github.com/flectar/mail (Rust + Slint, AGPL-3.0)
#
#  Flectar Mail ist ein nativer Desktop-Mail-Client (IMAP, POP3, SMTP, JMAP,
#  CalDAV, CardDAV) – kein Webdienst. Der Installer legt deshalb einen
#  unprivilegierten Debian-13-LXC mit XFCE-Desktop und xrdp an, installiert
#  das offizielle .deb-Release von GitHub, legt einen Desktop-Benutzer an
#  (Autostart von Flectar Mail) und macht den Desktop per RDP (Port 3389)
#  erreichbar.
#
#  Architektur im Container:
#    - Debian 13 (Fallback 12), unprivileged, onboot 1
#    - XFCE-Desktop + xrdp/xorgxrdp (Port 3389, Benutzer flectar)
#    - gnome-keyring (Secret Service) + xdg-desktop-portal-gtk (OAuth-Login)
#    - firefox-esr als Standardbrowser für den OAuth-Login im RDP-Session
#    - Flectar Mail als .deb vom offiziellen GitHub-Release (x64/arm64)
#
#  Installation (auf dem Proxmox-Host als root):
#    bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/FlectarMailProxmox/main/install/flectarmail.sh)"
#
#  Optionen (direkt hinter dem schließenden Anführungszeichen):
#    ... " --id 150 --memory 2048 --rootfs 10 --ip 192.168.1.50/24 --gateway 192.168.1.1
#
#  Update / Status / Deinstall / Debug:
#    ... " --update   |   ... " --status   |   ... " --uninstall   |   ... " --debug
# =============================================================================

# shellcheck disable=SC1111  # deutsche Anführungszeichen sind Absicht
set -Eeuo pipefail

# ── Defaults / Metadaten ────────────────────────────────────────────────────
INSTALLER_VERSION="1.0.0"
APP_NAME="Flectar Mail"
APP_SLUG="flectarmail"
SERVICE_NAME="xrdp"
RDP_PORT="3389"
# shellcheck disable=SC2034  # Repo-Metadaten für Doku/Summary
REPO_OWNER="HatchetMan111"
# shellcheck disable=SC2034
REPO_NAME="FlectarMailProxmox"
# shellcheck disable=SC2034
REPO_BRANCH="main"
UPSTREAM_OWNER="flectar"
UPSTREAM_REPO="mail"
TZ_NAME="${TZ_NAME:-Europe/Berlin}"
LOCALE_NAME="${LOCALE_NAME:-de_DE.UTF-8}"

# shellcheck disable=SC2016  # Absicht: Literal für Ausgabe/Hinweise
ONE_LINER='bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/FlectarMailProxmox/main/install/flectarmail.sh)"'

# Desktop-/RDP-Zugang
RDP_USER_EXPLICIT=0
if [[ -n "${RDP_USER:-}" ]]; then RDP_USER_EXPLICIT=1; fi
RDP_USER="${RDP_USER:-flectar}"
RDP_PASSWORD="${RDP_PASSWORD:-}"
RDP_PASSWORD_KNOWN="false"
if [[ -n "$RDP_PASSWORD" ]]; then RDP_PASSWORD_KNOWN="true"; fi

# Container-Defaults (XFCE + Firefox + Flectar Mail; Mail-Cache braucht Platz)
CT_ID="${CTID:-}"
CT_HOSTNAME="${CT_HOSTNAME:-flectarmail}"
CT_STORAGE="${STORAGE:-}"          # leer = automatisch (Thin-Pool bevorzugt)
CT_ROOTFS="${DISK:-10}"            # GB – Debian + XFCE + Firefox + Flectar Mail + Mail-Cache
CT_CORES="${CPU:-2}"               # vCPU
CT_MEMORY="${RAM:-2048}"           # MB
CT_SWAP="${SWAP:-1024}"            # MB
CT_BRIDGE="${BRIDGE:-vmbr0}"
CT_IP="${STATIC_IP:-}"             # z. B. 192.168.1.50/24, leer = DHCP
CT_GATEWAY="${GATEWAY:-}"          # z. B. 192.168.1.1 (nur bei statischer IP)
CT_PASSWORD="${CT_PASSWORD:-}"
CT_SSHKEY="${SSHKEY:-}"            # Pfad ODER URL zu einer Public-Key-Datei
SSH_KEY_FILE=""
CT_UNPRIV="${UNPRIV:-1}"           # 1 = unprivileged (empfohlen)
EXISTING_CT_ID=""

# Aktionen
UPDATE="false"
UNINSTALL="false"
STATUS_CHECK="false"
FORCE_RECREATE="false"
ASSUME_YES="false"
NON_INTERACTIVE=0

# Laufzeit-Zustand
TMP_DIR=""
CT_IP_ADDR=""
TEMPLATE_VOLID=""
TEMPLATE_STORAGE=""
CURRENT_STAGE="Initialisierung"
ERROR_REPORTED="0"
TMP_DIR=$(mktemp -d /tmp/flectarmail-install.XXXXXX)

# ── Farben & Logging ────────────────────────────────────────────────────────
if [[ -t 1 ]]; then
  GN=$'\033[1;32m'; YW=$'\033[1;33m'; RD=$'\033[1;31m'
  BL=$'\033[1;34m'; CY=$'\033[1;36m'; BOLD=$'\033[1m'; CL=$'\033[0m'
else
  GN=""; YW=""; RD=""; BL=""; CY=""; BOLD=""; CL=""
fi
info()  { printf '%s[INFO]%s %s\n' "$BL" "$CL" "$*"; }
ok()    { printf '%s[ OK ]%s %s\n' "$GN" "$CL" "$*"; }
warn()  { printf '%s[WARN]%s %s\n' "$YW" "$CL" "$*" >&2; }
err()   { printf '%s[FAIL]%s %s\n' "$RD" "$CL" "$*" >&2; }
header(){ printf '\n%s━━━ %s ━━━%s\n' "$CY" "$*" "$CL"; }
die() {
  local line="${BASH_LINENO[0]:-$LINENO}"
  err "$*"
  if [[ "${ERROR_REPORTED:-0}" != "1" ]]; then
    on_error 1 "$line" "die: $*"
  fi
  exit 1
}

# ── Aufräumen & vollständige Fehlerkette ────────────────────────────────────
cleanup() {
  if [[ -n "${TMP_DIR:-}" && -d "${TMP_DIR:-}" ]]; then
    rm -rf "$TMP_DIR"
  fi
}

on_error() {
  local exit_code=$1 line=$2 cmd=$3
  ERROR_REPORTED="1"
  trap - ERR
  {
    printf '\n==================== FEHLER ====================\n'
    printf 'Exit-Code : %s\n' "$exit_code"
    printf 'Zeile     : %s\n' "$line"
    printf 'Befehl    : %s\n' "$cmd"
    printf 'Phase     : %s\n' "$CURRENT_STAGE"
    printf 'CTID      : %s\n' "${CT_ID:-<noch nicht gesetzt>}"
    printf '================================================\n'
    if [[ -n "${CT_ID:-}" ]] && command -v pct >/dev/null 2>&1; then
      if pct status "$CT_ID" &>/dev/null; then
        printf '\n--- Container-Diagnose (%s) ---\n' "$CT_ID"
        pct status "$CT_ID" 2>&1 || true
        if pct status "$CT_ID" 2>/dev/null | grep -q running; then
          pct exec "$CT_ID" -- systemctl status "$SERVICE_NAME" --no-pager -l 2>&1 || true
          pct exec "$CT_ID" -- journalctl -u "$SERVICE_NAME" -n 30 --no-pager 2>&1 || true
          pct exec "$CT_ID" -- sh -c 'ss -ltnp 2>/dev/null | head -n 20; tail -n 30 /var/log/flectarmail-setup.log 2>/dev/null || true' 2>&1 || true
        fi
      fi
    fi
    printf 'Komplette Ausgabe steht oben. Container bleibt zur Inspektion bestehen:\n'
    printf '  pct enter %s\n' "${CT_ID:-<id>}"
    printf 'Für den vollen bash -x-Trace erneut mit --debug starten.\n'
  } >&2
}

on_exit() {
  local ec=$?
  if (( ec != 0 )) && [[ "${ERROR_REPORTED:-0}" != "1" ]]; then
    on_error "$ec" "${BASH_LINENO[0]:-$LINENO}" "(Exit ohne ERR-Trap)"
  fi
  cleanup
}
trap on_exit EXIT
trap 'on_error "$?" "$LINENO" "$BASH_COMMAND"' ERR

# ── Hilfe ───────────────────────────────────────────────────────────────────
usage() {
  cat <<EOF
${APP_NAME} – Proxmox-VE-Installer (v${INSTALLER_VERSION})
Legt einen LXC mit XFCE-Desktop + xrdp an und installiert Flectar Mail (.deb).

  bash flectarmail.sh [Optionen]

Aktion (ohne Angabe = Installation):
  --update             Vorhandene Installation aktualisieren (App neu installieren, /home bleibt)
  --uninstall          Container stoppen und löschen (Mail-Daten gehen verloren)
  --status             Status der Installation anzeigen
  --debug              Bash-Trace (set -x) für vollständige Fehlersuche
  --non-interactive    Keine Rückfragen, Defaults + Umgebungsvariablen verwenden
  --yes, -y            Rückfragen überspringen (z. B. bei --uninstall)

Container:
  --id ID              Container-ID (Default: nächste freie ID via pvesh nextid)
  --hostname NAME      Container-Hostname (Default: ${CT_HOSTNAME})
  --storage NAME       Storage fürs rootfs (Default: automatisch, Thin-Pool bevorzugt)
  --rootfs GB          Disk-Größe in GB (Default: ${CT_ROOTFS}, min. 6)
  --cores N            vCPUs (Default: ${CT_CORES})
  --memory MB          RAM in MB (Default: ${CT_MEMORY})
  --swap MB            Swap in MB (Default: ${CT_SWAP})
  --bridge BR          Netzwerk-Bridge (Default: ${CT_BRIDGE})
  --ip CIDR            Statt DHCP, z. B. 192.168.1.50/24 (+ --gateway 192.168.1.1)
  --gateway GW         Gateway für statische IP
  --password PW        Root-Passwort des CTs (Default: automatisch generiert)
  --sshkey PFAD|URL    Public-Key-Datei oder URL – SSH-Login als root im CT
  --privileged         Privileged Container (nicht empfohlen)
  --unprivileged       Unprivileged Container (Default)
  --force              Vorhandenen CT gleichen Hostnamens löschen und neu anlegen
  --tz ZONE            Zeitzone im Container (Default: ${TZ_NAME})

Desktop / RDP:
  --rdp-user NAME      Desktop-Benutzer für die RDP-Anmeldung (Default: ${RDP_USER})
  --rdp-password PW    Passwort des Desktop-Benutzers (Default: automatisch generiert)
  --locale NAME        Locale im Container (Default: ${LOCALE_NAME})

Umgebungsvariablen: CTID CPU RAM DISK SWAP UNPRIV BRIDGE STATIC_IP GATEWAY STORAGE
                    CT_PASSWORD SSHKEY TZ_NAME LOCALE_NAME RDP_USER RDP_PASSWORD
EOF
}

# ── Argumente ───────────────────────────────────────────────────────────────
need_val() {
  if (( $2 < 2 )); then
    err "Option $1 braucht einen Wert."
    usage >&2
    exit 1
  fi
}

parse_args() {
  # ECHTES bash -c-Muster: Optionen hinter dem schließenden Anführungszeichen
  # landen als $0 beim Script – wieder einsortieren. Bei `bash -c "..." --
  # --update` ist $0 dagegen der Trenner "--" (Optionen stehen schon in $@).
  if [[ "${0:-}" == --* && "${0:-}" != "--" ]]; then
    set -- "$0" "$@"
  fi

  local -a norm=()
  local a
  for a in "$@"; do
    if [[ "$a" == --*=* ]]; then
      norm+=("${a%%=*}" "${a#*=}")
    else
      norm+=("$a")
    fi
  done
  set -- ${norm[@]+"${norm[@]}"}

  while (($#)); do
    case "$1" in
      --id|--ctid)       need_val "$1" "$#"; CT_ID="$2"; shift 2 ;;
      --hostname)        need_val "$1" "$#"; CT_HOSTNAME="$2"; shift 2 ;;
      --storage)         need_val "$1" "$#"; CT_STORAGE="$2"; shift 2 ;;
      --rootfs)          need_val "$1" "$#"; CT_ROOTFS="$2"; shift 2 ;;
      --cores)           need_val "$1" "$#"; CT_CORES="$2"; shift 2 ;;
      --memory)          need_val "$1" "$#"; CT_MEMORY="$2"; shift 2 ;;
      --swap)            need_val "$1" "$#"; CT_SWAP="$2"; shift 2 ;;
      --bridge)          need_val "$1" "$#"; CT_BRIDGE="$2"; shift 2 ;;
      --ip)              need_val "$1" "$#"; CT_IP="$2"; shift 2 ;;
      --gateway)         need_val "$1" "$#"; CT_GATEWAY="$2"; shift 2 ;;
      --password)        need_val "$1" "$#"; CT_PASSWORD="$2"; shift 2 ;;
      --sshkey)          need_val "$1" "$#"; CT_SSHKEY="$2"; shift 2 ;;
      --tz)              need_val "$1" "$#"; TZ_NAME="$2"; shift 2 ;;
      --rdp-user)        need_val "$1" "$#"; RDP_USER="$2"; RDP_USER_EXPLICIT=1; shift 2 ;;
      --rdp-password)    need_val "$1" "$#"; RDP_PASSWORD="$2"; RDP_PASSWORD_KNOWN="true"; shift 2 ;;
      --locale)          need_val "$1" "$#"; LOCALE_NAME="$2"; shift 2 ;;
      --privileged)      CT_UNPRIV="0"; shift ;;
      --unprivileged)    CT_UNPRIV="1"; shift ;;
      --force)           FORCE_RECREATE="true"; shift ;;
      --yes|-y)          ASSUME_YES="true"; shift ;;
      --non-interactive) NON_INTERACTIVE=1; ASSUME_YES="true"; shift ;;
      --update)          UPDATE="true"; shift ;;
      --uninstall)       UNINSTALL="true"; shift ;;
      --status)          STATUS_CHECK="true"; shift ;;
      --debug|-x)        set -x; shift ;;
      --)                shift ;;
      -h|--help)         usage; exit 0 ;;
      -*)                err "Unbekannte Option: $1"; usage >&2; exit 1 ;;
      *)                 err "Unerwartetes Argument: $1"; usage >&2; exit 1 ;;
    esac
  done
}

validate_args() {
  local pair name val
  for pair in "CPU:$CT_CORES" "RAM:$CT_MEMORY" "Disk:$CT_ROOTFS" "Swap:$CT_SWAP"; do
    name="${pair%%:*}"
    val="${pair#*:}"
    if ! [[ "$val" =~ ^[0-9]+$ ]] || (( val < 1 )); then
      die "Ungültiger Wert für ${name}: '${val}' (positive Zahl erwartet)."
    fi
  done
  if (( CT_ROOTFS < 6 )); then
    die "Disk muss mindestens 6 GB groß sein (ist: ${CT_ROOTFS}; XFCE + Browser + Mail-Cache)."
  fi
  if [[ "$CT_UNPRIV" != "0" && "$CT_UNPRIV" != "1" ]]; then
    die "UNPRIV muss 0 oder 1 sein (ist: '$CT_UNPRIV')."
  fi
  if ! [[ "$CT_HOSTNAME" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]]; then
    die "Ungültiger Hostname '$CT_HOSTNAME' (nur a–z, 0–9 und -; max. 63 Zeichen)."
  fi
  if [[ ${#CT_HOSTNAME} -gt 63 ]]; then
    die "Hostname zu lang (max. 63 Zeichen)."
  fi
  if ! [[ "$CT_BRIDGE" =~ ^[A-Za-z0-9._-]+$ ]]; then
    die "Ungültige Bridge '$CT_BRIDGE'."
  fi
  if [[ -n "$CT_IP" ]]; then
    if ! [[ "$CT_IP" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$ ]]; then
      die "Ungültige statische IP '$CT_IP' (CIDR erwartet, z. B. 192.168.1.50/24)."
    fi
    if [[ -n "$CT_GATEWAY" ]] && ! [[ "$CT_GATEWAY" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
      die "Ungültiges Gateway '$CT_GATEWAY' (IPv4 erwartet)."
    fi
  elif [[ -n "$CT_GATEWAY" ]]; then
    die "--gateway erfordert eine statische IP (--ip CIDR)."
  fi
  if [[ -n "$CT_ID" ]] && ! [[ "$CT_ID" =~ ^[0-9]+$ ]]; then
    die "CT-ID muss numerisch sein (ist: '$CT_ID')."
  fi
  if [[ -n "$TZ_NAME" ]] && ! [[ "$TZ_NAME" =~ ^[A-Za-z0-9_+./-]+$ ]]; then
    die "Ungültige Zeitzone '${TZ_NAME}'."
  fi
  if ! [[ "$RDP_USER" =~ ^[a-z][a-z0-9-]{1,30}$ ]] || [[ "$RDP_USER" == "root" ]]; then
    die "Ungültiger RDP-Benutzer '${RDP_USER}' (2–31 Zeichen: a–z, 0–9, -; nicht root)."
  fi
  if [[ -n "$RDP_PASSWORD" ]]; then
    if [[ "$RDP_PASSWORD" == *:* || "$RDP_PASSWORD" == *$'\n'* || "$RDP_PASSWORD" == *$'\r'* ]]; then
      die "Ungültiges RDP-Passwort (darf keinen Doppelpunkt und keine Zeilenumbrüche enthalten)."
    fi
    if [[ ${#RDP_PASSWORD} -gt 128 ]]; then
      die "RDP-Passwort zu lang (max. 128 Zeichen)."
    fi
  fi
  if [[ -n "$LOCALE_NAME" ]] && ! [[ "$LOCALE_NAME" =~ ^[A-Za-z0-9_.@-]+$ ]]; then
    die "Ungültige Locale '${LOCALE_NAME}'."
  fi
}

require_root() {
  if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
    die "Bitte als root ausführen (Proxmox-Shell oder sudo -i)."
  fi
}

require_pct() {
  if ! command -v pct >/dev/null 2>&1; then
    die "pct nicht gefunden – das Script muss auf einem Proxmox-VE-Host laufen."
  fi
}

gen_password() {
  local pw=""
  pw=$(openssl rand -base64 12 2>/dev/null | tr -d '/+=' | cut -c1-16 || true)
  if [[ -z "$pw" ]]; then pw="flectar$(date +%s)"; fi
  printf '%s\n' "$pw"
}

# ── Proxmox-Helfer ──────────────────────────────────────────────────────────
id_in_use() {
  local id="$1"
  if pct status "$id" &>/dev/null; then return 0; fi
  if qm status "$id" &>/dev/null; then return 0; fi
  if pct list 2>/dev/null | awk -v id="$id" 'NR>1 && $1==id {found=1} END {exit !found}'; then return 0; fi
  if qm list 2>/dev/null | awk -v id="$id" '$1==id {found=1} END {exit !found}'; then return 0; fi
  return 1
}

find_ct_id_by_hostname() {
  local id="" cid=""
  id=$(pct list 2>/dev/null | awk -v h="$CT_HOSTNAME" 'NR>1 && $1 ~ /^[0-9]+$/ && $NF == h {print $1; exit}' || true)
  if [[ -z "$id" ]]; then
    while read -r cid; do
      [[ "$cid" =~ ^[0-9]+$ ]] || continue
      if pct config "$cid" 2>/dev/null | grep -qx "hostname: $CT_HOSTNAME"; then
        id="$cid"
        break
      fi
    done < <(pct list 2>/dev/null | awk 'NR>1 && $1 ~ /^[0-9]+$/ {print $1}' || true)
  fi
  printf '%s\n' "$id"
}

find_free_id() {
  local id=""
  id=$(pvesh get /cluster/nextid --output-format json 2>/dev/null | tr -d '"[:space:]' || true)
  if ! [[ "$id" =~ ^[0-9]+$ ]] || (( id < 100 )); then id=100; fi
  while id_in_use "$id"; do id=$((id + 1)); done
  printf '%s\n' "$id"
}

ctid_problem() {
  local id="$1"
  if ! [[ "$id" =~ ^[0-9]+$ ]]; then echo "muss numerisch sein"; return 0; fi
  if (( id < 100 || id > 999999999 )); then echo "muss zwischen 100 und 999999999 liegen"; return 0; fi
  if [[ -n "${EXISTING_CT_ID:-}" && "$id" == "$EXISTING_CT_ID" && "$FORCE_RECREATE" == "true" ]]; then
    return 0
  fi
  if id_in_use "$id"; then echo "ist bereits belegt (CT oder VM)"; return 0; fi
  return 0
}

validate_ctid_for_install() {
  local id="$1" problem=""
  problem=$(ctid_problem "$id")
  if [[ -n "$problem" ]]; then
    die "Ungültige CT-ID '${id}': ${problem}."
  fi
}

get_ct_ip() {
  local id="$1"
  if [[ -n "${CT_IP_ADDR:-}" ]]; then echo "$CT_IP_ADDR"; return 0; fi
  if [[ -n "$CT_IP" ]]; then echo "${CT_IP%%/*}"; return 0; fi
  pct exec "$id" -- hostname -I 2>/dev/null | awk '{print $1}' || true
}

get_ct_rdp_user() {
  local id="$1" u=""
  u=$(pct exec "$id" -- sh -c 'sed -n "s/^RDP_USER=//p" /etc/flectar-mail.conf 2>/dev/null | head -n1' 2>/dev/null \
      | tr -d '[:space:]' || true)
  if [[ -n "$u" ]]; then echo "$u"; fi
}

wait_for_ct_ip() {
  CURRENT_STAGE="Container-Start"
  local id="$1" i ip=""
  for ((i = 1; i <= 60; i++)); do
    if pct status "$id" 2>/dev/null | grep -q running; then
      if [[ -n "$CT_IP" ]]; then
        ip="${CT_IP%%/*}"
        break
      fi
      ip=$(pct exec "$id" -- hostname -I 2>/dev/null | awk '{print $1}' || true)
      if [[ -n "$ip" ]]; then break; fi
    fi
    sleep 1
  done
  if [[ -z "$ip" ]]; then
    pct status "$id" 2>&1 || true
    pct exec "$id" -- ip addr 2>&1 || true
    die "Container ${id} läuft nicht oder hat keine IPv4-Adresse erhalten."
  fi
  CT_IP_ADDR="$ip"
  ok "Container-IP: ${ip}"
}

verify_ct_started() {
  CURRENT_STAGE="Container-Start"
  local id="$1" i state=""
  for ((i = 1; i <= 20; i++)); do
    state=$(pct status "$id" 2>/dev/null || true)
    if [[ "$state" == *running* ]]; then
      ok "Container ${id} läuft"
      return 0
    fi
    sleep 1
  done
  die "Container ${id} läuft nach pct create nicht (Status: ${state:-unbekannt}).
  Häufigste Ursache: falsche Architektur des Templates (Host: $(uname -m), Template: ${TEMPLATE_VOLID:-unbekannt}).
  Prüfe: pct config ${id} | grep -E 'rootfs|arch' && pveam list local"
}

verify_onboot() {
  local id="$1" val=""
  val=$(pct config "$id" 2>/dev/null | awk -F': ' '/^onboot:/ {print $2; exit}' || true)
  if [[ "$val" == "1" ]]; then
    ok "onboot: 1 gesetzt"
  else
    warn "onboot konnte nicht auf 1 gesetzt werden (ist: '${val:-?}')"
  fi
}

verify_ct_dns() {
  CURRENT_STAGE="DNS-Prüfung"
  local id="$1" ok_count=0 tries=0 host_ns="" ns_list=""
  info "Prüfe DNS im Container (3x hintereinander) ..."
  while true; do
    if pct exec "$id" -- getent hosts github.com >/dev/null 2>&1; then
      ok_count=$((ok_count + 1))
      if (( ok_count >= 3 )); then
        ok "DNS im Container funktioniert (3x bestätigt)"
        return 0
      fi
    else
      ok_count=0
    fi
    tries=$((tries + 1))
    if (( tries >= 10 )); then break; fi
    sleep 2
  done

  host_ns=$(grep -h '^nameserver' /etc/resolv.conf 2>/dev/null | awk '{print $2}' | grep -v '^127\.' | head -n1 || true)
  ns_list="1.1.1.1 8.8.8.8 9.9.9.9"
  if [[ -n "$host_ns" ]]; then ns_list="${host_ns} ${ns_list}"; fi
  warn "DNS im Container gestört – schreibe Fallback-Nameserver (${ns_list}) nach /etc/resolv.conf"
  # shellcheck disable=SC2086  # ns_list ist eine bewusst leerzeichengetrennte Liste
  pct exec "$id" -- sh -c "printf 'nameserver %s\n' ${ns_list} > /etc/resolv.conf"
  pct exec "$id" -- bash -c 'mkdir -p /etc/dhcp/dhclient-enter-hooks.d && printf "make_resolv_conf() { :; }\n" > /etc/dhcp/dhclient-enter-hooks.d/no-dns' || true
  if pct exec "$id" -- getent hosts github.com >/dev/null 2>&1; then
    ok "DNS-Fallback aktiv und gegen DHCP-Überschreiben geschützt – Auflösung funktioniert"
    return 0
  fi
  die "DNS im Container weiterhin ohne Funktion (auch mit Fallback).
  Prüfe: pct exec ${id} -- cat /etc/resolv.conf && pct exec ${id} -- ping -c2 1.1.1.1
  Firewall/Router: ausgehende DNS-Anfragen (Port 53) am Bridge-Netz erlauben."
}

ensure_ct_running() {
  local id="$1" state=""
  state=$(pct status "$id" 2>/dev/null || echo "unknown")
  if [[ "$state" == *running* ]]; then return 0; fi
  warn "Container ${id} läuft nicht (Status: ${state}) – starte ihn ..."
  if ! pct start "$id"; then
    die "Container ${id} konnte nicht gestartet werden. Manuell prüfen: pct start ${id}"
  fi
  CT_IP_ADDR=""
  wait_for_ct_ip "$id"
}

resolve_ct_id_or_die() {
  if [[ -n "$CT_ID" ]]; then
    if ! [[ "$CT_ID" =~ ^[0-9]+$ ]]; then
      die "CT-ID '${CT_ID}' ist nicht numerisch."
    fi
    if ! id_in_use "$CT_ID"; then
      die "Container ${CT_ID} existiert nicht."
    fi
  else
    CT_ID=$(find_ct_id_by_hostname || true)
    if [[ -z "$CT_ID" ]]; then
      die "Kein Container mit Hostname '${CT_HOSTNAME}' gefunden.
  Installieren: ${ONE_LINER}"
    fi
  fi
}

resolve_sshkey() {
  if [[ -z "$CT_SSHKEY" ]]; then return 0; fi
  local src="$CT_SSHKEY"
  if [[ "$src" == http://* || "$src" == https://* ]]; then
    info "Lade SSH-Public-Key herunter ..."
    if ! curl -fsSL --retry 3 "$src" -o "$TMP_DIR/sshkey.pub"; then
      die "SSH-Key-URL nicht ladbar: ${src}"
    fi
  elif [[ -f "$src" ]]; then
    if ! cp "$src" "$TMP_DIR/sshkey.pub"; then
      die "SSH-Key-Datei nicht lesbar: ${src}"
    fi
  else
    die "SSH-Key-Datei nicht gefunden: ${src}"
  fi
  if [[ ! -s "$TMP_DIR/sshkey.pub" ]]; then
    die "SSH-Key-Datei ist leer: ${src}"
  fi
  SSH_KEY_FILE="$TMP_DIR/sshkey.pub"
  ok "SSH-Public-Key wird in den Container installiert (ssh-key-Login als root)"
}

# ── Storage: Thin-Pools zuerst, Host-Root vermeiden ─────────────────────────
select_storage() {
  CURRENT_STAGE="Storage-Auswahl"
  local listing="" names=""
  listing=$(pvesm status --content rootdir 2>/dev/null || true)
  if [[ -z "$listing" ]]; then
    die "pvesm status --content rootdir lieferte keine Storage-Liste. Läuft das Script auf einem Proxmox-Host?"
  fi
  names=$(awk 'NR>1 {print $1}' <<< "$listing")
  if [[ -n "$CT_STORAGE" ]]; then
    if [[ $'\n'"$names"$'\n' != *$'\n'"$CT_STORAGE"$'\n'* ]]; then
      die "Storage '${CT_STORAGE}' existiert nicht oder unterstützt kein rootdir (pvesm status --content rootdir).
  Verfügbar: $(tr '\n' ' ' <<< "$names")"
    fi
    ok "Storage (explizit): ${CT_STORAGE}"
    return 0
  fi

  # pvesm status: Name Type Status Total Used Available %. PVE 9 druckt KiB
  # (Header enthält "KiB"), ältere Versionen Bytes – der Header verrät die Einheit.
  local -a rows=()
  mapfile -t rows < <(pvesm status --content rootdir 2>/dev/null | LC_ALL=C awk '
    NR==1 { kib = ($0 ~ /KiB/) ? 1 : 0; next }
    $3 != "active" { next }
    {
      total = $4 + 0
      avail = $(NF-1) + 0
      div = kib ? 1048576 : 1073741824
      printf "%s %s %.1f %.1f\n", $1, $2, total / div, avail / div
    }')

  local thin_pick="" thin_pick_avail="" other_pick="" other_pick_avail=""
  local row name type total_gb avail_gb reserve_gb fits
  for row in "${rows[@]}"; do
    read -r name type total_gb avail_gb <<< "$row"
    case "$type" in
      lvmthin|zfspool|btrfs)
        # Thin-Pool nur wählen, wenn nach der Disk mind. 25 % (min. 5 GB) frei bleiben.
        reserve_gb=$(LC_ALL=C awk -v t="$total_gb" 'BEGIN { r = t + 0; r = r * 0.25; if (r < 5) r = 5; printf "%.1f", r }')
        fits=$(LC_ALL=C awk -v a="$avail_gb" -v d="$CT_ROOTFS" -v r="$reserve_gb" \
          'BEGIN { a += 0; d += 0; r += 0; print (a - d >= r) ? "1" : "0" }')
        if [[ "$fits" == "1" ]] && [[ -z "$thin_pick" ]]; then thin_pick="$name"; thin_pick_avail="$avail_gb"; fi
        ;;
      dir|lvm)
        fits=$(LC_ALL=C awk -v a="$avail_gb" -v d="$CT_ROOTFS" 'BEGIN { a += 0; d += 0; print (a >= d) ? "1" : "0" }')
        if [[ "$fits" == "1" ]] && [[ -z "$other_pick" ]]; then other_pick="$name"; other_pick_avail="$avail_gb"; fi
        ;;
    esac
  done

  if [[ -n "$thin_pick" ]]; then
    CT_STORAGE="$thin_pick"
    ok "Storage automatisch gewählt: ${CT_STORAGE} (Thin-Pool, ${thin_pick_avail} GB frei, Reserve ≥ 25 %/5 GB)"
  elif [[ -n "$other_pick" ]]; then
    CT_STORAGE="$other_pick"
    warn "Kein Thin-Pool mit ausreichender Reserve – nutze '${CT_STORAGE}' (${other_pick_avail} GB frei)."
  else
    die "Kein Storage hat genug freien Platz für ${CT_ROOTFS} GB (Thin-Pool zusätzlich mit 25 %/mind. 5 GB Reserve).
  pvesm status prüfen, aufräumen, kleineres Disk wählen oder --storage explizit setzen."
  fi
}

choose_template_storage() {
  local listing="" names="" name=""
  listing=$(pvesm status --content vztmpl 2>/dev/null || true)
  if [[ -z "$listing" ]]; then
    die "Kein Storage mit vztmpl-Unterstützung gefunden (pvesm status --content vztmpl).
  Lege Templates auf 'local' ab oder ergänze einen passenden Storage."
  fi
  names=$(awk 'NR>1 {print $1}' <<< "$listing")
  if [[ $'\n'"$names"$'\n' == *$'\n'"local"$'\n'* ]]; then
    printf 'local\n'
    return 0
  fi
  name=$(awk 'NR>1 {print $1; exit}' <<< "$listing")
  printf '%s\n' "$name"
}

# ── Template (arch-bewusst, Debian 13 bevorzugt, 12 als Fallback) ───────────
host_arch() {
  local m=""
  m=$(uname -m 2>/dev/null || echo x86_64)
  case "$m" in
    x86_64|amd64) echo "amd64" ;;
    aarch64|arm64) echo "arm64" ;;
    *) echo "$m" ;;
  esac
}

select_template() {
  CURRENT_STAGE="Template"
  local arch="" existing="" avail="" tpl="" ver="" pattern="" list=""
  arch=$(host_arch)
  info "Host-Architektur: ${arch}"
  TEMPLATE_STORAGE=$(choose_template_storage)
  info "Template-Storage: ${TEMPLATE_STORAGE}"

  # Vorhandenes Debian-13/12-Template bevorzugen (kein Download).
  list=$(pveam list "$TEMPLATE_STORAGE" 2>/dev/null || true)
  for ver in 13 12; do
    existing=$(awk '{print $1}' <<< "$list" \
      | grep -E "debian-${ver}[^ ]*standard[^ ]*_${arch}\.tar" | sort -V | tail -n1 || true)
    if [[ -n "$existing" ]]; then
      TEMPLATE_VOLID="$existing"
      ok "Template (vorhanden): ${TEMPLATE_VOLID}"
      return 0
    fi
  done

  info "Aktualisiere Template-Liste (pveam update)"
  pveam update >/dev/null 2>&1 || true
  avail=$(pveam available --section system 2>/dev/null || true)
  if [[ -z "$avail" ]]; then
    avail=$(pveam available 2>/dev/null || true)
  fi

  for ver in 13 12; do
    pattern="debian-${ver}[^ ]*standard[^ ]*_${arch}\\.tar"
    tpl=$(awk '{print $2}' <<< "$avail" | grep -E "$pattern" | sort -V | tail -n1 || true)
    if [[ -n "$tpl" ]]; then break; fi
  done
  if [[ -z "$tpl" ]]; then
    die "Kein Debian-13/12-Template für Architektur '${arch}' in pveam available gefunden.
  Prüfe: pveam available --section system | grep debian
  (Kein Fallback auf fremde Architektur – ein arm64-Template startet auf x86_64 nicht.)"
  fi

  info "Lade Template ${tpl} nach ${TEMPLATE_STORAGE} ..."
  pveam download "$TEMPLATE_STORAGE" "$tpl" >/dev/null 2>&1 || true
  list=$(pveam list "$TEMPLATE_STORAGE" 2>/dev/null || true)
  TEMPLATE_VOLID=$(awk -v t="$tpl" 'index($0, t) {print $1; exit}' <<< "$list" || true)
  if [[ -z "$TEMPLATE_VOLID" ]]; then
    die "Template ${tpl} wurde nach dem Download nicht in '${TEMPLATE_STORAGE}' gefunden (pveam list)."
  fi
  ok "Template geladen: ${TEMPLATE_VOLID}"
}

# ── Interaktive Abfragen ────────────────────────────────────────────────────
ask_text() {
  local prompt="$1" default="$2" __var="$3" answer=""
  if [[ -n "$default" ]]; then
    read -r -p "${prompt} [${default}]: " answer || answer=""
  else
    read -r -p "${prompt}: " answer || answer=""
  fi
  printf -v "$__var" '%s' "${answer:-$default}"
}

ask_positive_int() {
  local prompt="$1" default="$2" __var="$3" min="$4" max="$5" answer=""
  while true; do
    read -r -p "${prompt} [${default}]: " answer || answer=""
    answer="${answer:-$default}"
    if [[ "$answer" =~ ^[0-9]+$ ]] && (( answer >= min && answer <= max )); then
      printf -v "$__var" '%s' "$answer"
      return 0
    fi
    warn "Bitte eine Zahl zwischen ${min} und ${max} eingeben."
  done
}

ask_yes_no() {
  local prompt="$1" default="${2:-y}" answer=""
  while true; do
    read -r -p "${prompt} [j/N, Standard: ${default}]: " answer || answer=""
    answer="${answer:-$default}"
    case "${answer,,}" in
      j|ja|y|yes) return 0 ;;
      n|nein|no) return 1 ;;
      *) warn "Bitte j oder n eingeben." ;;
    esac
  done
}

prompt_install_options() {
  if (( NON_INTERACTIVE > 0 )) || [[ "$ASSUME_YES" == "true" ]] || [[ ! -t 0 ]]; then
    return 0
  fi
  header "⚙️  Einstellungen (Enter = Standardwert)"
  local input="" problem=""

  ask_text "Container-ID" "$CT_ID" input
  while true; do
    problem=$(ctid_problem "$input")
    if [[ -z "$problem" ]]; then CT_ID="$input"; break; fi
    warn "CT-ID '${input}': ${problem}"
    ask_text "Container-ID" "$CT_ID" input
  done

  ask_positive_int "CPU-Kerne" "$CT_CORES" CT_CORES 1 64
  ask_positive_int "RAM in MB" "$CT_MEMORY" CT_MEMORY 512 65536
  ask_positive_int "Disk in GB" "$CT_ROOTFS" CT_ROOTFS 6 512

  if ask_yes_no "Unprivileged Container (empfohlen)?" "j"; then
    CT_UNPRIV="1"
  else
    CT_UNPRIV="0"
    warn "Privileged Container: mehr Rechte im Host-Kernel. Nur wenn die App es zwingend braucht."
  fi

  ask_text "Statische IP in CIDR (leer = DHCP)" "${CT_IP:-}" CT_IP
  if [[ -n "$CT_IP" ]]; then
    ask_text "Gateway" "${CT_GATEWAY:-}" CT_GATEWAY
  fi

  ask_text "Root-Passwort für den Container (leer = generieren)" "" input
  if [[ -n "$input" ]]; then CT_PASSWORD="$input"; fi

  ask_text "Desktop-Benutzer für RDP" "$RDP_USER" input
  if [[ -n "$input" ]]; then RDP_USER="$input"; RDP_USER_EXPLICIT=1; fi

  ask_text "Passwort für ${RDP_USER} (leer = generieren)" "" input
  if [[ -n "$input" ]]; then RDP_PASSWORD="$input"; RDP_PASSWORD_KNOWN="true"; fi

  validate_args
}

# ── Container ───────────────────────────────────────────────────────────────
create_container() {
  CURRENT_STAGE="Container-Erstellung"
  local ip_opt="dhcp" net="" desc=""
  if [[ -n "$CT_IP" ]]; then
    ip_opt="$CT_IP"
    if [[ -n "$CT_GATEWAY" ]]; then ip_opt+=",gw=${CT_GATEWAY}"; fi
  fi
  net="name=eth0,bridge=${CT_BRIDGE},ip=${ip_opt}"
  desc="${APP_NAME} (${APP_SLUG}) - desktop mail client (XFCE + xrdp)"

  local -a args=(
    "$CT_ID" "$TEMPLATE_VOLID"
    --hostname "$CT_HOSTNAME"
    --cores "$CT_CORES"
    --memory "$CT_MEMORY"
    --swap "$CT_SWAP"
    --rootfs "${CT_STORAGE}:${CT_ROOTFS}"
    --net0 "$net"
    --unprivileged "$CT_UNPRIV"
    --features "nesting=1,keyctl=1"
    --onboot 1
    --start 1
    --password "$CT_PASSWORD"
    --description "$desc"
  )
  if [[ -n "$SSH_KEY_FILE" ]]; then
    args+=(--ssh-public-keys "$SSH_KEY_FILE")
  fi

  info "Erstelle Container ${CT_ID}: ${CT_CORES} vCPU, ${CT_MEMORY} MB RAM, ${CT_ROOTFS} GB Disk auf ${CT_STORAGE}, unprivileged=${CT_UNPRIV}"
  if ! pct create "${args[@]}"; then
    if pct status "$CT_ID" &>/dev/null; then
      pct destroy "$CT_ID" --purge >/dev/null 2>&1 || true
    fi
    die "pct create ${CT_ID} fehlgeschlagen."
  fi
  # onboot explizit setzen und später verifizieren (pct create kann es ignorieren).
  pct set "$CT_ID" --onboot 1 >/dev/null 2>&1 || true
  ok "Container ${CT_ID} erstellt und gestartet"
}

# ── In-Container-Setup-Script (idempotent) ─────────────────────────────────
# QUOTETER Heredoc ('INNEREOF') – nichts wird vom HOST-Script expandiert.
# Alle dynamischen Werte kommen als Umgebungsvariablen via `pct exec -- env …`;
# das RDP-Passwort wird als Datei /root/.flectar-rdp-password gepusht.
write_inner_script() {
  cat > "$TMP_DIR/setup-inner.sh" <<'INNEREOF'
#!/usr/bin/env bash
# =============================================================================
# Flectar Mail – In-Container-Setup (idempotent, safe für Update & Re-Run)
# Variablen via env: RDP_USER, TZ_NAME, LOCALE_NAME, HOST_DNS
# Passwort via Datei: /root/.flectar-rdp-password (leer = unverändert lassen)
# /home/<RDP_USER> bleibt bei einem Update unberührt.
# =============================================================================
set -Eeuo pipefail
trap 'echo "✘ Setup-Fehler: exit $? in Zeile $LINENO: $BASH_COMMAND" >&2' ERR
trap 'rm -f /root/.flectar-rdp-password' EXIT
export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C

err() { echo "✘ $1" >&2; }
die() { err "$1"; exit 1; }

: "${RDP_USER:?RDP_USER fehlt (env)}"
: "${HOST_DNS:?HOST_DNS fehlt (env)}"
: "${TZ_NAME:=Europe/Berlin}"
: "${LOCALE_NAME:=de_DE.UTF-8}"
RDP_PASSWORD=""
if [[ -f /root/.flectar-rdp-password ]]; then
  chmod 600 /root/.flectar-rdp-password 2>/dev/null || true
  RDP_PASSWORD=$(tr -d '\r\n' < /root/.flectar-rdp-password || true)
fi

apt_get() {
  local attempt
  for attempt in 1 2 3 4 5; do
    if apt-get -o Dpkg::Lock::Timeout=120 "$@"; then return 0; fi
    sleep 10
  done
  return 1
}

echo ">>> Pakete installieren (XFCE, xrdp, Keyring, Portal, Firefox) ..."
apt_get update -qq
dpkg --configure -a >/dev/null 2>&1 || true
apt_get install -y -qq --no-install-recommends \
  ca-certificates curl jq gnupg xdg-utils sudo locales tzdata \
  xrdp xorgxrdp xfce4 xfce4-terminal xfce4-notifyd dbus-x11 x11-xserver-utils \
  gnome-keyring libpam-gnome-keyring xdg-desktop-portal xdg-desktop-portal-gtk xdg-dbus-proxy \
  firefox-esr xvfb xauth scrot fonts-dejavu-core iproute2 procps >/dev/null

echo ">>> Zeitzone setzen (${TZ_NAME}) ..."
if command -v timedatectl >/dev/null 2>&1; then
  timedatectl set-timezone "${TZ_NAME}" >/dev/null 2>&1 || true
else
  ln -sf "/usr/share/zoneinfo/${TZ_NAME}" /etc/localtime 2>/dev/null || true
fi

echo ">>> Locale einrichten (${LOCALE_NAME}) ..."
if [[ -f /etc/locale.gen ]]; then
  sed -i -E 's/^#[[:space:]]*(de_DE\.UTF-8|en_US\.UTF-8)/\1/' /etc/locale.gen || true
  if ! grep -qE "^${LOCALE_NAME}[[:space:]]" /etc/locale.gen; then
    printf '%s UTF-8\n' "${LOCALE_NAME}" >> /etc/locale.gen
  fi
  locale-gen >/dev/null 2>&1 || true
  update-locale LANG="${LOCALE_NAME}" 2>/dev/null || true
fi

echo ">>> DNS festschreiben (DHCP-DNS ggf. unzuverlässig) ..."
mkdir -p /etc/dhcp/dhclient-enter-hooks.d
printf '# Flectar Mail: resolv.conf nicht von DHCP überschreiben lassen\nmake_resolv_conf() { :; }\n' > /etc/dhcp/dhclient-enter-hooks.d/no-dns
printf 'domain home.arpa\nsearch home.arpa\nnameserver %s\nnameserver 1.1.1.1\nnameserver 8.8.8.8\nnameserver 9.9.9.9\n' "${HOST_DNS}" > /etc/resolv.conf

echo ">>> Desktop-Benutzer ${RDP_USER} einrichten ..."
if ! id -u "$RDP_USER" >/dev/null 2>&1; then
  useradd -m -s /bin/bash "$RDP_USER"
fi
if getent group sudo >/dev/null 2>&1; then
  usermod -aG sudo "$RDP_USER" >/dev/null 2>&1 || true
fi
if [[ -n "$RDP_PASSWORD" ]]; then
  printf '%s:%s\n' "$RDP_USER" "$RDP_PASSWORD" | chpasswd
  rm -f /root/.flectar-rdp-password
fi
RDP_GROUP=$(id -gn "$RDP_USER")
HOME_DIR=$(getent passwd "$RDP_USER" | cut -d: -f6)
[[ -n "$HOME_DIR" && -d "$HOME_DIR" ]] || die "Home-Verzeichnis von ${RDP_USER} fehlt."
# WICHTIG: install -d legt Elternverzeichnisse als root an (hier .config) –
# xfconfd/xfce4-session brauchen .config aber im Besitz des Desktop-Users.
install -d -m 755 -o "$RDP_USER" -g "$RDP_GROUP" "$HOME_DIR/.config"
install -d -m 755 -o "$RDP_USER" -g "$RDP_GROUP" "$HOME_DIR/.config/autostart"
chown "$RDP_USER:$RDP_GROUP" "$HOME_DIR/.config" "$HOME_DIR/.config/autostart"

echo ">>> XFCE-Session, Autostart und Standardbrowser konfigurieren ..."
cat > "${HOME_DIR}/.xsession" <<'XSESSION'
#!/bin/sh
exec dbus-run-session -- startxfce4
XSESSION
chmod 755 "${HOME_DIR}/.xsession"
chown "$RDP_USER:$RDP_GROUP" "${HOME_DIR}/.xsession"

cat > "${HOME_DIR}/.config/autostart/flectar-mail.desktop" <<'AUTOSTART'
[Desktop Entry]
Type=Application
Name=Flectar Mail
Comment=Native desktop mail client
Exec=/usr/bin/flectar-mail
Icon=com.flectar.mail
Terminal=false
X-GNOME-Autostart-enabled=true
AUTOSTART
chmod 644 "${HOME_DIR}/.config/autostart/flectar-mail.desktop"
chown "$RDP_USER:$RDP_GROUP" "${HOME_DIR}/.config/autostart/flectar-mail.desktop"

if [[ ! -f "${HOME_DIR}/.config/mimeapps.list" ]]; then
  cat > "${HOME_DIR}/.config/mimeapps.list" <<'MIMEAPPS'
[Default Applications]
x-scheme-handler/http=firefox-esr.desktop
x-scheme-handler/https=firefox-esr.desktop
text/html=firefox-esr.desktop
MIMEAPPS
  chmod 644 "${HOME_DIR}/.config/mimeapps.list"
  chown "$RDP_USER:$RDP_GROUP" "${HOME_DIR}/.config/mimeapps.list"
fi

# Installer-Konfiguration (ohne Passwort) für --status/--update ablegen
cat > /etc/flectar-mail.conf <<CONF
RDP_USER=${RDP_USER}
LOCALE_NAME=${LOCALE_NAME}
CONF
chmod 644 /etc/flectar-mail.conf

echo ">>> Flectar-Mail-Release ermitteln (GitHub) ..."
case "$(uname -m)" in
  x86_64|amd64) PKG_ARCH="x64" ;;
  aarch64|arm64) PKG_ARCH="arm64" ;;
  *) die "Nicht unterstützte Architektur: $(uname -m)" ;;
esac

API_JSON=""
API_JSON=$(curl -fsSL --retry 3 -H 'Accept: application/vnd.github+json' \
  -H 'User-Agent: flectar-mail-proxmox-installer' \
  "https://api.github.com/repos/flectar/mail/releases/latest" 2>/dev/null || true)
TAG=""
ASSET_URL=""
if [[ -n "$API_JSON" ]] && command -v jq >/dev/null 2>&1; then
  TAG=$(printf '%s' "$API_JSON" | jq -r '.tag_name // empty' 2>/dev/null || true)
  ASSET_URL=$(printf '%s' "$API_JSON" | jq -r --arg arch "$PKG_ARCH" \
    '[.assets[]? | select(.name | endswith("linux-" + $arch + ".deb")) | .browser_download_url] | first // empty' 2>/dev/null || true)
fi
if [[ -z "$ASSET_URL" ]]; then
  echo "    Release-API nicht verwertbar – ermittle Version über Release-Redirect ..."
  TAG=$(curl -fsSL -o /dev/null -w '%{url_effective}' "https://github.com/flectar/mail/releases/latest" 2>/dev/null | sed 's#.*/tag/##' || true)
  [[ -n "$TAG" ]] || die "Release-Version nicht ermittelbar (GitHub nicht erreichbar?)."
  APP_VER="${TAG#v}"
  ASSET_URL="https://github.com/flectar/mail/releases/download/${TAG}/flectar-mail-${APP_VER}-linux-${PKG_ARCH}.deb"
fi
[[ -n "$TAG" ]] || TAG="unbekannt"
echo "    Release: ${TAG} ($(basename "$ASSET_URL"))"

echo ">>> Flectar Mail herunterladen ..."
rm -f /tmp/flectar-mail.deb
if ! curl -fSL --retry 3 --retry-delay 2 -o /tmp/flectar-mail.deb "$ASSET_URL"; then
  die "Download fehlgeschlagen: ${ASSET_URL}
  Ursachen: DNS, Firewall oder fehlendes Release-Asset."
fi
if ! dpkg-deb -I /tmp/flectar-mail.deb >/dev/null 2>&1; then
  die "Heruntergeladene Datei ist kein gültiges .deb-Paket."
fi
DEB_SIZE=$(stat -c '%s' /tmp/flectar-mail.deb 2>/dev/null || echo 0)
if (( DEB_SIZE < 10000000 )); then
  die "Download zu klein (${DEB_SIZE} Bytes) – unvollständig?"
fi

echo ">>> Flectar Mail installieren ..."
if ! apt_get install -y -qq --no-install-recommends /tmp/flectar-mail.deb >/dev/null; then
  die "Installation des Flectar-Mail-Pakets fehlgeschlagen."
fi
rm -f /tmp/flectar-mail.deb
INSTALLED_VER=$(dpkg-query -W -f='${Version}' flectar-mail 2>/dev/null || true)
if [[ -z "$INSTALLED_VER" ]]; then
  die "flectar-mail ist nach der Installation nicht als Paket registriert."
fi
if [[ ! -x /usr/bin/flectar-mail ]]; then
  die "/usr/bin/flectar-mail fehlt nach der Installation."
fi
echo "    Flectar Mail ${INSTALLED_VER} installiert."

echo ">>> xrdp konfigurieren und starten ..."
if [[ -f /etc/xrdp/xrdp.ini ]]; then
  # Nur den Listener-Port ([Globals]) auf 3389 setzen. Die Session-Typen
  # [Xorg]/[Xvnc] MUESSEN port=-1 behalten – sonst versucht libxup eine
  # Verbindung auf 3389 statt auf das von sesman vergebene Display.
  awk '
    /^\[/ { sec = $0 }
    sec == "[Globals]" && /^port=/ { print "port=3389"; next }
    sec == "[Xorg]" && /^port=/ { print "port=-1"; next }
    sec == "[Xvnc]" && /^port=/ { print "port=-1"; next }
    { print }
  ' /etc/xrdp/xrdp.ini > /etc/xrdp/xrdp.ini.tmp
  mv /etc/xrdp/xrdp.ini.tmp /etc/xrdp/xrdp.ini
  chmod 644 /etc/xrdp/xrdp.ini
fi
systemctl daemon-reload
systemctl enable xrdp >/dev/null 2>&1 || true
if systemctl cat xrdp-sesman.service >/dev/null 2>&1; then
  systemctl enable xrdp-sesman >/dev/null 2>&1 || true
  systemctl restart xrdp-sesman 2>/dev/null || true
fi
systemctl restart xrdp

echo ">>> Prüfe xrdp-Listener (Port 3389) ..."
LISTEN_OK=""
for _ in $(seq 1 30); do
  LISTEN_LINES=$(ss -ltn 2>/dev/null || true)
  if [[ "$LISTEN_LINES" == *":3389"* ]]; then
    LISTEN_OK=1
    break
  fi
  sleep 1
done
if [[ -z "$LISTEN_OK" ]]; then
  ss -ltnp 2>/dev/null | head -n 20 || true
  journalctl -u xrdp -n 30 --no-pager 2>/dev/null || true
  die "xrdp lauscht nicht auf Port 3389."
fi
echo ">>> xrdp lauscht auf Port 3389."

echo ">>> GUI-Smoke-Test unter Xvfb (12 s Startzeit) ..."
SMOKE_DIR="/tmp/flectar-smoke"
rm -rf "$SMOKE_DIR"
mkdir -p "$SMOKE_DIR/home"
chown -R "$RDP_USER:$RDP_GROUP" "$SMOKE_DIR"
chmod 700 "$SMOKE_DIR"
SMOKE_LOG="$SMOKE_DIR/app.log"
SMOKE_HOME="$SMOKE_DIR/home"
SMOKE_RC=0
# Eigenes HOME fuer den Smoke-Test: Flectar Mail sperrt instance.lock im
# Profil-Datenverzeichnis; eine laufende RDP-Sitzung wuerde sonst kollidieren.
if timeout 45 runuser -u "$RDP_USER" -- env HOME="$SMOKE_HOME" XDG_RUNTIME_DIR="$SMOKE_DIR" \
  XDG_DATA_HOME="$SMOKE_HOME/.local/share" XDG_CONFIG_HOME="$SMOKE_HOME/.config" \
  XDG_CACHE_HOME="$SMOKE_HOME/.cache" \
  xvfb-run -a -s "-screen 0 1280x800x24" \
  dbus-run-session -- timeout 12 flectar-mail >"$SMOKE_LOG" 2>&1; then
  SMOKE_RC=0
else
  SMOKE_RC=$?
fi
chmod 644 "$SMOKE_LOG" 2>/dev/null || true
if [[ "$SMOKE_RC" -eq 124 || "$SMOKE_RC" -eq 137 ]]; then
  echo ">>> GUI-Smoke-Test OK (Flectar Mail lief 12 s unter Xvfb)."
else
  echo "--- Smoke-Log (letzte 30 Zeilen) ---"
  tail -n 30 "$SMOKE_LOG" 2>/dev/null || true
  die "Flectar Mail startet unter Xvfb nicht (Exit ${SMOKE_RC})."
fi
rm -rf "$SMOKE_DIR" 2>/dev/null || true

echo ">>> Setup abgeschlossen."
INNEREOF
}

run_inner_setup() {
  CURRENT_STAGE="App-Installation"
  local ct_id="$1" host_dns=""
  header "⚙️  Installiere Flectar Mail im Container ${ct_id}"
  host_dns=$(grep -h '^nameserver' /etc/resolv.conf 2>/dev/null \
             | awk '{print $2}' | grep -v '^127\.' | head -n1 || true)
  if [[ -z "$host_dns" ]]; then host_dns="1.1.1.1"; fi
  write_inner_script
  printf '%s' "${RDP_PASSWORD:-}" > "$TMP_DIR/rdp-password"
  chmod 600 "$TMP_DIR/rdp-password"
  pct push "$ct_id" "$TMP_DIR/setup-inner.sh" /root/setup-inner.sh
  pct push "$ct_id" "$TMP_DIR/rdp-password" /root/.flectar-rdp-password
  # set -o pipefail: ein Crash im Inner-Script darf nicht durch `tee` maskiert werden.
  pct exec "$ct_id" -- env RDP_USER="$RDP_USER" TZ_NAME="$TZ_NAME" \
      LOCALE_NAME="$LOCALE_NAME" HOST_DNS="$host_dns" \
      bash -c 'set -o pipefail; bash /root/setup-inner.sh 2>&1 | tee /var/log/flectarmail-setup.log'
}

get_installed_version() {
  local v=""
  v=$(pct exec "$1" -- dpkg-query -W -f='${Version}' flectar-mail 2>/dev/null \
      | tr -d '[:space:]' || true)
  if [[ -n "$v" ]]; then echo "$v"; fi
}

port_open_from_host() {
  local ip="$1" port="$2" i
  for i in 1 2 3 4 5; do
    if timeout 5 bash -c "exec 3<>/dev/tcp/${ip}/${port}" 2>/dev/null; then return 0; fi
    sleep 1
  done
  return 1
}

# ── Verifikation ───────────────────────────────────────────────────────────
verify_installation() {
  CURRENT_STAGE="Verifikation"
  local ct_id="$1" tries=0 ct_ip="" pkg_status="" pkg_version="" rdp_user_loc="" listen_out="" diag=""

  header "✅ Verifikation"

  while true; do
    if pct exec "$ct_id" -- systemctl is-active --quiet xrdp 2>/dev/null; then
      ok "xrdp-Service läuft (RDP-Port ${RDP_PORT})"
      break
    fi
    tries=$((tries + 1))
    if (( tries >= 60 )); then
      diag=$(pct exec "$ct_id" -- sh -c 'journalctl -u xrdp -n 30 --no-pager 2>/dev/null || true' 2>/dev/null || true)
      die "xrdp-Service läuft nicht.
${diag}
  Debug: pct exec ${ct_id} -- journalctl -u xrdp -e"
    fi
    sleep 1
  done

  tries=0
  while true; do
    listen_out=$(pct exec "$ct_id" -- sh -c 'ss -ltn 2>/dev/null' 2>/dev/null || true)
    if [[ "$listen_out" == *":${RDP_PORT}"* ]]; then
      ok "xrdp lauscht im Container auf Port ${RDP_PORT}"
      break
    fi
    tries=$((tries + 1))
    if (( tries >= 30 )); then
      diag=$(pct exec "$ct_id" -- sh -c 'ss -ltnp 2>/dev/null | head -n 20; journalctl -u xrdp -n 20 --no-pager 2>/dev/null || true' 2>/dev/null || true)
      die "xrdp lauscht nicht auf Port ${RDP_PORT}.
${diag}
  Debug: pct exec ${ct_id} -- ss -ltnp"
    fi
    sleep 1
  done

  pkg_status=$(pct exec "$ct_id" -- dpkg-query -W -f='${Status}' flectar-mail 2>/dev/null | tr -d '\r' || true)
  if [[ "$pkg_status" == "install ok installed" ]]; then
    pkg_version=$(get_installed_version "$ct_id")
    ok "Flectar Mail installiert (Paketversion ${pkg_version:-unbekannt})"
  else
    diag=$(pct exec "$ct_id" -- sh -c 'tail -n 40 /var/log/flectarmail-setup.log 2>/dev/null || true' 2>/dev/null || true)
    die "Paket flectar-mail ist nicht korrekt installiert (Status: '${pkg_status:-unbekannt}').
${diag}
  Debug: pct exec ${ct_id} -- tail -n 60 /var/log/flectarmail-setup.log"
  fi

  rdp_user_loc=$(get_ct_rdp_user "$ct_id")
  if [[ -z "$rdp_user_loc" ]]; then rdp_user_loc="$RDP_USER"; fi
  if pct exec "$ct_id" -- id -u "$rdp_user_loc" >/dev/null 2>&1; then
    ok "Desktop-Benutzer '${rdp_user_loc}' vorhanden"
  else
    die "Desktop-Benutzer '${rdp_user_loc}' fehlt im Container."
  fi

  if pct exec "$ct_id" -- test -f /etc/xrdp/xrdp.ini 2>/dev/null; then
    ok "xrdp-Konfiguration vorhanden (/etc/xrdp/xrdp.ini)"
  else
    die "xrdp-Konfiguration fehlt im Container (/etc/xrdp/xrdp.ini)."
  fi

  ct_ip=$(get_ct_ip "$ct_id")
  if [[ -n "$ct_ip" ]]; then
    if port_open_from_host "$ct_ip" "$RDP_PORT"; then
      ok "RDP-Port vom Host erreichbar: ${ct_ip}:${RDP_PORT}"
    else
      warn "RDP-Port vom Host nicht erreichbar (${ct_ip}:${RDP_PORT}) – im Container lauscht xrdp, evtl. Firewall/Bridge prüfen."
    fi
  fi
}

# ── Zusammenfassung ────────────────────────────────────────────────────────
print_summary() {
  header "📬  Flectar Mail ist bereit!"

  local ct_ip="" installed_version="" storage_info="" rdp_user_show=""
  ct_ip=$(get_ct_ip "$CT_ID")
  if [[ -z "$ct_ip" ]]; then ct_ip="<IP-ADRESSE>"; fi
  installed_version=$(get_installed_version "$CT_ID" || true)
  if [[ -z "$installed_version" ]]; then installed_version="unbekannt"; fi
  rdp_user_show=$(get_ct_rdp_user "$CT_ID" || true)
  if [[ -z "$rdp_user_show" ]]; then rdp_user_show="$RDP_USER"; fi
  storage_info=$(pct config "$CT_ID" 2>/dev/null \
    | awk -F': ' '/^rootfs/ {split($2, a, ":"); print a[1]; exit}' || true)
  if [[ -z "$storage_info" ]]; then storage_info="$CT_STORAGE"; fi

  echo ""
  echo -e "  ${GN}${BOLD}════════════════════════════════════════════════════════════${CL}"
  echo -e "  ${GN}  🖥️  RDP:        ${ct_ip}:${RDP_PORT}   (rdp://${ct_ip}:${RDP_PORT})${CL}"
  echo -e "  ${GN}  👤 Benutzer:   ${rdp_user_show}${CL}"
  if [[ "$RDP_PASSWORD_KNOWN" == "true" && -n "$RDP_PASSWORD" ]]; then
    echo -e "  ${GN}  🔑 Passwort:   ${RDP_PASSWORD}${CL}"
  fi
  echo -e "  ${GN}  🐚 Terminal:   pct enter ${CT_ID}${CL}"
  if [[ -n "$CT_PASSWORD" ]]; then
    echo -e "  ${GN}  🔑 Root-PW:    ${CT_PASSWORD}${CL}"
  fi
  echo -e "  ${GN}  📦 Version:    Flectar Mail ${installed_version} (${UPSTREAM_OWNER}/${UPSTREAM_REPO})${CL}"
  echo -e "  ${GN}  📊 Ressourcen: ${CT_CORES} vCPU, ${CT_MEMORY} MB RAM, ${CT_ROOTFS} GB Disk (${storage_info})${CL}"
  echo -e "  ${GN}  💾 Mail-Daten: /home/${rdp_user_show} (im CT, bleibt bei --update)${CL}"
  echo -e "  ${GN}  🔧 Installer:  v${INSTALLER_VERSION}${CL}"
  echo -e "  ${GN}${BOLD}════════════════════════════════════════════════════════════${CL}"
  echo ""
  echo -e "  ${CY}Nächste Schritte:${CL}"
  echo "  1. RDP-Client öffnen:  xfreerdp /v:${ct_ip}:${RDP_PORT} /u:${rdp_user_show} /p:<PASSWORT> /cert:ignore"
  echo "     Windows: mstsc → ${ct_ip}:${RDP_PORT}   ·   macOS: Windows App"
  echo "  2. XFCE-Session startet; Flectar Mail öffnet sich automatisch (Autostart)"
  echo "  3. Konto hinzufügen: Gmail (App-Passwort), Outlook/Microsoft 365, IMAP/POP3/JMAP"
  echo "     OAuth-Login öffnet Firefox im RDP-Session; Passwörter liegen im gnome-keyring"
  echo "  4. Mail lokal synchronisieren – bei großem Postfach ggf. Disk vergrößern:"
  echo "     pct resize ${CT_ID} rootfs +5G"
  echo ""
  echo -e "  ${CY}Hinweis:${CL} Kein Web-Frontend – der Client läuft nativ im XFCE-Desktop (RDP)."
  echo "  xrdp nutzt ein selbstsigniertes Zertifikat (RDP-Client fragt einmal nach)."
  echo "  RDP nur im LAN betreiben, nicht ins Internet freigeben."
  echo ""
  echo -e "  ${CY}Nützliche Befehle (exakt kopierbar):${CL}"
  echo "  Status:    ${ONE_LINER} --status"
  echo "  Update:    ${ONE_LINER} --update"
  echo "  Deinstall: ${ONE_LINER} --uninstall"
  echo "  Logs:      pct exec ${CT_ID} -- tail -n 100 /var/log/flectarmail-setup.log"
}

# ── Install ────────────────────────────────────────────────────────────────
do_install() {
  header "📬  Installiere Flectar Mail (LXC)"
  info "Installer-Version: v${INSTALLER_VERSION}"
  require_root
  require_pct
  validate_args

  local existing=""
  existing=$(find_ct_id_by_hostname || true)
  if [[ -n "$existing" ]]; then
    if [[ "$FORCE_RECREATE" == "true" ]]; then
      warn "Container ${existing} (${CT_HOSTNAME}) existiert – --force: wird vor der Neuinstallation gelöscht."
      EXISTING_CT_ID="$existing"
      if [[ -z "$CT_ID" ]]; then CT_ID="$existing"; fi
    else
      die "Container ${existing} mit Hostname '${CT_HOSTNAME}' existiert bereits.
  Update:         ${ONE_LINER} --update
  Neu aufsetzen:  ${ONE_LINER} --force"
    fi
  fi

  if [[ -z "$CT_ID" ]]; then
    CT_ID=$(find_free_id)
    info "Nächste freie CT-ID: ${CT_ID}"
  fi

  prompt_install_options
  validate_ctid_for_install "$CT_ID"

  if [[ -z "$CT_PASSWORD" ]]; then
    CT_PASSWORD=$(gen_password)
  fi
  if [[ -z "$RDP_PASSWORD" ]]; then
    RDP_PASSWORD=$(gen_password)
  fi
  RDP_PASSWORD_KNOWN="true"
  resolve_sshkey

  if [[ -n "$EXISTING_CT_ID" && "$FORCE_RECREATE" == "true" ]]; then
    if id_in_use "$EXISTING_CT_ID"; then
      warn "Lösche vorhandenen Container ${EXISTING_CT_ID} (--force) ..."
      pct stop "$EXISTING_CT_ID" >/dev/null 2>&1 || true
      pct destroy "$EXISTING_CT_ID" --purge || die "Vorhandener Container ${EXISTING_CT_ID} konnte nicht gelöscht werden."
    fi
    if [[ "$CT_ID" != "$EXISTING_CT_ID" ]]; then
      validate_ctid_for_install "$CT_ID"
    fi
  fi

  select_storage
  select_template
  create_container
  verify_ct_started "$CT_ID"
  verify_onboot "$CT_ID"
  wait_for_ct_ip "$CT_ID"
  verify_ct_dns "$CT_ID"
  run_inner_setup "$CT_ID"
  verify_installation "$CT_ID"
  print_summary
}

# ── Update ─────────────────────────────────────────────────────────────────
do_update() {
  CURRENT_STAGE="Update"
  header "🔄 Update Flectar Mail"
  require_root
  require_pct
  validate_args
  resolve_ct_id_or_die
  ensure_ct_running "$CT_ID"

  # Benutzer aus der Container-Konfiguration übernehmen, wenn nicht explizit gesetzt.
  local stored_user=""
  stored_user=$(get_ct_rdp_user "$CT_ID" || true)
  if [[ "$RDP_USER_EXPLICIT" != "1" && -n "$stored_user" ]]; then
    RDP_USER="$stored_user"
  fi
  if [[ "$RDP_USER_EXPLICIT" == "1" && -n "$stored_user" && "$RDP_USER" != "$stored_user" ]]; then
    if [[ -z "$RDP_PASSWORD" ]]; then
      RDP_PASSWORD=$(gen_password)
      RDP_PASSWORD_KNOWN="true"
      info "Neuer Desktop-Benutzer ${RDP_USER}: Passwort wird generiert."
    fi
  fi
  validate_args

  verify_ct_dns "$CT_ID"
  run_inner_setup "$CT_ID"
  verify_installation "$CT_ID"
  ok "Update abgeschlossen – /home/${RDP_USER} und Mail-Daten blieben erhalten."
  print_summary
}

# ── Uninstall ──────────────────────────────────────────────────────────────
do_uninstall() {
  CURRENT_STAGE="Deinstallation"
  header "🗑️  Deinstalliere Flectar Mail"
  require_root
  require_pct

  if [[ -n "$CT_ID" ]]; then
    if ! [[ "$CT_ID" =~ ^[0-9]+$ ]]; then
      die "CT-ID '${CT_ID}' ist nicht numerisch."
    fi
    if ! id_in_use "$CT_ID"; then
      warn "Container ${CT_ID} existiert nicht – nichts zu tun."
      return 0
    fi
  else
    CT_ID=$(find_ct_id_by_hostname || true)
    if [[ -z "$CT_ID" ]]; then
      warn "Kein Container mit Hostname '${CT_HOSTNAME}' gefunden – nichts zu tun."
      return 0
    fi
  fi

  warn "Container ${CT_ID} (${CT_HOSTNAME}) wird GESTOPPT und GELÖSCHT."
  warn "Mail-Daten, Konten und Konfiguration im Container gehen dabei verloren."
  if [[ "$ASSUME_YES" != "true" ]]; then
    local answer=""
    if ! read -r -t 60 -p "Wirklich löschen? (ja/NEIN): " answer; then
      die "Keine Bestätigung erhalten (nicht-interaktiv?) – nichts gelöscht.
  Erzwingen: ${ONE_LINER} --uninstall --yes"
    fi
    if [[ "${answer,,}" != "ja" && "${answer,,}" != "j" ]]; then
      info "Abgebrochen – nichts gelöscht."
      return 0
    fi
  fi

  pct stop "$CT_ID" >/dev/null 2>&1 || true
  if ! pct destroy "$CT_ID" --purge; then
    die "Container ${CT_ID} konnte nicht gelöscht werden."
  fi
  ok "Container ${CT_ID} gelöscht."
}

# ── Status ─────────────────────────────────────────────────────────────────
do_status() {
  CURRENT_STAGE="Status"
  header "📊 Status Flectar Mail"
  info "Installer-Version: v${INSTALLER_VERSION}"
  require_root
  require_pct

  local ct_id=""
  if [[ -n "$CT_ID" ]]; then
    if ! [[ "$CT_ID" =~ ^[0-9]+$ ]]; then
      die "CT-ID '${CT_ID}' ist nicht numerisch."
    fi
    if ! id_in_use "$CT_ID"; then
      warn "Container ${CT_ID} existiert nicht."
      return 0
    fi
    ct_id="$CT_ID"
  else
    ct_id=$(find_ct_id_by_hostname || true)
    if [[ -z "$ct_id" ]]; then
      warn "Kein Container mit Hostname '${CT_HOSTNAME}' gefunden."
      info "Installieren: ${ONE_LINER}"
      return 0
    fi
  fi
  CT_ID="$ct_id"

  local state=""
  state=$(pct status "$ct_id" 2>/dev/null | awk '{print $2}' || true)
  pct list 2>/dev/null | awk -v id="$ct_id" -v st="$state" -v hn="$CT_HOSTNAME" \
    '$1==id {print "Container:  " $1 " (" hn ") – " st}' || true

  if [[ "$state" != "running" ]]; then
    warn "Container ${ct_id} ist nicht gestartet (${state:-unbekannt}) – Service/Version/RDP ohne Start nicht prüfbar."
    info "Starten:    pct start ${ct_id}"
    return 0
  fi

  if pct exec "$ct_id" -- systemctl is-active --quiet xrdp 2>/dev/null; then
    ok "Service:    xrdp läuft (RDP-Port ${RDP_PORT})"
  else
    err "Service:    xrdp läuft NICHT"
    info "Logs:       pct exec ${ct_id} -- journalctl -u xrdp -e"
  fi

  local installed_version=""
  installed_version=$(get_installed_version "$ct_id" || true)
  if [[ -n "$installed_version" ]]; then
    info "App:        Flectar Mail ${installed_version}"
  else
    warn "App:        nicht ermittelbar (Paket flectar-mail installiert?)"
  fi

  local rdp_user_show=""
  rdp_user_show=$(get_ct_rdp_user "$ct_id" || true)
  if [[ -n "$rdp_user_show" ]]; then
    info "Benutzer:   ${rdp_user_show}"
  fi

  local ct_ip=""
  ct_ip=$(get_ct_ip "$ct_id")
  if [[ -n "$ct_ip" ]]; then
    if port_open_from_host "$ct_ip" "$RDP_PORT"; then
      ok "RDP:        ${ct_ip}:${RDP_PORT}  (Port offen)"
    else
      warn "RDP:        ${ct_ip}:${RDP_PORT}  (Port nicht erreichbar)"
    fi
  fi

  local home_info=""
  if [[ -n "$rdp_user_show" ]]; then
    home_info=$(pct exec "$ct_id" -- sh -c "du -sh /home/${rdp_user_show} 2>/dev/null | awk '{print \$1}'" 2>/dev/null | tr -d '[:space:]' || true)
    if [[ -n "$home_info" ]]; then
      info "Mail-Daten: /home/${rdp_user_show} (${home_info})"
    fi
  fi
  info "Passwort vergessen?  pct exec ${ct_id} -- passwd ${rdp_user_show:-flectar}"
  return 0
}

# ── Main ────────────────────────────────────────────────────────────────────
parse_args "$@"

if [[ "$UPDATE" == "true" && "$UNINSTALL" == "true" ]]; then
  die "--update und --uninstall können nicht kombiniert werden."
fi

if [[ "$STATUS_CHECK" == "true" ]]; then
  do_status
elif [[ "$UNINSTALL" == "true" ]]; then
  do_uninstall
elif [[ "$UPDATE" == "true" ]]; then
  do_update
else
  do_install
fi
