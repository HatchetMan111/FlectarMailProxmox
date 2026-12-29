#!/usr/bin/env bash
# =============================================================================
#  🧪 FlectarMail-Proxmox – Mock-Harness
#  Testet install/flectarmail.sh End-to-End gegen eine gemockte
#  Proxmox-Umgebung (unshare -rm → EUID 0, Fakebin mit pct/qm/pveam/pvesm/
#  pvesh/curl/sleep-Mocks, echte Coreutils per Symlink).
#  Usage: bash harness/run.sh [-v]   (Exit 0 = alle Cases grün)
# =============================================================================
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
INSTALLER="$REPO_ROOT/install/flectarmail.sh"
[[ -f "$INSTALLER" ]] || { echo "✘ Installer fehlt: $INSTALLER"; exit 1; }

WORK_DIR="$(mktemp -d /tmp/flectarmail-harness.XXXXXX)"
KEEP="${HARNESS_KEEP:-0}"
cleanup() {
  if [[ "$KEEP" == "1" ]]; then echo "(Behalten: $WORK_DIR)"; else rm -rf "$WORK_DIR"; fi
}
trap cleanup EXIT

STATE="$WORK_DIR/state"
HOSTBIN="$WORK_DIR/bin-host"
mkdir -p "$STATE" "$HOSTBIN"
export MOCK_STATE_DIR="$STATE"
export REPO_ROOT

PASS=0; FAIL=0; CUR=""; OUT=""; RC=0; CASE_DIR=""

pass() { PASS=$((PASS+1)); echo "  ✔ $CUR – $1"; return 0; }
fail() { FAIL=$((FAIL+1)); echo "  ✘ $CUR – $1"; [[ -n "${2:-}" ]] && echo "      ↳ $2"; return 0; }
t() { CUR="$1"; CASE_DIR=$(mktemp -d "$WORK_DIR/case.XXXXXX"); echo "→ $CUR"; }

# ── Echte Binaries in die Fakebin verlinken ─────────────────────────────────
realbin() { env -i /bin/sh -c "command -v $1" || { echo "✘ real binary fehlt: $1" >&2; exit 1; }; }
REAL_BASH="$(realbin bash)"
link_real() {
  local dest="$1"; shift
  local b
  for b in "$@"; do ln -sf "$(realbin "$b")" "$dest/$b"; done
}
link_real "$HOSTBIN" sh env awk sed grep cut head tail tr od mktemp tee openssl \
  seq cat mv cp rm mkdir chmod dirname basename sort uniq readlink date printf ls touch stat wc \
  timeout uname

# ── Mock-Binaries ───────────────────────────────────────────────────────────
cat > "$WORK_DIR/mock-sleep" <<'MOCK'
#!/usr/bin/env bash
exit 0
MOCK
chmod +x "$WORK_DIR/mock-sleep"
ln -sf "$WORK_DIR/mock-sleep" "$HOSTBIN/sleep"

# Host-seitiger TCP-Check (port_open_from_host): `timeout 5 bash -c "exec 3<>/dev/tcp/..."`.
cat > "$HOSTBIN/bash" <<MOCK
#!${REAL_BASH}
if [[ "\${1:-}" == "-c" && "\${2:-}" == "exec 3<>/dev/tcp/"* ]]; then
  [[ -f "\${MOCK_STATE_DIR:?}/rdp-open" ]] && exit 0 || exit 1
fi
exec "${REAL_BASH}" "\$@"
MOCK
chmod +x "$HOSTBIN/bash"

cat > "$WORK_DIR/mock-pct" <<'MOCK'
#!/usr/bin/env bash
set -u
STATE="${MOCK_STATE_DIR:?}"
mkdir -p "$STATE"
cmd="${1:-}"; shift || true
printf 'pct %s %s\n' "$cmd" "$*" >> "$STATE/calls.log"

