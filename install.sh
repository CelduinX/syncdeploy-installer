#!/usr/bin/env bash
# SyncDeploy-Installer: richtet auf einem Ubuntu-Server Docker und den kompletten SyncDeploy-Stack ein.
# Die Docker-Images kommen fertig gebaut aus den Releases des öffentlichen Installer-Repositorys.
#
#   curl -fsSL <Adresse dieses Skripts> | sudo bash
#   curl -fsSL <Adresse dieses Skripts> | sudo bash -s -- --help
#
# Erneuter Aufruf aktualisiert die Installation; Daten, .env und Zugangsdaten bleiben erhalten.
# Dieses Skript enthält keine Geheimnisse und darf öffentlich liegen. Doku: docs/INSTALLATION.md
#
# Alles steckt in Funktionen, main wird erst in der letzten Zeile aufgerufen: Ein abgebrochener
# Download führt dadurch nie ein halbes Skript aus.
set -euo pipefail
export LC_ALL=C.UTF-8
umask 022

RELEASES="https://github.com/CelduinX/syncdeploy-installer/releases"
RELEASE="${SD_VERSION:-}" # leer: neueste; nicht VERSION nennen, das setzt /etc/os-release
DIR="/opt/syncdeploy"
IMPORT_DIR="/srv/syncdeploy-import"
LOG="/var/log/syncdeploy-install.log"
HTTP_PORT="${SD_HTTP_PORT:-80}"
NETBOOT_MODE="${SD_NETBOOT_MODE:-}" # leer: Rückfrage, ohne Rückfrage proxy
IFACE="${SD_INTERFACE:-}"
SOURCE="${SD_SOURCE:-}"
ASSUME_YES=0
DHCP_PENDING=0 # DHCP-Server eingerichtet, aber noch nicht aktiv
DHCP_CMD="/usr/local/sbin/syncdeploy-dhcp"
NETPLAN_FILE="/etc/netplan/90-syncdeploy.yaml"
MIN_DISK_GIB=20
SEED_PORT=6881
UPDATE_PORT=8090

WORK=""
DHCP_FROM="" DHCP_TO="" DHCP_ROUTER="${SD_DHCP_ROUTER:-}" DHCP_DNS="${SD_DHCP_DNS:-}" NETMASK=""
DHCP_RANGE="${SD_DHCP_RANGE:-}"
RECONF=0
IP="" NET="" BITS=0 DYNAMIC=0 UPDATE=0 HAVE_TTY=0
JOB_PID=""
NOTES=()

usage() {
  cat <<'EOF'
SyncDeploy-Installer für Ubuntu Server (22.04 oder neuer, x86_64)

Aufruf:  sudo bash install.sh [Optionen]

  --interface NAME   Netzwerkkarte im Boot-Netz (Standard: automatisch, bei mehreren mit Rückfrage)
  --port NUMMER      Port der WebUI (Standard: 80)
  --mode MODUS       proxy: PXE-Proxy neben dem vorhandenen DHCP-Server, dort ist nichts zu ändern (Standard)
                     dhcp:  SyncDeploy ist selbst der DHCP-Server. Er wird eingerichtet, aber erst am Ende
                            auf Nachfrage aktiviert; ein vorhandener DHCP-Server stört die Installation nicht
                     tftp:  DHCP-Optionen 66/67 setzt der vorhandene DHCP-Server
                     Bei einer bestehenden Installation stellt --mode den Modus um.
  --dhcp-range A-B   Adressbereich für --mode dhcp, z. B. 192.168.1.100-192.168.1.200
  --dhcp-router IP   Gateway für die Rechner (Standard: Gateway dieses Servers)
  --dhcp-dns LISTE   DNS-Server, durch Komma getrennt (Standard: DNS-Server dieses Servers)
  --version NAME     bestimmtes Release statt des neuesten
  --source ORDNER    Release-Dateien aus einem Ordner statt von GitHub (Server ohne Zugang zu GitHub)
  --yes              keine Rückfragen
  --help             diese Hilfe
EOF
}

# ---------- Darstellung ----------
setup_ui() {
  if { : >/dev/tty; } 2>/dev/null; then HAVE_TTY=1; fi
  FANCY=0 COLS=80
  if [ -t 1 ] && [ "${TERM:-dumb}" != dumb ]; then FANCY=1; fi
  if [ "$FANCY" = 1 ] && [ -z "${NO_COLOR:-}" ]; then
    R=$'\e[0m' B=$'\e[1m' D=$'\e[2m' OKC=$'\e[32m' WARNC=$'\e[33m' ERRC=$'\e[31m' ACC=$'\e[94m'
  else
    R="" B="" D="" OKC="" WARNC="" ERRC="" ACC=""
  fi
  # Die Textkonsole (TERM=linux) hat keine Braille- und Häkchen-Zeichen, und "dim" ist dort kaum lesbar.
  if [ "${TERM:-}" = linux ] || [ "$FANCY" = 0 ]; then
    SPIN=('|' '/' '-' "\\") T_OK="OK" T_ERR="!!" T_WARN=" !" D=""
  else
    SPIN=(⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏) T_OK=" ✓" T_ERR=" ✗" T_WARN=" !"
  fi
}