case "$cmd" in
  list)
    echo "VMID       Status     Lock         Name"
    echo "--------------------------------------------"
    cat "$STATE/list.txt" 2>/dev/null || true
    ;;
  status)
    id="${1:-}"
    if [[ -f "$STATE/$id.status" ]]; then
      printf 'status: %s\n' "$(cat "$STATE/$id.status")"
      exit 0
    fi
    if awk -v id="$id" '$1==id {found=1} END {exit !found}' "$STATE/list.txt" 2>/dev/null; then
      echo "status: running"
      exit 0
    fi
    exit 255
    ;;
  create)
    id="${1:-}"; shift || true
    hostname="flectarmail"; rootfs=""; onboot=""
    args=("$@")
    for ((i = 0; i < ${#args[@]}; i++)); do
      case "${args[$i]}" in
        --hostname) hostname="${args[$((i + 1))]:-}" ;;
        --rootfs)   rootfs="${args[$((i + 1))]:-}" ;;
        --onboot)   onboot="${args[$((i + 1))]:-}" ;;
      esac
    done
    if [[ -f "$STATE/create_fail" ]]; then
      echo "mock: pct create absichtlich fehlgeschlagen" >&2
      exit 1
    fi
    if [[ -f "$STATE/spawn_fail" ]]; then
      echo "stopped" > "$STATE/$id.status"
      echo "10.120.5.$((id % 250 + 1))" > "$STATE/$id.ip"
      echo "$id stopped - $hostname" >> "$STATE/list.txt"
      echo "sync_wait: Failed to spawn container" >&2
      exit 0
    fi
    rm -f "$STATE/$id.status" "$STATE/$id.static" "$STATE/$id.conf" "$STATE/$id.pkg" \
          "$STATE/$id.xrdp-active" "$STATE/$id.rootfs"
    echo "running" > "$STATE/$id.status"
    echo "10.120.5.$((id % 250 + 1))" > "$STATE/$id.ip"
    echo "$id running - $hostname" >> "$STATE/list.txt"
    printf '%s\n' "$rootfs" > "$STATE/$id.rootfs"
    if [[ -f "$STATE/onboot_not_applied" ]]; then
      echo "0" > "$STATE/$id.onboot"
    else
      printf '%s\n' "${onboot:-0}" > "$STATE/$id.onboot"
    fi
    ;;
  start)
    id="${1:-}"
    echo "running" > "$STATE/$id.status"
    sed -i "s/^\($id\) stopped /\1 running /" "$STATE/list.txt" 2>/dev/null || true
    ;;
  stop)
    id="${1:-}"
    echo "stopped" > "$STATE/$id.status"
    sed -i "s/^\($id\) running /\1 stopped /" "$STATE/list.txt" 2>/dev/null || true
    ;;
  set)
    id="${1:-}"
    printf 'pct set %s\n' "$*" >> "$STATE/set.log"
    if [[ "$*" == *"--onboot 1"* && ! -f "$STATE/onboot_fail" ]]; then
      echo "1" > "$STATE/$id.onboot"
    fi
    ;;
  destroy)
    id="${1:-}"
    if [[ -f "$STATE/destroy_fail" ]]; then exit 1; fi
    sed -i "/^$id /d" "$STATE/list.txt" 2>/dev/null || true
    rm -f "$STATE/$id.status" "$STATE/$id.ip" "$STATE/$id.xrdp-active" \
          "$STATE/$id.conf" "$STATE/$id.pkg" "$STATE/$id.rootfs" "$STATE/$id.static"
    ;;
  push)
    src="${2:-}"; dst="${3:-}"
    mkdir -p "$STATE/pushed"
    cp "$src" "$STATE/pushed/$(basename "$dst")"
    ;;
  config)
    id="${1:-}"
    line=$(awk -v id="$id" '$1==id {print; exit}' "$STATE/list.txt" 2>/dev/null || true)
    if [[ -z "$line" ]]; then exit 255; fi
    name=$(awk -v id="$id" '$1==id {print $NF; exit}' "$STATE/list.txt")
    echo "hostname: $name"
    echo "onboot: $(cat "$STATE/$id.onboot" 2>/dev/null || echo 1)"
    echo "unprivileged: 1"
    echo "rootfs: $(cat "$STATE/$id.rootfs" 2>/dev/null || echo local-lvm:4)"
    ;;
  exec)
    id="${1:-}"; shift || true
    if [[ "${1:-}" == "--" ]]; then shift; fi
    if [[ "${1:-}" == "env" ]]; then
      shift
      while [[ $# -gt 0 && "$1" == *=* ]]; do export "$1"; shift; done
    fi
    cmd2="${1:-}"; shift || true
    case "$cmd2" in
      hostname)
        if [[ -f "$STATE/no_hostname_ip" ]]; then exit 0; fi
        cat "$STATE/$id.ip" 2>/dev/null || echo "10.120.5.$((id % 250 + 1))"
        ;;
      getent)
        if [[ -f "$STATE/dns-broken" && ! -f "$STATE/dns-fixed" ]]; then exit 2; fi
        exit 0
        ;;
      bash)
        script="${2:-}"
        if [[ "$script" == *"setup-inner.sh"* ]]; then
          if [[ -f "$STATE/setup_fail" ]]; then
            echo "mock: setup-inner.sh fehlgeschlagen" >&2
            exit 1
          fi
          touch "$STATE/$id.xrdp-active"
          printf 'RDP_USER=%s\nLOCALE_NAME=%s\n' "${RDP_USER:-flectar}" "${LOCALE_NAME:-de_DE.UTF-8}" > "$STATE/$id.conf"
          cat "$STATE/pkg-version" 2>/dev/null > "$STATE/$id.pkg" || echo "0.1.0~beta.2" > "$STATE/$id.pkg"
          echo "mock: setup-inner.sh ausgeführt (RDP_USER=${RDP_USER:-?}, TZ ${TZ_NAME:-?}, LOCALE ${LOCALE_NAME:-?}, DNS ${HOST_DNS:-?})"
          exit 0
        fi
        if [[ "$script" == *"dhclient-enter-hooks"* ]]; then exit 0; fi
        exit 0
        ;;
      sh)
        script="${2:-}"
        if [[ "$script" == *"nameserver"* && "$script" == *"resolv.conf"* ]]; then
          touch "$STATE/dns-fixed"
          exit 0
        fi
        if [[ "$script" == *"flectar-mail.conf"* ]]; then
          awk -F= '/^RDP_USER=/{print $2; exit}' "$STATE/$id.conf" 2>/dev/null || true
          exit 0
        fi
        if [[ "$script" == *"ss -ltn 2>/dev/null"* ]]; then
          if [[ -f "$STATE/$id.xrdp-active" && ! -f "$STATE/xrdp_fail" && ! -f "$STATE/listen_fail" ]]; then
            echo "LISTEN 0 10 0.0.0.0:3389 0.0.0.0:*"
          else
            echo "LISTEN 0 10 0.0.0.0:22 0.0.0.0:*"
          fi
          exit 0
        fi
        if [[ "$script" == *"du -sh"* ]]; then
          echo "512K"
          exit 0
        fi
        if [[ "$script" == *"journalctl"* || "$script" == *"ss -ltnp"* || "$script" == *"tail -n"* ]]; then
          echo "mock: keine Listener/Logs"
          exit 0
        fi
        echo "mock sh"
        ;;
      dpkg-query)
        if [[ "$*" == *'${Status}'* ]]; then
          if [[ -f "$STATE/pkg_fail" ]]; then
            echo "deinstall ok config-files"
            exit 1
          fi
          echo "install ok installed"
          exit 0
        fi
        if [[ "$*" == *'${Version}'* ]]; then
          cat "$STATE/$id.pkg" 2>/dev/null || echo "0.1.0~beta.2"
          exit 0
        fi
        exit 0
        ;;
      id)
        if [[ -f "$STATE/user_missing" ]]; then exit 1; fi
        echo 1000
        exit 0
        ;;
      test)
        if [[ "$*" == *"xrdp.ini"* ]]; then
          if [[ -f "$STATE/xrdp_ini_missing" ]]; then exit 1; fi
          exit 0
        fi
        exit 0
        ;;
      systemctl)
        sub="${1:-}"
        if [[ "$sub" == "is-active" ]]; then
          quiet=0
          for a in "$@"; do [[ "$a" == "--quiet" ]] && quiet=1; done
          if [[ -f "$STATE/$id.xrdp-active" && ! -f "$STATE/xrdp_fail" ]]; then
            [[ "$quiet" == "0" ]] && echo "active"
            exit 0
          fi
          [[ "$quiet" == "0" ]] && echo "inactive"
          exit 3
        fi
        echo "mock systemctl $*"
        ;;
      ip)
        echo "mock ip addr"
        exit 0
        ;;
      *)
        echo "mock pct exec($id): $cmd2 $*"
        ;;
    esac
    ;;
  *)
    echo "mock pct: $cmd $*"
    ;;
esac
exit 0
MOCK
chmod +x "$WORK_DIR/mock-pct"
ln -sf "$WORK_DIR/mock-pct" "$HOSTBIN/pct"

cat > "$WORK_DIR/mock-qm" <<'MOCK'
#!/usr/bin/env bash
set -u
STATE="${MOCK_STATE_DIR:?}"
cmd="${1:-}"; shift || true
printf 'qm %s %s\n' "$cmd" "$*" >> "$STATE/calls.log"
case "$cmd" in
  status)
    id="${1:-}"
    if awk -v id="$id" '$1==id {found=1} END {exit !found}' "$STATE/qm-list.txt" 2>/dev/null; then
      echo "status: stopped"
      exit 0
    fi
    exit 255
    ;;
  list)
    echo "      VMID NAME                 STATUS     MEM(MB)    BOOTDISK(GB) PID"
    cat "$STATE/qm-list.txt" 2>/dev/null || true
    ;;
esac
exit 0
MOCK
chmod +x "$WORK_DIR/mock-qm"
ln -sf "$WORK_DIR/mock-qm" "$HOSTBIN/qm"

cat > "$WORK_DIR/mock-pveam" <<'MOCK'
#!/usr/bin/env bash
set -u
STATE="${MOCK_STATE_DIR:?}"
printf 'pveam %s\n' "$*" >> "$STATE/calls.log"
case "${1:-}" in
  list)
    cat "$STATE/templates.list" 2>/dev/null || true
    ;;
  available)
    if [[ -f "$STATE/templates.avail" ]]; then
      while IFS= read -r tpl; do
        [[ -n "$tpl" ]] && printf 'system  %s\n' "$tpl"
      done < "$STATE/templates.avail"
    fi
    ;;
  update)
    exit 0
    ;;
  download)
    storage="${2:-local}"
    tpl="${3:-}"
    if [[ -n "$tpl" ]]; then echo "${storage}:vztmpl/${tpl}" >> "$STATE/templates.list"; fi
    ;;
esac
exit 0
MOCK
chmod +x "$WORK_DIR/mock-pveam"
ln -sf "$WORK_DIR/mock-pveam" "$HOSTBIN/pveam"

cat > "$WORK_DIR/mock-pvesm" <<'MOCK'
#!/usr/bin/env bash
set -u
STATE="${MOCK_STATE_DIR:?}"
printf 'pvesm %s\n' "$*" >> "$STATE/calls.log"
content="rootdir"
prev=""
for a in "$@"; do
  if [[ "$prev" == "--content" ]]; then content="$a"; fi
  prev="$a"
done
if [[ "${1:-}" == "status" ]]; then
  if [[ "$content" == "vztmpl" ]]; then
    echo "Name             Type     Status           Total            Used       Available        %"
    echo "local dir active 100 10 90 10%"
  elif [[ -f "$STATE/storage-kib" ]]; then
    echo "Name             Type     Status           Total (KiB)      Used (KiB)       Available (KiB)        %"
    if [[ -f "$STATE/storage.txt" ]]; then
      while read -r n t st total avail _rest; do
        [[ -n "$n" ]] || continue
        st="${st:-active}"; total="${total:-512}"; avail="${avail:-400}"
        echo "$n $t $st $((total*1048576)) $(( (total-avail)*1048576 )) $((avail*1048576)) 50%"
      done < "$STATE/storage.txt"
    fi
  else
    echo "Name             Type     Status           Total            Used       Available        %"
    if [[ -f "$STATE/storage.txt" ]]; then
      while read -r n t st total avail _rest; do
        [[ -n "$n" ]] || continue
        st="${st:-active}"; total="${total:-500}"; avail="${avail:-400}"
        echo "$n $t $st $((total*1073741824)) $(( (total-avail)*1073741824 )) $((avail*1073741824)) 50%"
      done < "$STATE/storage.txt"
    fi
  fi