repeat() { local s="" i; for ((i = 0; i < $2; i++)); do s+=$1; done; printf '%s' "$s"; }
pad() { local s=$1 n=$2; printf '%s' "$s"; ((${#s} < n)) && repeat ' ' $((n - ${#s})) || true; }
fmt_time() { if (($1 < 60)); then printf '%d s' "$1"; else printf '%d:%02d min' $(($1 / 60)) $(($1 % 60)); fi; }
headline() { printf '\n  %s%s%s\n' "$B" "$1" "$R"; }
fact() { printf '     %s%s%s%s\n' "$D" "$(pad "$1" 12)" "$R" "$2"; }
line_ok() { printf '  %s%s%s  %s%s%s%s\n' "$OKC" "$T_OK" "$R" "$(pad "$1" 42)" "$D" "${2:-}" "$R"; }
warn() { printf '  %s%s  %s%s\n' "$WARNC" "$T_WARN" "$1" "$R"; }

banner() {
  printf '\n  %s%sSyncDeploy%s  %sInstallation%s\n' "$B" "$ACC" "$R" "$D" "$R"
  printf '  %s%s%s\n' "$ACC" "$(repeat ─ 58)" "$R"
}

die() {
  trap - ERR
  printf '\n  %s%s  %s%s\n' "$ERRC" "$T_ERR" "$1" "$R" >&2
  shift
  local l
  for l in "$@"; do printf '      %s\n' "$l" >&2; done
  printf '\n' >&2
  exit 1
}

cleanup() {
  local rc=$?
  if [ -n "$JOB_PID" ]; then pkill -P "$JOB_PID" 2>/dev/null || true; kill "$JOB_PID" 2>/dev/null || true; fi
  if [ "${FANCY:-0}" = 1 ]; then printf '\e[?25h'; fi
  if [ -n "$WORK" ]; then rm -rf "$WORK"; fi
  return "$rc"
}
interrupted() { printf '\n'; die "Abgebrochen." "Der Installer lässt sich jederzeit erneut starten."; }

download_progress() {
  local file have total
  [ -s "$WORK/current" ] && [ -s "$WORK/total" ] || return 0
  read -r file <"$WORK/current" || return 0
  read -r total <"$WORK/total" || return 0
  have=$(stat -c %s "$file" 2>/dev/null || echo 0)
  if ((total > 1048576)); then printf ' · %d %% von %d MB' $((have * 100 / total)) $((total / 1048576)); fi
}
# step TITEL FUNKTION [ARGUMENTE]: Funktion im Hintergrund, Ausgabe ins Protokoll, Anzeige mit Laufzeit.
# Nie innerhalb von if/&&/|| aufrufen, sonst wirkt "set -e" in der Funktion nicht.
step() {
  local title=$1 start=$SECONDS i=0 rc=0 from detail
  shift
  printf '\n===== %s  %s\n' "$(date '+%F %T')" "$title" >>"$LOG"
  from=$(($(wc -l <"$LOG") + 1))
  (
    trap - EXIT INT TERM
    set -euo pipefail
    "$@"
  ) >>"$LOG" 2>&1 </dev/null &
  JOB_PID=$!
  if [ "$FANCY" = 1 ]; then
    COLS=$(tput cols 2>/dev/null || echo 80)
    printf '\e[?25l'
    while kill -0 "$JOB_PID" 2>/dev/null; do
      detail="$(fmt_time $((SECONDS - start)))$(download_progress)"
      if ((COLS < 76)); then detail=""; fi
      printf '\r\e[K  %s %s%s  %s%s%s%s' "$ACC" "${SPIN[i++ % ${#SPIN[@]}]}" "$R" "$(pad "$title" 42)" "$D" "$detail" "$R"
      sleep 0.15
    done
    printf '\r\e[K\e[?25h'
  fi
  wait "$JOB_PID" || rc=$?
  JOB_PID=""
  if ((rc != 0)); then
    printf '  %s%s%s  %s\n\n' "$ERRC" "$T_ERR" "$R" "$title"
    printf '  Letzte Ausgaben:\n'
    tail -n +"$from" "$LOG" | tail -n 12 | tr -d '\r' | cut -c1-110 | sed 's/^/    │ /'
    die "Die Installation wurde beim Schritt „${title}“ angehalten." \
      "Vollständiges Protokoll: $LOG" "Nach dem Beheben denselben Befehl erneut ausführen."
  fi
  line_ok "$title" "$(fmt_time $((SECONDS - start)))"
}

# ---------- Prüfungen ----------
check_system() {
  [ "$(id -u)" = 0 ] || die "Der Installer braucht Root-Rechte." "Bitte mit sudo ausführen: … | sudo bash"
  [ -r /etc/os-release ] || die "Das Betriebssystem wurde nicht erkannt."
  # shellcheck disable=SC1091
  . /etc/os-release
  [ "${ID:-}" = ubuntu ] || die "SyncDeploy wird auf Ubuntu Server installiert, gefunden: ${PRETTY_NAME:-unbekannt}."
  dpkg --compare-versions "$VERSION_ID" ge 22.04 || die "Ubuntu $VERSION_ID ist zu alt, nötig ist 22.04 oder neuer."
  [ "$(dpkg --print-architecture)" = amd64 ] || die "Nötig ist ein 64-Bit-System mit Intel- oder AMD-Prozessor (x86_64)."
  [ -d /run/systemd/system ] || die "systemd läuft nicht, der Docker-Dienst ließe sich nicht einrichten."
  OS_NAME=$PRETTY_NAME
  CODENAME=${UBUNTU_CODENAME:-$VERSION_CODENAME}

  case "$NETBOOT_MODE" in "" | proxy | tftp | dhcp) ;; *) die "Unbekannter Modus „${NETBOOT_MODE}“, möglich sind proxy, dhcp und tftp." ;; esac
  [[ "$HTTP_PORT" =~ ^[0-9]{1,5}$ ]] && ((10#$HTTP_PORT >= 1 && 10#$HTTP_PORT <= 65535)) || die "Ungültiger Port: $HTTP_PORT"

  if [ -f "$DIR/.env" ] && [ -f "$DIR/docker-compose.yml" ]; then
    UPDATE=1
  elif [ -d "$DIR" ] && [ -n "$(ls -A "$DIR")" ]; then
    die "$DIR existiert bereits, enthält aber keine SyncDeploy-Installation." "Bitte den Ordner prüfen und verschieben."
  fi
  if [ -e "$DIR/.git" ]; then
    die "$DIR ist ein Git-Arbeitsverzeichnis, der Installer würde es ersetzen." "Dort bitte mit git pull und docker compose arbeiten."
  fi

  local mem disk path=/var
  mem=$(awk '/^MemTotal/ {print int($2 / 1024)}' /proc/meminfo)
  ((mem >= 1800)) || die "Zu wenig Arbeitsspeicher: $mem MB, nötig sind mindestens 2 GB (empfohlen 4 GB)."
  if ((mem < 3500)); then NOTES+=("Nur $mem MB Arbeitsspeicher, empfohlen sind 4 GB."); fi
  if [ -d /var/lib/docker ]; then path=/var/lib/docker; fi
  disk=$(df -Pk "$path" | awk 'NR == 2 {print int($4 / 1048576)}')
  if ((UPDATE == 0)); then
    ((disk >= MIN_DISK_GIB)) || die "Zu wenig freier Speicher unter $path: $disk GB, nötig sind mindestens $MIN_DISK_GIB GB."
    if ((disk < 100)); then NOTES+=("Nur $disk GB frei. Windows-Images brauchen je etwa 5 bis 20 GB."); fi
  fi
}

env_set() { # Werte sind geprüfte Adressen und Namen ohne Sonderzeichen
  if grep "^$1=" "$DIR/.env" >/dev/null; then sed -i "s|^$1=.*|$1=$2|" "$DIR/.env"; else printf '%s=%s\n' "$1" "$2" >>"$DIR/.env"; fi
}
env_get() { sed -n "s/^$1=//p" "$DIR/.env" | tail -n 1 | tr -d '\r'; }

is_ip() {
  local o
  [[ "$1" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
  for o in ${1//./ }; do ((10#$o <= 255)) || return 1; done
}
ip2n() { local a b c d; IFS=. read -r a b c d <<<"$1"; echo $(((10#$a << 24) + (10#$b << 16) + (10#$c << 8) + 10#$d)); }
n2ip() { echo "$(($1 >> 24 & 255)).$(($1 >> 16 & 255)).$(($1 >> 8 & 255)).$(($1 & 255))"; }
mask_n() { echo $(($1 == 0 ? 0 : (0xFFFFFFFF << (32 - $1)) & 0xFFFFFFFF)); }

select_network() {
  local names=() cidrs=() name cidr def i choice pick=-1
  while read -r name cidr; do
    case "$name" in lo | docker* | br-* | veth* | virbr* | lxdbr* | lxcbr* | tun* | wg* | tailscale* | zt*) continue ;; esac
    names+=("$name") cidrs+=("$cidr")
  done < <(ip -o -4 addr show scope global | awk '!/ secondary / {sub(/@.*/, "", $2); print $2, $4}')
  ((${#names[@]} > 0)) || die "Keine Netzwerkkarte mit IPv4-Adresse gefunden."

  def=$(ip -4 route show default | awk '{for (i = 1; i < NF; i++) if ($i == "dev") {print $(i + 1); exit}}')
  for i in "${!names[@]}"; do
    if [ "${names[i]}" = "${IFACE:-$def}" ]; then pick=$i; break; fi
  done
  if [ -n "$IFACE" ] && ((pick < 0)); then die "Netzwerkkarte „${IFACE}“ nicht gefunden oder ohne IPv4-Adresse." "Vorhanden: ${names[*]}"; fi
  if ((pick < 0)); then pick=0; fi

  if [ -z "$IFACE" ] && ((${#names[@]} > 1 && ASSUME_YES == 0 && HAVE_TTY == 1)); then
    headline "Über welche Netzwerkkarte starten die Rechner?"
    for i in "${!names[@]}"; do printf '     %s%d%s  %s %s\n' "$ACC" $((i + 1)) "$R" "$(pad "${names[i]}" 12)" "${cidrs[i]}"; done
    while :; do
      printf '     Auswahl [%d]: ' $((pick + 1))
      read -r choice </dev/tty || choice=""
      if [ -z "$choice" ]; then break; fi
      if [[ "$choice" =~ ^[0-9]{1,2}$ ]] && ((10#$choice >= 1 && 10#$choice <= ${#names[@]})); then pick=$((10#$choice - 1)); break; fi
    done
  fi
  IFACE=${names[pick]} IP=${cidrs[pick]%/*} BITS=${cidrs[pick]#*/}
  NETMASK=$(n2ip "$(mask_n "$BITS")") NET=$(n2ip $(($(ip2n "$IP") & $(mask_n "$BITS"))))
  if ip -o -4 addr show dev "$IFACE" | grep -F " $IP/" | grep ' dynamic ' >/dev/null; then DYNAMIC=1; fi
}

# ---------- DHCP ----------
# Prüft einen Bereich "A-B" und setzt DHCP_FROM/DHCP_TO, sonst steht der Grund in DHCP_ERR
DHCP_ERR=""
set_range() {
  local from=${1%%-*} to=${1#*-} f t n net bcast
  from=${from// /} to=${to// /}
  if ! is_ip "$from" || ! is_ip "$to"; then DHCP_ERR="Bitte als Anfang-Ende angeben, z. B. $(suggest_range)"; return 1; fi
  f=$(ip2n "$from") t=$(ip2n "$to") net=$(ip2n "$NET")
  bcast=$((net + (1 << (32 - BITS)) - 1))
  if ((f > t)); then DHCP_ERR="Der Anfang liegt hinter dem Ende."; return 1; fi
  if ((f <= net || t >= bcast)); then DHCP_ERR="Der Bereich liegt nicht im Netz $NET/$BITS."; return 1; fi
  for n in "$IP" "$DHCP_ROUTER"; do
    if [ -n "$n" ] && (($(ip2n "$n") >= f && $(ip2n "$n") <= t)); then DHCP_ERR="Der Bereich enthält die feste Adresse $n."; return 1; fi
  done
  DHCP_FROM=$(n2ip "$f") DHCP_TO=$(n2ip "$t")
}
# Erster Vorschlag, der weder Server noch Gateway enthält; leer, wenn das Netz dafür zu klein ist
suggest_range() {
  local net r
  net=$(ip2n "$NET")
  if ((BITS <= 24)); then
    for r in "100 200" "50 99" "201 250"; do
      r="$(n2ip $((net + ${r% *})))-$(n2ip $((net + ${r#* })))"
      if (set_range "$r"); then echo "$r"; return 0; fi
    done
  fi
  return 0
}

# Sucht per DHCPDISCOVER nach anderen DHCP-Servern am Netz und gibt deren Adressen aus.
# Fehlercode, wenn die Suche selbst nicht möglich war (dann ist nichts über das Netz bekannt).
find_dhcp_servers() {
  command -v python3 >/dev/null || return 1
  python3 - "$IFACE" "$IP" <<'EOF' 2>>"$LOG"
import os, socket, struct, sys, time
iface, own = sys.argv[1:]
mac = bytes.fromhex(open(f"/sys/class/net/{iface}/address").read().strip().replace(":", ""))
xid = os.urandom(4)
pkt = struct.pack("!BBBB4sHH16s", 1, 1, 6, 0, xid, 0, 0x8000, b"") + mac.ljust(16, b"\0") + bytes(192)
pkt += b"\x63\x82\x53\x63\x35\x01\x01\x37\x03\x01\x03\x06\xff"
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
s.setsockopt(socket.SOL_SOCKET, socket.SO_BINDTODEVICE, iface.encode())
s.bind(("", 68))
found = set()
for _ in range(2):
    s.sendto(pkt.ljust(300, b"\0"), ("255.255.255.255", 67))
    end = time.time() + 3
    while (left := end - time.time()) > 0:
        s.settimeout(left)
        try:
            data, (addr, _port) = s.recvfrom(2048)
        except socket.timeout:
            break
        if len(data) > 240 and data[0] == 2 and data[4:8] == xid and addr != own:
            found.add(addr)
print(" ".join(sorted(found)))
EOF
}

ask() { # Text, Vorgabe -> ANSWER
  printf '     %s%s: ' "$1" "${2:+ [$2]}"
  read -r ANSWER </dev/tty || ANSWER=""
  ANSWER=${ANSWER:-$2}
}

select_mode() {
  local interactive=0 range=$DHCP_RANGE def other
  if ((ASSUME_YES == 0 && HAVE_TTY == 1)); then interactive=1; fi
  if [ -z "$NETBOOT_MODE" ]; then
    NETBOOT_MODE=proxy
    if ((interactive == 1)); then
      headline "Wer vergibt im Boot-Netz die IP-Adressen?"
      printf '     %s1%s  Der vorhandene DHCP-Server, SyncDeploy ergänzt nur den Netzwerkstart\n' "$ACC" "$R"
      printf '     %s2%s  SyncDeploy (wird erst am Ende der Installation aktiviert)\n' "$ACC" "$R"
      while :; do
        ask "Auswahl" 1
        case "$ANSWER" in 1) break ;; 2) NETBOOT_MODE=dhcp; break ;; esac
      done
    fi
  fi
  if [ "$NETBOOT_MODE" != dhcp ]; then return 0; fi

  # Ein anderer DHCP-Server stört hier nicht: Aktiviert wird erst am Ende (dhcp_activate)
  printf '\n     %sSuche nach anderen DHCP-Servern …%s' "$D" "$R"
  other=$(find_dhcp_servers) || other=""
  if [ "$FANCY" = 1 ]; then printf '\r\e[K'; else printf '\n'; fi
  if [ -n "$other" ]; then
    printf '     Im Netz antwortet ein DHCP-Server: %s\n' "$other"
    printf '     Er kann während der Installation bleiben, der eigene wird erst am Ende aktiviert.\n'
  fi

  if [ -z "$DHCP_ROUTER" ]; then
    DHCP_ROUTER=$(ip -4 route show default dev "$IFACE" | awk '{for (i = 1; i < NF; i++) if ($i == "via") {print $(i + 1); exit}}')
  fi
  if [ -z "$DHCP_DNS" ]; then
    DHCP_DNS=$(awk '/^nameserver/ && $2 ~ /^[0-9.]+$/ && $2 !~ /^127\./ {print $2}' /run/systemd/resolve/resolv.conf /etc/resolv.conf 2>/dev/null | awk '!seen[$0]++' | head -n 3 | paste -sd, - || true)
  fi
  if ((interactive == 1)) && [ -z "$range" ]; then
    headline "DHCP-Server für $NET/$BITS"
    while :; do
      ask "Gateway (- für keins)" "${DHCP_ROUTER:--}"
      if [ "$ANSWER" = - ]; then DHCP_ROUTER=""; break; fi
      if is_ip "$ANSWER"; then DHCP_ROUTER=$ANSWER; break; fi
      warn "Das ist keine IPv4-Adresse."
    done
    while :; do
      ask "DNS-Server (- für keinen)" "${DHCP_DNS:--}"
      if [ "$ANSWER" = - ]; then DHCP_DNS=""; break; fi
      if valid_dns "$ANSWER"; then DHCP_DNS=${ANSWER// /}; break; fi
      warn "Bitte IPv4-Adressen angeben, mehrere durch Komma getrennt."
    done
    def=$(suggest_range)
    while :; do
      ask "Adressbereich" "$def"
      if set_range "$ANSWER"; then break; fi
      warn "$DHCP_ERR"
    done
  else
    if [ "$DHCP_ROUTER" = - ]; then DHCP_ROUTER=""; fi
    if [ "$DHCP_DNS" = - ]; then DHCP_DNS=""; fi
    [ -z "$DHCP_ROUTER" ] || is_ip "$DHCP_ROUTER" || die "Ungültiges Gateway: $DHCP_ROUTER"
    [ -z "$DHCP_DNS" ] || valid_dns "$DHCP_DNS" || die "Ungültige DNS-Server: $DHCP_DNS"
    range=${range:-$(suggest_range)}
    [ -n "$range" ] || die "Für das Netz $NET/$BITS bitte einen Adressbereich mit --dhcp-range angeben."
    set_range "$range" || die "Ungültiger DHCP-Bereich $range." "$DHCP_ERR"
  fi
}
valid_dns() {
  local d list=${1// /}
  [[ "$list" =~ ^[0-9.]+(,[0-9.]+)*$ ]] || return 1
  for d in ${list//,/ }; do is_ip "$d" || return 1; done
}

# port_busy tcp|udp PORT [alle]: belegt auf allen Adressen oder auf der Server-IP (mit "alle": auf irgendeiner)
port_busy() {
  ss -H -ln "--$1" 2>/dev/null | awk -v p="$2" -v ip="$IP" -v all="${3:-}" '
    { a = $4; port = a; sub(/.*:/, "", port); sub(/:[^:]*$/, "", a)
      if (port == p && (all != "" || a == "0.0.0.0" || a == "*" || a == "[::]" || a == ip)) f = 1 }
    END { exit !f }'
}

check_ports() {
  if port_busy tcp "$HTTP_PORT" alle; then
    die "Port $HTTP_PORT ist bereits belegt (z. B. durch einen anderen Webserver)." "Anderen Dienst beenden oder mit --port 8080 installieren."
  fi
  if port_busy udp 69; then die "Port 69/udp ist belegt, es läuft bereits ein TFTP-Server."; fi
  if [ "$NETBOOT_MODE" != tftp ]; then
    if port_busy udp 67 || port_busy udp 4011; then
      die "Port 67/udp oder 4011/udp ist belegt, auf diesem Server läuft bereits ein DHCP-Dienst." \
        "Den Dienst beenden oder mit --mode tftp installieren."
    fi
  fi
  if port_busy tcp "$SEED_PORT"; then die "Port $SEED_PORT/tcp ist belegt, er wird für die Image-Verteilung gebraucht."; fi
  if port_busy tcp "$UPDATE_PORT" alle; then die "Port $UPDATE_PORT/tcp ist belegt, er wird für die Verteilung der Windows Updates gebraucht."; fi
}

# ---------- DHCP aktivieren ----------
# Die Funktionen dieses Abschnitts stehen auch im Befehl $DHCP_CMD (install_dhcp_command) und laufen dort ohne Internet.
ask_yes() { # Frage, Vorgabe j|n
  while :; do
    ask "$1 (j/n)" "$2"
    case "$ANSWER" in j | J | ja | Ja) return 0 ;; n | N | nein | Nein) return 1 ;; esac
  done
}

# Karte, Adresse und Herkunft der Adresse einer bestehenden Installation
dhcp_net() {
  local want line cidr
  IFACE=$(env_get SD_INTERFACE)
  want=$(env_get SD_PUBLIC_URL)
  want=${want#*://}
  want=${want%%[:/]*}
  line=$(ip -o -4 addr show dev "$IFACE" scope global 2>/dev/null | awk -v w="$want" '
    !/ secondary / { if (first == "") first = $0; split($4, a, "/"); if (a[1] == w) { hit = $0 } }
    END { print (hit != "" ? hit : first) }')
  [ -n "$line" ] || return 1
  cidr=$(awk '{print $4}' <<<"$line")
  IP=${cidr%/*} BITS=${cidr#*/} DYNAMIC=0
  if [[ "$line" == *" dynamic "* ]]; then DYNAMIC=1; fi
  if [ "$IP" != "$want" ]; then warn "Die Adresse von $IFACE ist $IP, eingerichtet ist $want (SD_PUBLIC_URL in $DIR/.env)."; fi
}

# Trägt die bisher per DHCP bezogene Adresse fest ein (netplan). Sie bleibt gleich, eine SSH-Sitzung bleibt bestehen.
fix_address() {
  local id gw dns mac i
  command -v netplan >/dev/null || return 1
  mac=$(cat "/sys/class/net/$IFACE/address")
  # Kennung, unter der netplan die Karte führt (z. B. enp3s0, oder ein freier Name mit match)
  id=$(netplan get ethernets 2>>"$LOG" | python3 -c '
import sys, yaml
iface, mac = sys.argv[1:]
for name, c in (yaml.safe_load(sys.stdin) or {}).items():
    m = (c or {}).get("match") or {}
    if str(m.get("macaddress", "")).lower() == mac or (c or {}).get("set-name") == iface or m.get("name") == iface or (name == iface and not m):
        print(name)
        break
' "$IFACE" "$mac" 2>>"$LOG") || return 1
  [ -n "$id" ] || return 1
  gw=$(ip -4 route show default dev "$IFACE" | awk '{for (i = 1; i < NF; i++) if ($i == "via") {print $(i + 1); exit}}')
  dns=$(awk '/^nameserver/ && $2 ~ /^[0-9.]+$/ && $2 !~ /^127\./ {print $2}' /run/systemd/resolve/resolv.conf /etc/resolv.conf 2>/dev/null | awk '!seen[$0]++' | head -n 3 | paste -sd, - || true)
  (
    umask 077
    {
      printf '# Feste Adresse für SyncDeploy (eigener DHCP-Server)\nnetwork:\n  version: 2\n  ethernets:\n'
      printf '    %s:\n      dhcp4: false\n      addresses: [%s/%s]\n' "$id" "$IP" "$BITS"
      if [ -n "$gw" ]; then printf '      routes: [{to: default, via: %s}]\n' "$gw"; fi
      if [ -n "$dns" ]; then printf '      nameservers: {addresses: [%s]}\n' "$dns"; fi
    } >"$NETPLAN_FILE"
  )
  if netplan generate >>"$LOG" 2>&1 && netplan apply >>"$LOG" 2>&1; then
    for ((i = 0; i < 20; i++)); do
      sleep 1
      if ip -o -4 addr show dev "$IFACE" | grep -F " $IP/" | grep -v ' dynamic ' >/dev/null; then DYNAMIC=0; return 0; fi
    done
  fi
  rm -f "$NETPLAN_FILE"
  netplan apply >>"$LOG" 2>&1 || true
  return 1
}

# 0: aktiviert, 1: nicht aktiviert
dhcp_activate() {
  local other
  dhcp_net || { warn "Die Netzwerkkarte $(env_get SD_INTERFACE) hat keine IPv4-Adresse."; return 1; }
  while :; do
    printf '     %sSuche nach anderen DHCP-Servern …%s\n' "$D" "$R"
    if ! other=$(find_dhcp_servers); then
      warn "Die Suche nach anderen DHCP-Servern ist fehlgeschlagen, aktiviert wird nicht. Protokoll: $LOG"
      return 1
    fi
    if [ -z "$other" ]; then break; fi
    warn "Ein anderer DHCP-Server antwortet noch: $other"
    ask "Bitte abschalten oder vom Netz trennen, dann Eingabetaste (n = später aktivieren)" ""
    case "$ANSWER" in n | N | nein | Nein) return 1 ;; esac
  done
  if ((DYNAMIC == 1)); then
    printf '     Der Server hat seine Adresse %s selbst per DHCP bekommen. Als DHCP-Server braucht er sie fest.\n' "$IP"
    ask_yes "Adresse $IP jetzt fest einstellen?" j || return 1
    if ! fix_address; then
      warn "Die Adresse ließ sich nicht automatisch fest einstellen."
      printf '     Bitte in /etc/netplan für %s eine feste Adresse eintragen und "sudo netplan apply" ausführen.\n' "$IFACE"
      return 1
    fi
    line_ok "Feste Adresse eingestellt" "$IP"
  fi
  env_set SD_NETBOOT_MODE dhcp
  env_set SD_DHCP_PENDING ""
  if compose --progress plain up -d netboot >>"$LOG" 2>&1 && sleep 5 &&
    compose ps --status running --services | grep -x netboot >/dev/null; then
    line_ok "DHCP-Server aktiviert" "$(env_get SD_DHCP_FROM) bis $(env_get SD_DHCP_TO)"
    return 0
  fi
  # Zurück in den Proxy-Modus, damit der Netzwerkstart weiter funktioniert
  env_set SD_NETBOOT_MODE proxy
  env_set SD_DHCP_PENDING 1
  compose --progress plain up -d netboot >>"$LOG" 2>&1 || true
  warn "Der DHCP-Server ließ sich nicht starten, Protokoll: $LOG"
  return 1
}

dhcp_later_hint() {
  printf '\n'
  warn "DHCP ist eingerichtet, aber noch nicht aktiv."
  printf '     Später aktivieren, ohne Internet, direkt auf dem Server:\n\n'
  printf '         %ssudo %s%s\n\n' "$B" "$DHCP_CMD" "$R"
  printf '     In der WebUI gibt es dafür keinen Schalter. Bis dahin läuft SyncDeploy als PXE-Proxy\n'
  printf '     neben dem vorhandenen DHCP-Server.\n\n'
}

# Läuft der eingeschaltete DHCP-Server wirklich? Die .env sagt nur, was eingerichtet ist.
dhcp_status() {
  local bad=0 from to
  from=$(env_get SD_DHCP_FROM) to=$(env_get SD_DHCP_TO)
  if ! dhcp_net; then
    warn "Die Netzwerkkarte $(env_get SD_INTERFACE) hat keine IPv4-Adresse."
    bad=1
  elif [ "$(cat "/sys/class/net/$IFACE/carrier" 2>/dev/null)" != 1 ]; then
    warn "Die Netzwerkkarte $IFACE hat keine Verbindung (Kabel, Switch oder Karte prüfen)."
    bad=1
  fi
  if ! compose ps --status running --services 2>/dev/null | grep -x netboot >/dev/null; then
    warn "Der Dienst netboot läuft nicht, er wird neu gestartet."
    compose up -d netboot >/dev/null 2>&1 || true
    sleep 5
  fi
  if ! compose exec -T netboot grep -F "dhcp-range=$from,$to," /etc/dnsmasq.d/syncdeploy.conf >/dev/null 2>&1; then
    warn "Der Dienst netboot arbeitet nicht als DHCP-Server."
    bad=1
  elif ! ss -H -lun 2>/dev/null | awk '$4 ~ /:67$/ {f = 1} END {exit !f}'; then
    warn "Auf Port 67/udp antwortet niemand."
    bad=1
  fi
  if command -v ufw >/dev/null && ufw status | grep '^Status: active' >/dev/null && ! ufw status | grep '^67/udp .*ALLOW' >/dev/null; then
    warn "Die Firewall gibt Port 67/udp nicht frei: sudo ufw allow 67/udp"
    bad=1
  fi
  if ((bad == 0)); then
    line_ok "Der DHCP-Server läuft" "$from bis $to, Server $IP"
    return 0
  fi
  printf '\n  Letzte Meldungen von netboot:\n'
  compose logs --no-log-prefix --tail 20 netboot 2>&1 | sed 's/^/    │ /' || true
  printf '\n'
  return 1
}

# Einstieg des Befehls syncdeploy-dhcp
dhcp_command() {
  [ "$(id -u)" = 0 ] || { echo "Bitte mit sudo ausführen: sudo $DHCP_CMD" >&2; exit 1; }
  setup_ui
  [ -f "$DIR/.env" ] || die "Unter $DIR ist kein SyncDeploy installiert."
  if [ "$(env_get SD_NETBOOT_MODE)" = dhcp ]; then dhcp_status || exit 1; return 0; fi
  [ "$(env_get SD_DHCP_PENDING)" = 1 ] || die "Es ist kein DHCP-Server eingerichtet." "Dazu den Installer mit --mode dhcp ausführen."
  ((HAVE_TTY == 1)) || die "Bitte in einem Terminal ausführen."
  headline "DHCP-Server $(env_get SD_DHCP_FROM) bis $(env_get SD_DHCP_TO)"
  if ask_yes "DHCP jetzt aktivieren?" n && dhcp_activate; then printf '\n'; return 0; fi
  dhcp_later_hint
}

install_dhcp_command() {
  {
    printf '#!/usr/bin/env bash\n# Vom SyncDeploy-Installer erzeugt: aktiviert den eingerichteten DHCP-Server.\n'
    printf 'set -euo pipefail\nexport LC_ALL=C.UTF-8\n'
    declare -p DIR LOG DHCP_CMD NETPLAN_FILE
    declare -f setup_ui repeat pad headline line_ok warn die env_set env_get compose ask ask_yes find_dhcp_servers \
      dhcp_net fix_address dhcp_activate dhcp_later_hint dhcp_status dhcp_command
    printf 'dhcp_command\n'
  } >"$DHCP_CMD"
  chmod 755 "$DHCP_CMD"
}

# Frage am Ende der Installation; ab hier wird kein Internet mehr gebraucht
dhcp_finish() {
  local other
  if ((ASSUME_YES == 0 && HAVE_TTY == 1)); then
    headline "Die Installation braucht kein Internet mehr."
    printf '     Vor dem Aktivieren den anderen DHCP-Server abschalten oder vom Netz trennen.\n'
    if ask_yes "DHCP jetzt aktivieren?" n && dhcp_activate; then printf '\n'; return 0; fi
  elif dhcp_net && ((DYNAMIC == 0)) && other=$(find_dhcp_servers) && [ -z "$other" ] && dhcp_activate; then
    # ohne Rückfragen nur, wenn nichts dagegen spricht
    return 0
  fi
  dhcp_later_hint
}

# ---------- Release ----------
# Bestimmt vorab die Version, damit alle Dateien sicher aus demselben Release stammen
find_release() {
  local url
  if [ -n "$SOURCE" ]; then
    SOURCE=$(cd "$SOURCE" 2>/dev/null && pwd) || die "Der Ordner mit den Release-Dateien wurde nicht gefunden."
    RELEASE=$(tar -xzOf "$SOURCE/syncdeploy.tar.gz" ./VERSION 2>/dev/null) || die "In $SOURCE fehlt ein gültiges syncdeploy.tar.gz."
  elif [ -z "$RELEASE" ]; then
    url=$(curl -fsSI --retry 3 --connect-timeout 15 -o /dev/null -w '%{redirect_url}' "$RELEASES/latest" 2>>"$LOG") ||
      die "GitHub ist nicht erreichbar." "Bitte Internetzugang, DNS und Firewall des Servers prüfen."
    case "$url" in */releases/tag/*) RELEASE=${url##*/} ;; *) die "Es wurde kein veröffentlichtes Release gefunden." ;; esac
  fi
  [[ "$RELEASE" =~ ^[A-Za-z0-9._-]+$ ]] || die "Ungültige Versionsangabe: $RELEASE"
}

# ---------- Installationsschritte ----------
apt_run() {
  DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a \
    apt-get -y -o DPkg::Lock::Timeout=900 -o Dpkg::Options::=--force-confold "$@"
}

do_packages() {
  apt_run update
  apt_run install --no-install-recommends ca-certificates curl tar iproute2
}

docker_ready() { docker compose version && docker buildx version && docker info; } >/dev/null 2>&1

do_docker() {
  if docker_ready; then
    echo "Docker ist vorhanden: $(docker --version)"
  elif dpkg-query -W -f='${Status}' docker.io 2>/dev/null | grep 'ok installed' >/dev/null; then
    # Docker aus den Ubuntu-Quellen nicht austauschen, nur die fehlenden Erweiterungen ergänzen
    apt_run install docker-compose-v2 docker-buildx
  else
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL --retry 3 https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
    chmod a+r /etc/apt/keyrings/docker.asc
    printf 'Types: deb\nURIs: https://download.docker.com/linux/ubuntu\nSuites: %s\nComponents: stable\nArchitectures: amd64\nSigned-By: /etc/apt/keyrings/docker.asc\n' \
      "$CODENAME" >/etc/apt/sources.list.d/docker.sources
    rm -f /etc/apt/sources.list.d/docker.list
    apt_run update
    apt_run install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  fi
  if systemctl cat docker.service >/dev/null 2>&1; then systemctl enable --now docker; fi
  local i
  for ((i = 0; i < 30; i++)); do
    if docker_ready; then docker version; return 0; fi
    sleep 2
  done
  echo "Docker antwortet nicht."
  docker info
  return 1
}

# fetch DATEI: aus dem Release laden (oder aus --source), Prüfsumme kontrollieren
fetch() {
  local url="$RELEASES/download/$RELEASE/$1"
  if [ -n "$SOURCE" ]; then
    ln -sf "$SOURCE/$1" "$WORK/$1"
  else
    curl -fsSLI --retry 3 --connect-timeout 15 "$url" | tr -d '\r' | awk 'tolower($1) == "content-length:" {n = $2} END {print n + 0}' >"$WORK/total"
    echo "$WORK/$1" >"$WORK/current"
    curl -fsSL --retry 5 --retry-all-errors --connect-timeout 15 -o "$WORK/$1" "$url"
    rm -f "$WORK/current"
  fi
  if [ "$1" != SHA256SUMS ]; then
    grep -E "^[0-9a-f]{64} +$1\$" "$WORK/SHA256SUMS" >"$WORK/sum"
    (cd "$WORK" && sha256sum -c sum)
  fi
}
# Welche Images ein Release braucht, steht in seiner docker-compose.yml (ältere Releases haben weniger Dienste)
release_components() {
  tar -xzOf "$WORK/syncdeploy.tar.gz" ./docker-compose.yml | sed -n 's|^ *image: syncdeploy/\([a-z-]*\):.*|\1|p'
}
images_present() {
  local c list
  list=$(release_components)
  [ -n "$list" ] || return 1
  for c in $list; do docker image inspect "syncdeploy/$c:$RELEASE" >/dev/null 2>&1 || return 1; done
}
do_download() {
  fetch SHA256SUMS
  fetch syncdeploy.tar.gz
  if images_present; then echo "Images $RELEASE sind schon vorhanden"; return 0; fi
  fetch syncdeploy-images.tar.gz
}
do_load_images() {
  if images_present; then return 0; fi
  docker load -i "$WORK/syncdeploy-images.tar.gz"
  rm -f "$WORK/syncdeploy-images.tar.gz"
  images_present
}
# Nach erfolgreicher Prüfung: Images früherer Versionen entfernen (nur syncdeploy/*)
do_tidy() {
  docker image ls --format '{{.Repository}}:{{.Tag}}' | { grep '^syncdeploy/' || true; } | while read -r i; do
    if [ "${i##*:}" != "$RELEASE" ]; then docker image rm "$i" || true; fi
  done
}

do_program() {
  local new="$DIR.new"
  rm -rf "$new"
  mkdir -p "$new"
  tar -xzf "$WORK/syncdeploy.tar.gz" -C "$new" --no-same-owner
  [ "$(cat "$new/VERSION")" = "$RELEASE" ] || { echo "Version im Paket passt nicht zu $RELEASE"; return 1; }

  if [ -d "$DIR" ]; then
    if [ -f "$DIR/.env" ]; then cp -p "$DIR/.env" "$new/.env"; fi
    # Handinstallation mit Import-Ordner im Projektverzeichnis: ISO/WIM-Dateien mitnehmen
    if [ -d "$DIR/import" ] && [ -n "$(ls "$DIR/import")" ]; then rm -rf "$new/import"; mv "$DIR/import" "$new/import"; fi
    rm -rf "$DIR.old"
    mv "$DIR" "$DIR.old"
  fi
  mv "$new" "$DIR"
  rm -rf "$DIR.old"
  install -m 0755 "$DIR/sd-exec" /usr/local/bin/sd-exec
}

# 16 Zeichen in Vierergruppen ohne verwechselbare Zeichen (gut abtippbar, etwa 91 Bit)
new_password() {
  local s=""
  while ((${#s} < 16)) || ! [[ $s =~ [0-9] && $s =~ [a-z] && $s =~ [A-Z] ]]; do
    s=$(head -c 512 /dev/urandom | tr -dc 'A-HJ-NP-Za-km-z2-9')
    s=${s:0:16}
  done
  printf '%s-%s-%s-%s' "${s:0:4}" "${s:4:4}" "${s:8:4}" "${s:12:4}"
}

do_config() {
  install -d -m 0755 "$IMPORT_DIR"
  if [ -f "$DIR/.env" ]; then
    chmod 600 "$DIR/.env"
    if ((RECONF == 1)); then
      env_set SD_NETBOOT_MODE "$(env_mode)"
      env_set SD_DHCP_PENDING "$( ((DHCP_PENDING == 1)) && echo 1 || true)"
      env_set SD_PROXY_SUBNET "$NET"
      env_set SD_INTERFACE "$IFACE"
      if [ "$NETBOOT_MODE" = dhcp ]; then
        env_set SD_DHCP_FROM "$DHCP_FROM"
        env_set SD_DHCP_TO "$DHCP_TO"
        env_set SD_DHCP_NETMASK "$NETMASK"
        env_set SD_DHCP_ROUTER "$DHCP_ROUTER"
        env_set SD_DHCP_DNS "$DHCP_DNS"
      fi
      echo "Netzwerkstart umgestellt auf $NETBOOT_MODE"
    else
      echo ".env bleibt unverändert"
    fi
  else
    local url="http://$IP"
    if [ "$HTTP_PORT" != 80 ]; then url+=":$HTTP_PORT"; fi
    umask 077
    cat >"$DIR/.env.tmp" <<EOF
# Erzeugt vom SyncDeploy-Installer am $(date '+%F %T'). Bedeutung der Werte: .env.example
# Nach einer Änderung:  cd $DIR && docker compose up -d
SD_PUBLIC_URL=$url
SD_HTTP_PORT=$HTTP_PORT

# Gilt nur beim allerersten Start; danach zählt das Passwort in der WebUI.
SD_ADMIN_USER=admin
SD_ADMIN_PASSWORD=$(new_password)

SD_NETBOOT_MODE=$(env_mode)
# 1: DHCP-Server eingerichtet, aber noch nicht aktiv; aktivieren mit sudo $DHCP_CMD
SD_DHCP_PENDING=$( ((DHCP_PENDING == 1)) && echo 1 || true)
SD_PROXY_SUBNET=$NET
SD_INTERFACE=$IFACE
# nur im Modus dhcp wirksam
SD_DHCP_FROM=$DHCP_FROM
SD_DHCP_TO=$DHCP_TO
SD_DHCP_NETMASK=$NETMASK
SD_DHCP_ROUTER=$DHCP_ROUTER
SD_DHCP_DNS=$DHCP_DNS
SD_DHCP_LEASE=12h
SD_BOOTFILE=snponly.efi
SD_KERNEL_EXTRA_ARGS=

SD_IMPORT_DIR=$IMPORT_DIR
SD_SEED_UPLOAD_MBIT=0
SD_SEED_PORT=$SEED_PORT
SD_TORRENT_WEBSEED=false
SD_UPDATE_CACHE_PORT=$UPDATE_PORT
EOF
    mv "$DIR/.env.tmp" "$DIR/.env"
    echo ".env angelegt"
  fi
  set_https_port
  if [ "$NETBOOT_MODE" = dhcp ] || ((DHCP_PENDING == 1)); then install_dhcp_command; fi
}
# Solange der eigene DHCP-Server noch nicht aktiv ist, läuft netboot als PXE-Proxy
env_mode() { if ((DHCP_PENDING == 1)); then echo proxy; else echo "$NETBOOT_MODE"; fi; }

# Port für den HTTPS-Eingang: der eingestellte bzw. 443, sonst ein freier Ausweichport. Läuft der Eingang schon,
# bleibt sein Port, obwohl er "belegt" ist.
set_https_port() {
  local p want
  grep '^  gateway:' "$DIR/docker-compose.yml" >/dev/null || return 0
  want=$(env_get SD_HTTPS_PORT)
  want=${want:-443}
  if [ -z "$(docker ps -q --filter label=com.docker.compose.project=syncdeploy --filter label=com.docker.compose.service=gateway)" ]; then
    for p in "$want" 8443 9443 10443; do
      if [ "$p" != "$HTTP_PORT" ] && ! port_busy tcp "$p" alle; then break; fi
    done
    if [ "$p" != "$want" ]; then echo "Port $want/tcp ist belegt, HTTPS läuft auf Port $p"; fi
    want=$p
  fi
  env_set SD_HTTPS_PORT "$want"
}
https_url() {
  local url port
  url=$(env_get SD_PUBLIC_URL)
  url=${url#http://}
  url=${url%%/*}
  port=$(env_get SD_HTTPS_PORT)
  if [ "${port:-443}" = 443 ]; then port=; else port=":$port"; fi
  printf 'https://%s%s' "${url%%:*}" "$port"
}
ufw_active() { command -v ufw >/dev/null && ufw status | grep '^Status: active' >/dev/null; }
do_firewall() {
  ufw allow "$HTTP_PORT/tcp" comment 'SyncDeploy WebUI'
  if [ -n "$(env_get SD_HTTPS_PORT)" ]; then ufw allow "$(env_get SD_HTTPS_PORT)/tcp" comment 'SyncDeploy WebUI HTTPS'; fi
  ufw allow 69/udp comment 'SyncDeploy TFTP'
  if [ "$NETBOOT_MODE" != tftp ]; then
    ufw allow 67/udp comment 'SyncDeploy DHCP'
    ufw allow 4011/udp comment 'SyncDeploy proxyDHCP'
  fi
  ufw allow "$SEED_PORT/tcp" comment 'SyncDeploy Image-Verteilung'
  ufw allow "$UPDATE_PORT/tcp" comment 'SyncDeploy Windows Updates'
}

compose() { docker compose --project-directory "$DIR" -f "$DIR/docker-compose.yml" "$@"; }
do_start() { compose --progress plain up -d --remove-orphans; }

do_verify() {
  local i s health="" base="http://127.0.0.1:$HTTP_PORT"
  for ((i = 0; i < 60; i++)); do
    health=$(curl -fsS --max-time 5 "$base/api/health" 2>/dev/null || true)
    if [ -n "$health" ]; then break; fi
    sleep 2
  done
  echo "Server: ${health:-keine Antwort}"
  [ -n "$health" ] || { compose ps -a; compose logs --tail 40 api; return 1; }
  # Ein Dienst, der gleich wieder abstürzt, steht kurz auf "running": erst nach einer Pause prüfen
  sleep 5
  local services="api updatecache netboot seeder waker"
  if compose config --services | grep -x gateway >/dev/null; then services+=" gateway"; fi
  for s in $services; do
    if ! compose ps --status running --services | grep -x "$s" >/dev/null; then
      echo "Dienst $s läuft nicht:"
      compose logs --tail 40 "$s"
      return 1
    fi
  done
  for s in vmlinuz initramfs.img ui.squashfs sd-agent.exe ipxe.efi; do
    curl -fsSI --max-time 10 "$base/bootfiles/$s" >/dev/null || { echo "Startdatei $s fehlt"; return 1; }
  done
}

json_escape() { local s=${1//\\/\\\\}; printf '%s' "${s//\"/\\\"}"; }
# Gilt das Passwort aus der .env wirklich? (Nach einer Änderung in der WebUI nicht mehr.)
login_works() {
  local code
  code=$(printf '{"username":"%s","password":"%s"}' "$(json_escape "$1")" "$(json_escape "$2")" |
    curl -sS -o /dev/null -w '%{http_code}' --max-time 15 -H 'Content-Type: application/json' --data-binary @- \
      "http://127.0.0.1:$HTTP_PORT/api/auth/login" 2>>"$LOG" || true)
  [ "$code" = 200 ]
}

# ---------- Abschluss ----------
dhcp_text() {
  if ((DHCP_PENDING == 1)); then
    if [ -z "$DHCP_FROM" ]; then DHCP_FROM=$(env_get SD_DHCP_FROM) DHCP_TO=$(env_get SD_DHCP_TO); fi
    if [ "$(env_get_safe SD_NETBOOT_MODE)" != dhcp ]; then echo "eigener Server, $DHCP_FROM bis $DHCP_TO, noch nicht aktiv"; return 0; fi
  fi
  case "$NETBOOT_MODE" in
  proxy) echo "vorhandener Server, SyncDeploy als PXE-Proxy" ;;
  tftp) echo "vorhandener Server mit Optionen 66/67" ;;
  dhcp)
    if [ -z "$DHCP_FROM" ]; then DHCP_FROM=$(env_get SD_DHCP_FROM) DHCP_TO=$(env_get SD_DHCP_TO); fi
    echo "eigener Server, $DHCP_FROM bis $DHCP_TO"
    ;;
  esac
}
env_get_safe() { [ -f "$DIR/.env" ] && env_get "$1" || true; }
box_line() { # Beschriftung, Wert, Farbe des Werts
  printf '  %s│%s  %s%s%s%s%s%s%s│%s\n' "$ACC" "$R" "$D" "$(pad "$1" 14)" "$R" "${3:-}" "$(pad "$2" $((BOX - 16)))" "$R" "$ACC" "$R"
}
summary() {
  local url user pw n
  url=$(env_get SD_PUBLIC_URL) user=$(env_get SD_ADMIN_USER) pw=$(env_get SD_ADMIN_PASSWORD)
  if ! login_works "$user" "$pw"; then pw="unverändert (in der WebUI gesetzt)"; fi
  BOX=58
  n=$((${#url} + 18)); if ((n > BOX)); then BOX=$n; fi
  n=$((${#pw} + 18)); if ((n > BOX)); then BOX=$n; fi
  if ((UPDATE == 1)); then headline "SyncDeploy ist aktualisiert."; else headline "SyncDeploy ist fertig eingerichtet."; fi
  printf '\n  %s┌%s┐%s\n' "$ACC" "$(repeat ─ "$BOX")" "$R"
  box_line "" ""
  box_line "WebUI" "$url" "$B"
  if grep '^  gateway:' "$DIR/docker-compose.yml" >/dev/null; then box_line "mit HTTPS" "$(https_url)" "$B"; fi
  box_line "Benutzer" "$user" "$B"
  box_line "Passwort" "$pw" "$B"
  box_line "" ""
  printf '  %s└%s┘%s\n\n' "$ACC" "$(repeat ─ "$BOX")" "$R"
  fact "Gespeichert" "$DIR/.env (nur für root lesbar)"
  fact "ISO-Ablage" "$(env_get SD_IMPORT_DIR)"
  fact "DHCP" "$(dhcp_text)"
  fact "Version" "$(cat "$DIR/VERSION")"
  fact "Protokoll" "$LOG"
  if [ "$(env_get SD_NETBOOT_MODE)" = tftp ]; then
    NOTES+=("Am DHCP-Server setzen: Option 66 = $IP, Option 67 = snponly.efi")
  fi
  if ((DYNAMIC == 1)); then
    NOTES+=("Die Adresse $IP kommt per DHCP. Bitte fest vergeben oder reservieren,")
    NOTES+=(" sonst finden die Rechner den Server nach einem Wechsel nicht mehr.")
  fi
  if ((${#NOTES[@]} > 0)); then
    printf '\n'
    for n in "${NOTES[@]}"; do
      # führendes Leerzeichen: Fortsetzung des vorigen Hinweises
      if [ "${n# }" != "$n" ]; then printf '     %s%s%s\n' "$WARNC" "$n" "$R"; else warn "$n"; fi
    done
  fi
  printf '\n'
}

main() {
  while (($# > 0)); do
    case "$1" in
    --interface | --port | --mode | --version | --source | --dhcp-range | --dhcp-router | --dhcp-dns)
      (($# > 1)) || { echo "Zu $1 fehlt der Wert." >&2; exit 2; }
      case "$1" in
      --interface) IFACE=$2 ;; --port) HTTP_PORT=$2 ;; --mode) NETBOOT_MODE=$2 ;; --version) RELEASE=$2 ;; --source) SOURCE=$2 ;;
      --dhcp-range) DHCP_RANGE=$2 ;; --dhcp-router) DHCP_ROUTER=$2 ;; --dhcp-dns) DHCP_DNS=$2 ;;
      esac
      shift 2
      ;;
    --yes | -y) ASSUME_YES=1; shift ;;
    --help | -h) usage; exit 0 ;;
    *) echo "Unbekannte Option: $1 (Hilfe mit --help)" >&2; exit 2 ;;
    esac
  done

  setup_ui
  banner
  check_system
  (umask 077; : >>"$LOG")
  chmod 600 "$LOG"
  exec 9>/run/syncdeploy-install.lock
  flock -n 9 || die "Der Installer läuft bereits in einer anderen Sitzung."
  WORK=$(mktemp -d)
  trap cleanup EXIT
  trap interrupted INT TERM

  if ((UPDATE == 1)); then
    # Werte der bestehenden Installation gelten weiter
    local url ask_saved
    if [ -n "$NETBOOT_MODE" ]; then RECONF=1; else NETBOOT_MODE=$(env_get SD_NETBOOT_MODE); fi
    if ((RECONF == 0)) || [ -z "$IFACE" ]; then IFACE=$(env_get SD_INTERFACE); fi
    HTTP_PORT=$(env_get SD_HTTP_PORT)
    HTTP_PORT=${HTTP_PORT:-80} NETBOOT_MODE=${NETBOOT_MODE:-proxy}
    url=$(env_get SD_PUBLIC_URL)
    ask_saved=$ASSUME_YES ASSUME_YES=1
    select_network
    ASSUME_YES=$ask_saved
    if ((RECONF == 1)); then
      select_mode
      # ein schon aktiver DHCP-Server bleibt aktiv
      if [ "$NETBOOT_MODE" = dhcp ] && [ "$(env_get SD_NETBOOT_MODE)" != dhcp ]; then DHCP_PENDING=1; fi
    elif [ "$(env_get SD_DHCP_PENDING)" = 1 ]; then
      NETBOOT_MODE=dhcp DHCP_PENDING=1
    fi
    if [ "${url#http://"$IP"}" = "$url" ]; then NOTES+=("Die Server-Adresse $IP passt nicht zu SD_PUBLIC_URL=$url in $DIR/.env."); fi
  else
    select_network
    select_mode
    if [ "$NETBOOT_MODE" = dhcp ]; then DHCP_PENDING=1; fi
    check_ports
  fi

  printf '\n'
  fact "Server" "$(hostname) · $OS_NAME"
  fact "Netzwerk" "$IFACE · $IP"
  fact "DHCP" "$(dhcp_text)"
  if ((UPDATE == 1)); then fact "Vorgang" "Aktualisierung von $DIR"; else fact "Ziel" "$DIR"; fi
  find_release
  fact "Version" "$RELEASE"

  headline "Vorbereitung"
  step "Systempakete installieren" do_packages
  step "Docker einrichten" do_docker
  step "SyncDeploy herunterladen" do_download

  headline "Einrichtung"
  step "Docker-Images einrichten" do_load_images
  step "Programmdateien ablegen" do_program
  step "Konfiguration und Zugangsdaten" do_config
  if ufw_active; then step "Firewall-Regeln ergänzen" do_firewall; fi

  headline "Inbetriebnahme"
  step "Dienste starten" do_start
  step "Funktion prüfen" do_verify
  step "Aufräumen" do_tidy
  summary
  if ((DHCP_PENDING == 1)); then dhcp_finish; fi
}

main "$@"