fi
exit 0
MOCK
chmod +x "$WORK_DIR/mock-pvesm"
ln -sf "$WORK_DIR/mock-pvesm" "$HOSTBIN/pvesm"

cat > "$WORK_DIR/mock-pvesh" <<'MOCK'
#!/usr/bin/env bash
set -u
STATE="${MOCK_STATE_DIR:?}"
printf 'pvesh %s\n' "$*" >> "$STATE/calls.log"
if [[ "$*" == *"nextid"* ]]; then printf '"100"\n'; fi
exit 0
MOCK
chmod +x "$WORK_DIR/mock-pvesh"
ln -sf "$WORK_DIR/mock-pvesh" "$HOSTBIN/pvesh"

cat > "$WORK_DIR/mock-curl" <<'MOCK'
#!/usr/bin/env bash
set -u
STATE="${MOCK_STATE_DIR:?}"
printf 'curl %s\n' "$*" >> "$STATE/calls.log"
out=""; prev=""
for a in "$@"; do
  if [[ "$prev" == "-o" ]]; then out="$a"; fi
  prev="$a"
done
if [[ -n "$out" && "$out" != "/dev/null" ]]; then
  echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAItestkey test@example" > "$out"
fi
exit 0
MOCK
chmod +x "$WORK_DIR/mock-curl"
ln -sf "$WORK_DIR/mock-curl" "$HOSTBIN/curl"

# Root simulieren (unshare -rm), PATH mit den Mocks voranstellen.
export PATH="$HOSTBIN:$PATH"
if [[ "$(id -u)" -ne 0 ]] && command -v unshare >/dev/null 2>&1 && unshare -rm true 2>/dev/null; then
  RUN_PREFIX=(unshare -rm bash "$INSTALLER")
else
  RUN_PREFIX=(bash "$INSTALLER")
fi

# ── Zustand & Assertions ────────────────────────────────────────────────────
reset_state() {
  rm -rf "$STATE"
  mkdir -p "$STATE"
  : > "$STATE/list.txt"
  : > "$STATE/qm-list.txt"
  : > "$STATE/calls.log"
  echo "local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst" > "$STATE/templates.list"
  printf 'debian-12-standard_12.12-1_arm64.tar.zst\ndebian-13-standard_13.6-1_arm64.tar.zst\ndebian-12-standard_12.12-1_amd64.tar.zst\ndebian-13-standard_13.6-1_amd64.tar.zst\n' > "$STATE/templates.avail"
  printf 'local-lvm lvmthin active 500 400\nlocal dir active 500 400\n' > "$STATE/storage.txt"
  touch "$STATE/rdp-open"
}

run() {
  OUT="$CASE_DIR/out-$RANDOM.log"
  set +e
  "${RUN_PREFIX[@]}" "$@" >"$OUT" 2>&1 </dev/null
  RC=$?
  set -e
}

assert_exit() {
  if [[ "$RC" == "$1" ]]; then pass "exit=$RC"; else fail "exit=$RC (erwartet $1)"; fi
}
assert_nonzero() {
  if [[ "$RC" != "0" ]]; then pass "exit=$RC (≠0)"; else fail "exit=0 (Fehler erwartet)"; fi
}
assert_out() {
  if /bin/grep -qF -- "$1" "$OUT" 2>/dev/null; then pass "Ausgabe enthält: $1"; else fail "Ausgabe enthält NICHT: $1"; fi
}
assert_no_out() {
  if /bin/grep -qF -- "$1" "$OUT" 2>/dev/null; then fail "Ausgabe enthält (sollte nicht): $1"; else pass "Ausgabe enthält nicht: $1"; fi
}
assert_calls() {
  local want="$1" needle="$2" got=0
  got=$(/bin/grep -cF -- "$needle" "$STATE/calls.log" 2>/dev/null || true)
  if (( got >= want )); then pass "Calls ≥${want}: ${needle} (ist ${got})"; else fail "Calls <${want}: ${needle} (ist ${got})"; fi
}
assert_no_calls() {
  local needle="$1" got=0
  got=$(/bin/grep -cF -- "$needle" "$STATE/calls.log" 2>/dev/null || true)
  if (( got == 0 )); then pass "keine Calls: ${needle}"; else fail "Calls vorhanden (sollte 0): ${needle} (ist ${got})"; fi
}
assert_file() {
  if [[ -f "$1" ]]; then pass "Datei: ${1#"$WORK_DIR"/}"; else fail "Datei fehlt: ${1#"$WORK_DIR"/}"; fi
}
assert_fcontains() {
  if [[ -f "$1" ]] && /bin/grep -qF -- "$2" "$1"; then pass "$(basename "$1") enthält: $2"; else fail "$(basename "$1") enthält NICHT: $2"; fi
}

# ══════════════════════════ A. Hilfe & Validierung ══════════════════════════
t "A1 --help"
reset_state
run --help
assert_exit 0
assert_out "Flectar Mail – Proxmox-VE-Installer"
assert_out "--update"
assert_out "--non-interactive"
assert_out "--status"
assert_out "--uninstall"
assert_out "--rdp-user"
assert_out "--rdp-password"

t "A2 ungültige CT-ID"
reset_state
run --id abc --yes
assert_nonzero
assert_out "muss numerisch"

t "A3 ungültige statische IP"
reset_state
run --ip 192.168.1.50 --yes
assert_nonzero
assert_out "Ungültige statische IP"

t "A4 Gateway ohne IP"
reset_state
run --gateway 192.168.1.1 --yes
assert_nonzero
assert_out "erfordert eine statische IP"

t "A5 unbekannte Option"
reset_state
run --gibtsnicht --yes
assert_nonzero
assert_out "Unbekannte Option"

t "A6 Disk zu klein"
reset_state
run --rootfs 4 --yes
assert_nonzero
assert_out "Disk muss mindestens 6 GB"

t "A7 ungültiger Hostname"
reset_state
run --hostname "Bad_Host" --yes
assert_nonzero
assert_out "Ungültiger Hostname"

t "A8 --update und --uninstall kombiniert"
reset_state
run --update --uninstall
assert_nonzero
assert_out "nicht kombiniert"

t "A9 ungültiger RDP-Benutzer"
reset_state
run --rdp-user root --yes
assert_nonzero
assert_out "Ungültiger RDP-Benutzer"

t "A10 RDP-Passwort mit Doppelpunkt"
reset_state
run --rdp-password 'a:b' --yes
assert_nonzero
assert_out "Ungültiges RDP-Passwort"

t "A11 ungültige Locale"
reset_state
run --locale 'de_DE;rm' --yes
assert_nonzero
assert_out "Ungültige Locale"

# ══════════════════════════ B. Status/Uninstall ohne CT ═════════════════════
t "B1 --status ohne Container"
reset_state
run --status
assert_exit 0
assert_out "Kein Container mit Hostname"

t "B2 --uninstall ohne Container"
reset_state
run --uninstall --yes
assert_exit 0
assert_out "nichts zu tun"

# ══════════════════════════ C. Happy-Path-Installation ══════════════════════
t "C1 Installation (Defaults, --yes)"
reset_state
run --yes
assert_exit 0
assert_out "Container 100 erstellt"
assert_calls 1 "pct create 100 local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst"
assert_no_calls "pveam download"
assert_calls 1 "--hostname flectarmail"
assert_calls 1 "--cores 2"
assert_calls 1 "--memory 2048"
assert_calls 1 "--swap 1024"
assert_calls 1 "--rootfs local-lvm:10"
assert_calls 1 "--net0 name=eth0,bridge=vmbr0,ip=dhcp"
assert_calls 1 "--unprivileged 1"
assert_calls 1 "--features nesting=1,keyctl=1"
assert_calls 1 "--onboot 1"
assert_calls 1 "--start 1"
assert_calls 1 "--password"
assert_no_calls "--ssh-public-keys"
assert_calls 1 "pct set 100 --onboot 1"
assert_calls 1 "pct push 100"
assert_file "$STATE/pushed/setup-inner.sh"
assert_file "$STATE/pushed/.flectar-rdp-password"
if [[ -s "$STATE/pushed/.flectar-rdp-password" ]]; then
  pass "RDP-Passwort wurde gepusht (nicht leer)"
else
  fail "RDP-Passwort-Datei ist leer"
fi
if bash -n "$STATE/pushed/setup-inner.sh" 2>/dev/null; then
  pass "gepushtes setup-inner.sh syntaktisch gültig"
else
  fail "gepushtes setup-inner.sh hat Syntaxfehler"
fi
assert_fcontains "$STATE/pushed/setup-inner.sh" "apt_get install"
assert_fcontains "$STATE/pushed/setup-inner.sh" "xfce4"
assert_fcontains "$STATE/pushed/setup-inner.sh" "xrdp xorgxrdp"
assert_fcontains "$STATE/pushed/setup-inner.sh" "gnome-keyring"
assert_fcontains "$STATE/pushed/setup-inner.sh" "libpam-gnome-keyring"
assert_fcontains "$STATE/pushed/setup-inner.sh" "xdg-desktop-portal-gtk"
assert_fcontains "$STATE/pushed/setup-inner.sh" "firefox-esr"
assert_fcontains "$STATE/pushed/setup-inner.sh" "xvfb-run"
assert_fcontains "$STATE/pushed/setup-inner.sh" "api.github.com/repos/flectar/mail/releases/latest"
assert_fcontains "$STATE/pushed/setup-inner.sh" "flectar-mail"
assert_fcontains "$STATE/pushed/setup-inner.sh" "chpasswd"
assert_fcontains "$STATE/pushed/setup-inner.sh" ".xsession"
assert_fcontains "$STATE/pushed/setup-inner.sh" "exec dbus-run-session -- startxfce4"
assert_fcontains "$STATE/pushed/setup-inner.sh" "autostart/flectar-mail.desktop"
assert_fcontains "$STATE/pushed/setup-inner.sh" "firefox-esr.desktop"
assert_fcontains "$STATE/pushed/setup-inner.sh" "systemctl restart xrdp"
assert_fcontains "$STATE/pushed/setup-inner.sh" ":3389"
assert_fcontains "$STATE/pushed/setup-inner.sh" "port=-1"
assert_fcontains "$STATE/pushed/setup-inner.sh" 'sec == "[Xorg]"'
assert_fcontains "$STATE/pushed/setup-inner.sh" 'chown "$RDP_USER:$RDP_GROUP" "$HOME_DIR/.config"'
assert_fcontains "$STATE/pushed/setup-inner.sh" "if timeout 45 runuser"
assert_fcontains "$STATE/pushed/setup-inner.sh" 'HOME="$SMOKE_HOME"'
assert_fcontains "$STATE/pushed/setup-inner.sh" "/etc/flectar-mail.conf"
assert_fcontains "$STATE/pushed/setup-inner.sh" "timedatectl set-timezone"
assert_fcontains "$STATE/pushed/setup-inner.sh" "locale-gen"
assert_calls 1 "pct exec 100 -- env RDP_USER=flectar"
assert_calls 1 "TZ_NAME=Europe/Berlin"
assert_calls 1 "LOCALE_NAME=de_DE.UTF-8"
assert_calls 1 "HOST_DNS="
assert_out "DNS im Container funktioniert"
assert_out "xrdp-Service läuft (RDP-Port 3389)"
assert_out "xrdp lauscht im Container auf Port 3389"
assert_out "Flectar Mail installiert (Paketversion 0.1.0~beta.2)"
assert_out "Desktop-Benutzer 'flectar' vorhanden"
assert_out "xrdp-Konfiguration vorhanden (/etc/xrdp/xrdp.ini)"
assert_out "RDP-Port vom Host erreichbar: 10.120.5.101:3389"
assert_out "Flectar Mail ist bereit!"
assert_out "10.120.5.101:3389"
assert_out "Benutzer:   flectar"
assert_out "Passwort:"
assert_out "Ressourcen: 2 vCPU, 2048 MB RAM, 10 GB Disk (local-lvm)"
assert_out "Update:"
assert_out "Deinstall:"
assert_out "xfreerdp /v:10.120.5.101:3389 /u:flectar"

t "C2 Custom-Optionen (ID, IP, SSH-Key, Ressourcen, RDP-User/Passwort, Locale)"
reset_state
KEYFILE="$CASE_DIR/id_test.pub"
echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAItestkey test@example" > "$KEYFILE"
run --yes --id 250 --hostname fm-test --ip 192.168.1.50/24 --gateway 192.168.1.1 \
    --sshkey "$KEYFILE" --cores 4 --memory 4096 --rootfs 20 --storage local \
    --rdp-user mailuser --rdp-password 'Geheim123!' --locale en_US.UTF-8
assert_exit 0
assert_calls 1 "pct create 250"
assert_calls 1 "--hostname fm-test"
assert_calls 1 "--cores 4"
assert_calls 1 "--memory 4096"
assert_calls 1 "--rootfs local:20"
assert_calls 1 "--net0 name=eth0,bridge=vmbr0,ip=192.168.1.50/24,gw=192.168.1.1"
assert_calls 1 "--ssh-public-keys"
assert_calls 1 "pct exec 250 -- env RDP_USER=mailuser"
assert_calls 1 "LOCALE_NAME=en_US.UTF-8"
assert_out "192.168.1.50:3389"
assert_out "Benutzer:   mailuser"
assert_out "Passwort:   Geheim123!"
assert_out "Ressourcen: 4 vCPU, 4096 MB RAM, 20 GB Disk (local)"
if [[ "$(cat "$STATE/pushed/.flectar-rdp-password" 2>/dev/null)" == "Geheim123!" ]]; then
  pass "RDP-Passwort korrekt gepusht"
else
  fail "RDP-Passwort falsch gepusht"
fi

t "C3 Template-Download (arch-bewusst, Debian 13 amd64)"
reset_state
: > "$STATE/templates.list"
run --yes
assert_exit 0
assert_calls 1 "pveam download local debian-13-standard_13.6-1_amd64.tar.zst"
assert_calls 1 "pct create 100 local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst"

t "C4 DNS-Fallback bei gestörtem DNS"
reset_state
touch "$STATE/dns-broken"
run --yes
assert_exit 0
assert_out "DNS im Container gestört"
assert_out "DNS-Fallback aktiv"
assert_calls 1 "dhclient-enter-hooks"

t "C5 onboot-Warnung wenn pct set fehlschlägt"
reset_state
touch "$STATE/onboot_not_applied" "$STATE/onboot_fail"
run --yes
assert_exit 0
assert_out "onboot konnte nicht auf 1 gesetzt werden"

# ══════════════════════════ D. Idempotenz & --force ═════════════════════════
t "D1 zweiter Install ohne --force bricht ab"
reset_state
run --yes
: > "$STATE/calls.log"
run --yes
assert_nonzero
assert_out "existiert bereits"
assert_no_calls "pct create"

t "D2 --force löscht vorhandenen CT und legt neu an"
: > "$STATE/calls.log"
run --yes --force
assert_exit 0
assert_calls 1 "pct destroy 100 --purge"
assert_calls 1 "pct create 100"
assert_calls 1 "pct stop 100"
assert_out "Flectar Mail ist bereit!"

# ══════════════════════════ E. --update ═════════════════════════════════════
t "E1 --update nutzt bestehenden CT und behält Benutzer"
printf 'RDP_USER=mailuser\nLOCALE_NAME=de_DE.UTF-8\n' > "$STATE/100.conf"
: > "$STATE/calls.log"
run --update --yes
assert_exit 0
assert_out "Update Flectar Mail"
assert_out "Update abgeschlossen"
assert_out "Benutzer:   mailuser"
assert_out "blieben erhalten"
assert_calls 1 "pct exec 100 -- env RDP_USER=mailuser"
assert_no_calls "pct create"
assert_no_calls "pveam download"
assert_no_out "Passwort:"
if [[ ! -s "$STATE/pushed/.flectar-rdp-password" ]]; then
  pass "Update pusht leeres Passwort (unverändert)"
else
  fail "Update würde Passwort überschreiben"
fi

t "E2 --update startet gestoppten CT"
echo "stopped" > "$STATE/100.status"
sed -i 's/^100 running /100 stopped /' "$STATE/list.txt"
: > "$STATE/calls.log"
run --update --yes
assert_exit 0
assert_calls 1 "pct start 100"
assert_out "Update abgeschlossen"

t "E3 --update ohne Container"
reset_state
run --update --yes
assert_nonzero
assert_out "Kein Container mit Hostname"

t "E4 --update --rdp-password setzt neues Passwort"
reset_state
run --yes
printf 'RDP_USER=flectar\n' > "$STATE/100.conf"
: > "$STATE/calls.log"
run --update --yes --rdp-password 'NeuesPW2026'
assert_exit 0
assert_out "Passwort:   NeuesPW2026"
if [[ "$(cat "$STATE/pushed/.flectar-rdp-password" 2>/dev/null)" == "NeuesPW2026" ]]; then
  pass "neues Passwort gepusht"
else
  fail "neues Passwort nicht gepusht"
fi

t "E5 --update --rdp-user wechselt Benutzer und generiert Passwort"
reset_state
run --yes
printf 'RDP_USER=flectar\n' > "$STATE/100.conf"
: > "$STATE/calls.log"
run --update --yes --rdp-user neueruser
assert_exit 0
assert_calls 1 "pct exec 100 -- env RDP_USER=neueruser"
assert_out "Benutzer:   neueruser"
assert_out "Passwort:"
if [[ -s "$STATE/pushed/.flectar-rdp-password" ]]; then
  pass "Passwort für neuen Benutzer generiert"
else
  fail "kein Passwort für neuen Benutzer"
fi

# ══════════════════════════ F. --status ═════════════════════════════════════
t "F1 --status (CT läuft)"
reset_state
run --yes
OUT="$CASE_DIR/status-out.log"
set +e
"${RUN_PREFIX[@]}" --status >"$OUT" 2>&1 </dev/null
RC=$?
set -e
assert_exit 0
assert_out "Container:  100 (flectarmail) – running"
assert_out "Service:    xrdp läuft (RDP-Port 3389)"
assert_out "App:        Flectar Mail 0.1.0~beta.2"
assert_out "Benutzer:   flectar"
assert_out "RDP:        10.120.5.101:3389  (Port offen)"
assert_out "Mail-Daten: /home/flectar (512K)"
assert_out "Passwort vergessen?"

t "F2 --status (CT gestoppt)"
echo "stopped" > "$STATE/100.status"
sed -i 's/^100 running /100 stopped /' "$STATE/list.txt"
run --status
assert_exit 0
assert_out "nicht gestartet"
assert_out "pct start 100"

# ══════════════════════════ G. --uninstall ══════════════════════════════════
t "G1 --uninstall ohne --yes (keine Bestätigung)"
echo "running" > "$STATE/100.status"
sed -i 's/^100 stopped /100 running /' "$STATE/list.txt"
run --uninstall
assert_nonzero
assert_out "Keine Bestätigung erhalten"
if /bin/grep -q "^100 " "$STATE/list.txt"; then pass "Container nach Abbruch noch vorhanden"; else fail "Container wurde ungefragt gelöscht"; fi

t "G2 --uninstall --yes löscht Container"
: > "$STATE/calls.log"
run --uninstall --yes
assert_exit 0
assert_out "gelöscht"
assert_calls 1 "pct destroy 100 --purge"
run --status
assert_exit 0
assert_out "Kein Container mit Hostname"

# ══════════════════════════ H. Storage-Auswahl ══════════════════════════════
t "H1 kein Thin-Pool → Fallback local mit Warnung"
reset_state
printf 'local dir active 500 400\n' > "$STATE/storage.txt"
run --yes
assert_exit 0
assert_out "Kein Thin-Pool mit ausreichender Reserve"
assert_calls 1 "--rootfs local:10"

t "H2 expliziter ungültiger Storage bricht ab"
reset_state
run --yes --storage gibt-es-nicht
assert_nonzero
assert_out "existiert nicht oder unterstützt kein rootdir"

t "H3 Template-Storage getrennt vom rootfs-Storage"
reset_state
run --yes
assert_calls 1 "pveam list"
assert_calls 1 "pct create 100 local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst"
assert_calls 1 "--rootfs local-lvm:10"

t "H4 Thin-Pool ohne Reserve → Fallback auf dir-Storage"
reset_state
printf 'local-lvm lvmthin active 20 10\nlocal dir active 200 100\n' > "$STATE/storage.txt"
run --yes
assert_exit 0
assert_out "Kein Thin-Pool mit ausreichender Reserve"
assert_calls 1 "--rootfs local:10"

t "H5 nirgends genug Platz → Abbruch vor pct create"
reset_state
printf 'local-lvm lvmthin active 20 10\nlocal dir active 10 4\n' > "$STATE/storage.txt"
run --yes
assert_nonzero
assert_out "Kein Storage hat genug freien Platz"
assert_no_calls "pct create"

t "H6 PVE-9-KiB-Header wird korrekt geparst (Thin-Pool zuerst)"
reset_state
touch "$STATE/storage-kib"
run --yes
assert_exit 0
assert_calls 1 "--rootfs local-lvm:10"

t "H7 inaktiver Thin-Pool wird übersprungen"
reset_state
printf 'local-lvm lvmthin inactive 500 400\nlocal dir active 200 100\n' > "$STATE/storage.txt"
run --yes
assert_exit 0
assert_out "Kein Thin-Pool mit ausreichender Reserve"
assert_calls 1 "--rootfs local:10"

# ══════════════════════════ I. Fehlerkette ══════════════════════════════════
t "I1 xrdp-Service startet nicht → vollständige Fehlerkette"
reset_state
touch "$STATE/xrdp_fail"
run --yes
assert_nonzero
assert_out "FEHLER"
assert_out "Exit-Code :"
assert_out "Phase     : Verifikation"
assert_out "CTID      : 100"
assert_out "xrdp-Service läuft nicht"
assert_out "Container-Diagnose (100)"
assert_out "journalctl -u xrdp"

t "I2 Setup-Script schlägt fehl → Fehlerkette mit Phase"
reset_state
touch "$STATE/setup_fail"
run --yes
assert_nonzero
assert_out "FEHLER"
assert_out "Phase     : App-Installation"
assert_out "CTID      : 100"

t "I3 pct create schlägt fehl"
reset_state
touch "$STATE/create_fail"
run --yes
assert_nonzero
assert_out "FEHLER"
assert_out "pct create 100 fehlgeschlagen"

t "I4 Paket fehlt → Verifikation schlägt fehl"
reset_state
touch "$STATE/pkg_fail"
run --yes
assert_nonzero
assert_out "Paket flectar-mail ist nicht korrekt installiert"
assert_out "Phase     : Verifikation"

t "I5 xrdp lauscht nicht auf 3389"
reset_state
touch "$STATE/listen_fail"
run --yes
assert_nonzero
assert_out "xrdp lauscht nicht auf Port 3389"
assert_out "Phase     : Verifikation"

t "I6 xrdp.ini fehlt"
reset_state
touch "$STATE/xrdp_ini_missing"
run --yes
assert_nonzero
assert_out "xrdp-Konfiguration fehlt im Container"

t "I7 Container startet nach create nicht (falsche Architektur)"
reset_state
touch "$STATE/spawn_fail"
run --yes
assert_nonzero
assert_out "läuft nach pct create nicht"
assert_out "Architektur"

t "I8 RDP-Port vom Host nicht erreichbar → Warnung, Exit 0"
reset_state
rm -f "$STATE/rdp-open"
run --yes
assert_exit 0
assert_out "RDP-Port vom Host nicht erreichbar"
assert_out "Flectar Mail ist bereit!"

# ══════════════════════════ J. Debug / non-interaktiv / Einzeiler ═══════════
t "J1 --debug liefert bash -x-Trace"
reset_state
run --status --debug
assert_exit 0
if /bin/grep -qE '^\+ ' "$OUT"; then pass "bash -x-Trace vorhanden"; else fail "kein bash -x-Trace"; fi

t "J2 --non-interactive entspricht --yes"
reset_state
run --non-interactive
assert_exit 0
assert_out "Flectar Mail ist bereit"

t "J3 Trenner -- vor Optionen (direkt und im README-bash-c-Muster)"
reset_state
run -- --status
assert_exit 0
assert_out "Kein Container mit Hostname"
OUT="$CASE_DIR/out-bashc.log"
set +e
if [[ "$(id -u)" -ne 0 ]] && command -v unshare >/dev/null 2>&1 && unshare -rm true 2>/dev/null; then
  unshare -rm bash -c "$(cat "$INSTALLER")" -- --status >"$OUT" 2>&1 </dev/null
else
  bash -c "$(cat "$INSTALLER")" -- --status >"$OUT" 2>&1 </dev/null
fi
RC=$?
set -e
assert_exit 0
assert_out "Kein Container mit Hostname"

t "J4 README-bash-c-Muster mit Optionen hinter --"
reset_state
OUT="$CASE_DIR/out-bashc-opts.log"
set +e
if [[ "$(id -u)" -ne 0 ]] && command -v unshare >/dev/null 2>&1 && unshare -rm true 2>/dev/null; then
  unshare -rm bash -c "$(cat "$INSTALLER")" -- --rootfs 4 >"$OUT" 2>&1 </dev/null
else
  bash -c "$(cat "$INSTALLER")" -- --rootfs 4 >"$OUT" 2>&1 </dev/null
fi
RC=$?
set -e
assert_nonzero
assert_out "Disk muss mindestens 6 GB"

t "J5 bash -c ohne Trenner (\$0=--non-interactive) installiert"
reset_state
OUT="$CASE_DIR/out-bashc-direct.log"
set +e
if [[ "$(id -u)" -ne 0 ]] && command -v unshare >/dev/null 2>&1 && unshare -rm true 2>/dev/null; then
  unshare -rm bash -c "$(cat "$INSTALLER")" --non-interactive >"$OUT" 2>&1 </dev/null
else
  bash -c "$(cat "$INSTALLER")" --non-interactive >"$OUT" 2>&1 </dev/null
fi
RC=$?
set -e
assert_exit 0
assert_out "Flectar Mail ist bereit!"

# ══════════════════════════ K. Repo/Deploy-Dateien ══════════════════════════
t "K1 Repo-Dateien vorhanden"
assert_file "$REPO_ROOT/install/flectarmail.sh"
assert_file "$REPO_ROOT/README.md"
if bash -n "$REPO_ROOT/install/flectarmail.sh" 2>/dev/null; then pass "Installer syntaktisch gültig"; else fail "Installer Syntaxfehler"; fi
if [[ -f "$REPO_ROOT/docs/preview.png" ]]; then pass "docs/preview.png vorhanden"; else echo "  (Hinweis: docs/preview.png fehlt noch – wird beim Live-Test aufgenommen)"; fi

# ══════════════════════════ Ergebnis ════════════════════════════════════════
echo
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  Ergebnis: ${PASS} passed / ${FAIL} failed"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
if (( FAIL > 0 )); then exit 1; fi
