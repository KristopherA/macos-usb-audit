#!/bin/bash
# macos-usb-audit.sh - collect evidence of removable media and USB device use on one macOS 13+ Mac.
# Read-only on the target, no network, metadata only. Run as root.
# Writes one plain-text report, the raw exports, and SHA-256 hashes.
# Usage: sudo ./macos-usb-audit.sh --output-dir DIR [--config FILE] [options]
set -u
set -o pipefail

VERSION="0.1.0"
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd -P)
SCRIPT_PATH="$SCRIPT_DIR/$(basename "$0")"
START_EPOCH=$(date -u +%s)
# Test hook only: the fixture test points this at a stub folder on Linux.
VOLUMES_DIR=/Volumes

if date -u -d @0 +%s >/dev/null 2>&1; then DATE_GNU=yes; else DATE_GNU=no; fi

die() { echo "macos-usb-audit: error: $*" >&2; exit 2; }

usage() {
  cat <<'EOF'
Usage: sudo ./macos-usb-audit.sh --output-dir DIR [--config FILE] [options]

  --config FILE            config file (key=value lines)
  --output-dir DIR         where to write the output (not in a home folder)
  --case-id ID             case ID (default CASE-UNSET)
  --examiner NAME          examiner name
  --auth-ref REF           authorization reference
  --date-from YYYY-MM-DD   default: 30 days including today
  --date-to YYYY-MM-DD     default: today
  --timezone ZONE          IANA name (default: the timezone of the Mac)
  --version                print the version
  --help                   print this help
EOF
}

sha256_file() {
  if command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1" | awk '{print $1}'
  else sha256sum "$1" | awk '{print $1}'; fi
}

clean_field() {
  printf '%s' "$1" | LC_ALL=C tr '\t\r\n' '   ' | LC_ALL=C tr -c '\40-\176' '?' | cut -c 1-80
}

valid_timezone() {
  case "$1" in ""|*..*|/*) return 1 ;; esac
  [ -f "/usr/share/zoneinfo/$1" ]
}

system_timezone() {
  local link=""
  if [ -L /etc/localtime ]; then link=$(readlink /etc/localtime); link=${link#*zoneinfo/}; fi
  if [ -n "$link" ] && valid_timezone "$link"; then echo "$link"; else echo UTC; fi
}

epoch_to_utc() {
  if [ "$DATE_GNU" = yes ]; then date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; else date -u -r "$1" +%Y-%m-%dT%H:%M:%SZ; fi
}
# epoch_fmt TZ EPOCH FORMAT
epoch_fmt() {
  if [ "$DATE_GNU" = yes ]; then TZ="$1" date -d "@$2" "$3"; else TZ="$1" date -r "$2" "$3"; fi
}
epoch_to_local() { epoch_fmt "$1" "$2" '+%Y-%m-%d %H:%M:%S %z'; }
# local_to_epoch TZ "YYYY-MM-DD HH:MM:SS"
local_to_epoch() {
  if [ "$DATE_GNU" = yes ]; then TZ="$1" date -d "$2" +%s
  else TZ="$1" date -j -f '%Y-%m-%d %H:%M:%S' "$2" +%s; fi
}
offset_to_epoch() {
  local base secs
  base=$(local_to_epoch UTC "$1") || return 1
  secs=$(( 10#${2:1:2} * 3600 + 10#${2:3:2} * 60 ))
  if [ "${2:0:1}" = "+" ]; then echo $(( base - secs )); else echo $(( base + secs )); fi
}
# parse_ts_epoch TZ "YYYY-MM-DD HH:MM:SS[.frac][+-HHMM|Z]"
parse_ts_epoch() {
  local ts="$2" base off=""
  ts=${ts/T/ }
  [[ "$ts" =~ ^([0-9]{4}-[0-9]{2}-[0-9]{2}\ [0-9]{2}:[0-9]{2}:[0-9]{2})(\.[0-9]+)?\ ?(([+-][0-9]{2}):?([0-9]{2})|Z)?$ ]] || return 1
  base="${BASH_REMATCH[1]}"
  if [ "${BASH_REMATCH[3]}" = Z ]; then off="+0000"
  elif [ -n "${BASH_REMATCH[3]}" ]; then off="${BASH_REMATCH[4]}${BASH_REMATCH[5]}"; fi
  if [ -n "$off" ]; then offset_to_epoch "$base" "$off"; else local_to_epoch "$1" "$base"; fi
}
valid_date() {
  [[ "$1" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || return 1
  local e
  e=$(local_to_epoch UTC "$1 12:00:00" 2>/dev/null) || return 1
  [ "$(epoch_fmt UTC "$e" +%Y-%m-%d)" = "$1" ]
}

# ---------- config and command line ----------
CASE_ID="" EXAMINER="" AUTH_REF="" OUTPUT_DIR="" TIMEZONE=""
DATE_FROM="" DATE_TO="" CONFIG_FILE=""

CMDLINE="macos-usb-audit.sh"
for a in "$@"; do CMDLINE="$CMDLINE $(printf '%s' "$a" | sed 's/[^A-Za-z0-9_.\/:@,=+-]/?/g')"; done

set_key() {
  case "$1" in
    CASE_ID|EXAMINER|AUTH_REF|OUTPUT_DIR|TIMEZONE|DATE_FROM|DATE_TO)
      printf -v "$1" '%s' "$2" ;;
    *) return 1 ;;
  esac
}
read_config() {
  local line key val n=0
  [ -f "$1" ] || die "config file not found: $1"
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    line=${line%$'\r'}
    case "$line" in ''|\#*) continue ;; esac
    case "$line" in *=*) ;; *) die "config line $n: not key=value" ;; esac
    key=$(printf '%s' "${line%%=*}" | tr -d ' ')
    val=${line#*=}
    val="${val#"${val%%[![:space:]]*}"}"
    val="${val%"${val##*[![:space:]]}"}"
    set_key "$key" "$val" || die "config line $n: unknown key $key"
  done < "$1"
}

CLI=()
while [ $# -gt 0 ]; do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --version) echo "macos-usb-audit $VERSION"; exit 0 ;;
    --config) [ $# -ge 2 ] || die "--config needs a value"; CONFIG_FILE="$2"; shift 2 ;;
    --*)
      [ $# -ge 2 ] || die "$1 needs a value"
      k=${1#--}; k=$(printf '%s' "$k" | tr 'a-z-' 'A-Z_')
      CLI+=("$k" "$2"); shift 2 ;;
    *) die "unexpected argument: $1" ;;
  esac
done
[ -z "$CONFIG_FILE" ] || read_config "$CONFIG_FILE"
i=0
while [ "$i" -lt "${#CLI[@]}" ]; do
  set_key "${CLI[$i]}" "${CLI[$((i + 1))]}" || die "unknown option for ${CLI[$i]}"
  i=$((i + 2))
done

# ---------- root check ----------
if [ "$(id -u)" != 0 ]; then
  echo "macos-usb-audit: error: this script must run as root (use sudo)." >&2
  exit 1
fi

# ---------- validation ----------
[ -n "$OUTPUT_DIR" ] || die "OUTPUT_DIR is required (--output-dir)"
TZ_SOURCE="configured"
if [ -z "$TIMEZONE" ]; then TIMEZONE=$(system_timezone); TZ_SOURCE="target Mac"; fi
valid_timezone "$TIMEZONE" || die "TIMEZONE is not a known IANA name: $TIMEZONE"
[ -z "$DATE_FROM" ] || valid_date "$DATE_FROM" || die "DATE_FROM must be YYYY-MM-DD: $DATE_FROM"
[ -z "$DATE_TO" ] || valid_date "$DATE_TO" || die "DATE_TO must be YYYY-MM-DD: $DATE_TO"
[ -n "$CASE_ID" ] || CASE_ID="CASE-UNSET"
[[ "$CASE_ID" =~ ^[A-Za-z0-9._-]+$ ]] || die "CASE_ID may only contain letters, digits, dot, underscore and dash"

# ---------- output path check ----------
# Resolve the nearest existing parent physically and append the missing parts.
resolve_missing() {
  local p="$1" tail="" base
  case "$p" in /*) ;; *) p="$PWD/$p" ;; esac
  while [ ! -d "$p" ]; do
    base=$(basename "$p")
    case "$base" in ..) die "OUTPUT_DIR must not contain ..: $1" ;; esac
    tail="/$base$tail"
    p=$(dirname "$p")
  done
  printf '%s%s\n' "$(cd "$p" && pwd -P)" "$tail" | sed 's#//#/#g'
}
case "$OUTPUT_DIR" in
  "~"*) die "OUTPUT_DIR must not start with ~; give the full path" ;;
esac
OUTPUT_ABS=$(resolve_missing "$OUTPUT_DIR") || die "cannot resolve OUTPUT_DIR"
# Refuse /Users and everything under it (including /Users/Shared), and /var/root
# (/private/var/root). The comparison ignores case, because APFS is usually
# case-insensitive and a part of the path that does not exist yet keeps the case
# the caller typed.
refuse_home() { die "OUTPUT_DIR is in a home folder ($1); use external media or another path"; }
lower() { printf '%s' "$1" | LC_ALL=C tr '[:upper:]' '[:lower:]'; }
under() { case "$(lower "$1")/" in "$(lower "$2")"|"$(lower "$2")"/*) return 0 ;; esac; return 1; }
under "$OUTPUT_ABS" /Users && refuse_home "$OUTPUT_ABS"
under "$OUTPUT_ABS" /var/root && refuse_home "$OUTPUT_ABS"
under "$OUTPUT_ABS" /private/var/root && refuse_home "$OUTPUT_ABS"
if [ -e "$OUTPUT_DIR" ] && [ ! -d "$OUTPUT_DIR" ]; then die "OUTPUT_DIR is not a directory: $OUTPUT_DIR"; fi
mkdir -p "$OUTPUT_DIR" || die "cannot create OUTPUT_DIR: $OUTPUT_DIR"
[ -w "$OUTPUT_DIR" ] || die "OUTPUT_DIR is not writable: $OUTPUT_DIR"

# ---------- date range: default last 30 days ----------
TODAY=$(epoch_fmt "$TIMEZONE" "$START_EPOCH" +%Y-%m-%d)
RANGE_NOTE=""
if [ -z "$DATE_FROM" ] && [ -z "$DATE_TO" ]; then
  DATE_TO="$TODAY"
  DATE_FROM=$(epoch_fmt "$TIMEZONE" $(( START_EPOCH - 29 * 86400 )) +%Y-%m-%d)
  RANGE_NOTE=" (default, last 30 days)"
elif [ -z "$DATE_FROM" ]; then
  DATE_FROM=$(epoch_fmt "$TIMEZONE" $(( $(local_to_epoch "$TIMEZONE" "$DATE_TO 12:00:00") - 29 * 86400 )) +%Y-%m-%d)
elif [ -z "$DATE_TO" ]; then
  DATE_TO="$TODAY"
fi
RANGE_FROM_EPOCH=$(local_to_epoch "$TIMEZONE" "$DATE_FROM 00:00:00")
RANGE_TO_EPOCH=$(local_to_epoch "$TIMEZONE" "$DATE_TO 23:59:59")
[ "$RANGE_FROM_EPOCH" -le "$RANGE_TO_EPOCH" ] || die "DATE_FROM is after DATE_TO"

# ---------- host facts ----------
HOST_NAME=$(hostname 2>/dev/null || echo unknown)
HOST_SAFE=$(printf '%s' "$HOST_NAME" | sed 's/[^A-Za-z0-9._-]/_/g')
MACOS_VERSION=$(sw_vers -productVersion 2>/dev/null || echo unknown)
MACOS_BUILD=$(sw_vers -buildVersion 2>/dev/null || echo unknown)
MACOS_MAJOR=${MACOS_VERSION%%.*}
if [[ "$MACOS_MAJOR" =~ ^[0-9]+$ ]] && [ "$MACOS_MAJOR" -lt 13 ]; then
  die "macOS 13 or later is required; this Mac reports $MACOS_VERSION"
fi
SERIAL=$(ioreg -rd1 -c IOPlatformExpertDevice 2>/dev/null | awk -F'"' '/IOPlatformSerialNumber/ {print $4}')
[ -n "$SERIAL" ] || SERIAL=unknown
RUN_BY=$(id -un 2>/dev/null || echo unknown)
[ -z "${SUDO_USER:-}" ] || RUN_BY="$RUN_BY (sudo by $SUDO_USER)"
SCRIPT_SHA=$(sha256_file "$SCRIPT_PATH")

RUN_DIR="$OUTPUT_ABS/${CASE_ID}_${HOST_SAFE}_$(epoch_fmt UTC "$START_EPOCH" +%Y%m%dT%H%M%SZ)"
[ ! -e "$RUN_DIR" ] || die "output folder already exists: $RUN_DIR"
umask 077
mkdir -p "$RUN_DIR/raw" "$RUN_DIR/work" || die "cannot create $RUN_DIR"
EVENTS="$RUN_DIR/work/events.tsv"
UNREAD="$RUN_DIR/work/unread.txt"
: > "$EVENTS"; : > "$UNREAD"

mark_unread() { printf '  %-16s %s\n' "$1" "$(clean_field "$2")" >> "$UNREAD"; }

# emit EPOCH SOURCE DEVICE_OR_VOLUME EVENT [filter]
# With "filter", the event is kept only if it is in the date range.
emit() {
  if [ "${5:-}" = filter ]; then
    [ "$1" -ge "$RANGE_FROM_EPOCH" ] && [ "$1" -le "$RANGE_TO_EPOCH" ] || return 0
  fi
  printf '%s\t%s\t%s\t%s\t%s\n' "$(epoch_to_utc "$1")" "$(epoch_to_local "$TIMEZONE" "$1")" \
    "$2" "$(clean_field "$3")" "$(clean_field "$4")" >> "$EVENTS"
}

# redact secrets in a raw export, in place (metadata only, no secrets).
# POSIX sed only: case-insensitive matching is spelled out ([Pp][Aa]...),
# because the GNU "I" flag does not exist in BSD sed on macOS.
# Fails closed: if redaction fails, the unredacted file is removed, the error
# is reported, and the run exits 3.
redact() {
  local f="$1"
  if LC_ALL=C sed -E \
    -e 's/(([Pp][Aa][Ss][Ss]([Ww][Oo][Rr][Dd]|[Ww][Dd])|[Tt][Oo][Kk][Ee][Nn]|[Ss][Ee][Cc][Rr][Ee][Tt]|[Aa][Pp][Ii][_-]?[Kk][Ee][Yy])["'"'"']?[[:space:]]*[=:][[:space:]]*)[^[:space:],;]+/\1[REDACTED]/g' \
    -e 's/([Bb][Ee][Aa][Rr][Ee][Rr]|[Bb][Aa][Ss][Ii][Cc])[[:space:]]+[A-Za-z0-9._~\/=+-]+/\1 [REDACTED]/g' \
    "$f" > "$f.red" && mv "$f.red" "$f"; then
    return 0
  fi
  rm -f "$f" "$f.red"
  echo "macos-usb-audit: error: redaction failed for raw/$(basename "$f"); the unredacted file was removed." >&2
  rm -rf "$RUN_DIR/work"
  exit 3
}

looks_denied() {
  grep -qiE 'operation not permitted|permission denied|not permitted|could not open|cannot open' "$1" 2>/dev/null
}

# run_source NAME CMD... : save stdout to raw/NAME.txt; on failure mark unread.
run_source() {
  local name="$1" rc
  shift
  "$@" > "$RUN_DIR/raw/$name.txt" 2> "$RUN_DIR/work/$name.err"
  rc=$?
  if [ "$rc" -ne 0 ] || looks_denied "$RUN_DIR/work/$name.err"; then
    if looks_denied "$RUN_DIR/work/$name.err" || looks_denied "$RUN_DIR/raw/$name.txt"; then
      mark_unread "$name" "read failed (exit $rc): permission denied or no Full Disk Access"
    else
      mark_unread "$name" "read failed (exit $rc): $(head -n 1 "$RUN_DIR/work/$name.err" 2>/dev/null)"
    fi
    cat "$RUN_DIR/work/$name.err" >> "$RUN_DIR/raw/$name.txt" 2>/dev/null
    redact "$RUN_DIR/raw/$name.txt"
    return 1
  fi
  redact "$RUN_DIR/raw/$name.txt"
  return 0
}

# field FILE "Label" : value after "Label:" in a diskutil info block, trimmed.
field() { awk -v label="$2" 'index($0, label ":") && $0 ~ /^[[:space:]]/ { sub(/^[[:space:]]*[^:]*:[[:space:]]*/, ""); sub(/[[:space:]]*$/, ""); print; exit }' "$1"; }
first_match() { printf '%s\n' "$2" | sed -nE "$1" | head -n 1; }

# The log show window is padded by two days on each side, because log show reads
# the window in the Mac timezone. Events are then filtered in TIMEZONE.
LOG_FROM=$(epoch_fmt "$TIMEZONE" $(( $(local_to_epoch "$TIMEZONE" "$DATE_FROM 12:00:00") - 2 * 86400 )) +%Y-%m-%d)
LOG_TO=$(epoch_fmt "$TIMEZONE" $(( $(local_to_epoch "$TIMEZONE" "$DATE_TO 12:00:00") + 2 * 86400 )) +%Y-%m-%d)
SYS_TIMEZONE=$(system_timezone)

# ---------- unified log: USB attach and detach, disk mount and unmount ----------
USB_PRED='(process == "diskarbitrationd") OR (subsystem CONTAINS[c] "usb") OR (eventMessage CONTAINS[c] "USB") OR (eventMessage CONTAINS[c] "mount")'
collect_log() {
  local line e msg low ev dev
  run_source unified-log log show --style default --start "$LOG_FROM 00:00:00" --end "$LOG_TO 23:59:59" \
    --predicate "$USB_PRED" || return 0
  while IFS= read -r line; do
    [[ "$line" =~ ^([0-9]{4}-[0-9]{2}-[0-9]{2}\ [0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]+)?(\ ?[+-][0-9]{2}:?[0-9]{2}|Z)?) ]] || continue
    e=$(parse_ts_epoch "$TIMEZONE" "${BASH_REMATCH[1]}") || continue
    msg=$(printf '%s\n' "$line" | sed -E 's/^[^]]*\][[:space:]]*//')
    low=$(printf '%s' "$msg" | tr '[:upper:]' '[:lower:]')
    ev=""
    case "$low" in
      *unmount*) ev="unmount" ;;
      *mount*) ev="mount" ;;
      *detach*|*disconnect*|*terminat*) ev="USB detach" ;;
      *attach*|*enumerat*|*connect*) ev="USB attach" ;;
    esac
    [ -n "$ev" ] || continue
    dev=$(first_match 's/.*"([^"]+)".*/\1/p' "$msg")
    [ -n "$dev" ] || dev=$(first_match 's/.*(\/dev\/disk[0-9]+[a-z0-9]*).*/\1/p' "$msg")
    [ -n "$dev" ] || dev="unknown"
    emit "$e" unified-log "$dev" "$ev" filter
  done < "$RUN_DIR/raw/unified-log.txt"
}

# ---------- system_profiler: USB and Thunderbolt devices connected now ----------
# A header is an indented line that ends with ":" and has no value.
# USB: a device is a header whose own block holds "Product ID:".
# Thunderbolt: a device is a header whose own block holds "Device Name: <header>".
# The bus and its ports do not match, so the Mac itself is not counted.
USB_NOW=0 TB_NOW=0
collect_profiler() {
  local kind="$1" type="$2" name count=0
  run_source "$kind" system_profiler "$type" || return 0
  while IFS= read -r name; do
    count=$((count + 1))
    emit "$START_EPOCH" "$kind" "$name" "connected now"
  done < <(awk -v kind="$kind" '
    function flush() {
      if (name == "") return
      if (kind == "usb" && blk ~ /\n *Product ID:/) print name
      if (kind == "thunderbolt" && index(blk, "\n") && blk ~ ("\n *Device Name: *" name " *\n")) print name
    }
    /^[[:space:]]*$/ { next }
    /^[[:space:]]+[^:]+:[[:space:]]*$/ {
      flush()
      name = $0; sub(/^ +/, "", name); sub(/: *$/, "", name); blk = ""
      next
    }
    { blk = blk "\n" $0 }
    END { flush() }
  ' "$RUN_DIR/raw/$kind.txt")
  if [ "$kind" = usb ]; then USB_NOW=$count; else TB_NOW=$count; fi
}

# ---------- diskutil: disks and volumes mounted now ----------
VOL_NOW=0
collect_diskutil() {
  local f d info vn mp fs proto whole detail
  run_source diskutil-list diskutil list -plist || return 0
  f="$RUN_DIR/raw/diskutil-list.txt"
  : > "$RUN_DIR/raw/diskutil-info.txt"
  for d in $(awk 'match($0, /<string>disk[0-9]+[a-z0-9]*<\/string>/) { print substr($0, RSTART + 8, RLENGTH - 17) }' "$f" | awk '!seen[$0]++'); do
    info="$RUN_DIR/work/info.txt"
    if ! diskutil info "$d" > "$info" 2>&1; then
      mark_unread "diskutil-info" "diskutil info $d failed"
      continue
    fi
    { echo "=== $d ==="; cat "$info"; echo; } >> "$RUN_DIR/raw/diskutil-info.txt"
    mp=$(field "$info" "Mount Point")
    [ -n "$mp" ] || continue
    case "$mp" in "Not applicable"*) continue ;; esac
    vn=$(field "$info" "Volume Name")
    fs=$(field "$info" "File System Personality")
    proto=$(field "$info" "Protocol")
    whole=$(field "$info" "Device / Media Name")
    detail="mounted now at $mp"
    [ -z "$fs" ] || detail="$detail, $fs"
    [ -z "$proto" ] || detail="$detail, $proto"
    [ -n "$vn" ] || vn="$whole"
    [ -n "$vn" ] || vn="$d"
    VOL_NOW=$((VOL_NOW + 1))
    emit "$START_EPOCH" diskutil "$vn ($d)" "$detail"
  done
  redact "$RUN_DIR/raw/diskutil-info.txt"
}

# ---------- /Volumes: volumes mounted now ----------
VOLUMES_LISTED=0
collect_volumes() {
  local v
  run_source volumes ls -1 "$VOLUMES_DIR" || return 0
  while IFS= read -r v; do
    [ -n "$v" ] || continue
    case "$v" in .*) continue ;; esac
    VOLUMES_LISTED=$((VOLUMES_LISTED + 1))
    emit "$START_EPOCH" volumes "$v" "listed in $VOLUMES_DIR"
  done < "$RUN_DIR/raw/volumes.txt"
}

collect_log
collect_profiler usb SPUSBDataType

collect_profiler thunderbolt SPThunderboltDataType

collect_diskutil
collect_volumes
rm -f "$RUN_DIR"/work/*.err "$RUN_DIR/work/info.txt"

LC_ALL=C sort -s -t "$(printf '\t')" -k1,1 "$EVENTS" > "$RUN_DIR/work/sorted.tsv"

# ---------- report ----------
NOW_UTC=$(epoch_to_utc "$START_EPOCH")
LOG_EVENTS=$(awk -F '\t' '$3 == "unified-log"' "$RUN_DIR/work/sorted.tsv" | wc -l | tr -d ' ')
{
  echo "MACOS USB AUDIT REPORT"
  echo "======================"
  echo
  printf '%-26s %s\n' "Case ID:" "$CASE_ID"
  printf '%-26s %s\n' "Examiner:" "${EXAMINER:-(not given)}"
  printf '%-26s %s\n' "Authorization reference:" "${AUTH_REF:-(not given)}"
  printf '%-26s %s\n' "Run by:" "$RUN_BY"
  printf '%-26s %s\n' "Start (local):" "$(epoch_to_local "$TIMEZONE" "$START_EPOCH")"
  printf '%-26s %s\n' "Start (UTC):" "$NOW_UTC"
  printf '%-26s %s\n' "Host name:" "$HOST_NAME"
  printf '%-26s %s\n' "Serial number:" "$SERIAL"
  printf '%-26s %s\n' "macOS version:" "$MACOS_VERSION ($MACOS_BUILD)"
  printf '%-26s %s\n' "Script version:" "$VERSION"
  printf '%-26s %s\n' "Script SHA-256:" "$SCRIPT_SHA"
  printf '%-26s %s\n' "Command line:" "$CMDLINE"
  echo
  echo "PARAMETERS"
  echo "----------"
  printf '%-26s %s\n' "Timezone:" "$TIMEZONE ($TZ_SOURCE)"
  printf '%-26s %s\n' "Mac system timezone:" "$SYS_TIMEZONE"
  printf '%-26s %s\n' "Date from:" "$DATE_FROM$RANGE_NOTE"
  printf '%-26s %s\n' "Date to:" "$DATE_TO"
  printf '%-26s %s\n' "Log window (padded 2 days):" "$LOG_FROM to $LOG_TO"
  echo
  echo "SUMMARY"
  echo "-------"
  printf '%-36s %s\n' "USB devices connected now:" "$USB_NOW"
  printf '%-36s %s\n' "Thunderbolt devices connected now:" "$TB_NOW"
  printf '%-36s %s\n' "Devices connected now (total):" "$((USB_NOW + TB_NOW))"
  printf '%-36s %s\n' "Volumes mounted now (diskutil):" "$VOL_NOW"
  printf '%-36s %s\n' "Volumes listed in $VOLUMES_DIR:" "$VOLUMES_LISTED"
  printf '%-36s %s\n' "Log events in date range:" "$LOG_EVENTS"
  echo
  echo "Log events per day (local date)"
  awk -F '\t' '$3 == "unified-log" {c[substr($2, 1, 10)]++} END {for (d in c) printf "  %s   %d\n", d, c[d]}' \
    "$RUN_DIR/work/sorted.tsv" | LC_ALL=C sort
  [ "$LOG_EVENTS" -gt 0 ] || echo "  (none)"
  echo
  echo "TIMELINE"
  echo "--------"
  printf '%-26s %-21s %-14s %-28s %s\n' "LOCAL TIME" "UTC TIME" "SOURCE" "DEVICE OR VOLUME" "EVENT"
  awk -F '\t' '{printf "%-26s %-21s %-14s %-28s %s\n", $2, $1, $3, $4, $5}' "$RUN_DIR/work/sorted.tsv"
  echo
  echo "UNREAD SOURCES"
  echo "--------------"
  if [ -s "$UNREAD" ]; then cat "$UNREAD"; else echo "  (none)"; fi
  echo
  echo "CAVEATS"
  echo "-------"
  echo "- The evidence shows that a device or a volume was connected to the Mac."
  echo "  It does not show who connected it."
  echo "- The script finds events by matching phrases in the unified log. The"
  echo "  wording of these phrases can vary between macOS versions. This matching"
  echo "  is unproven on a real Mac."
  echo "- Log retention: macOS keeps logs for a limited time. A missing event can"
  echo "  mean that the log was rotated, not that nothing was connected."
  echo "- Clock skew: event times come from the clock of the Mac. If the clock was"
  echo "  wrong or changed, the times can be wrong."
  echo "- Rows marked \"now\" show the state at collection time only."
  echo "- The script does not read file contents on any volume."
} | LC_ALL=C tr -c '\12\40-\176' '?' > "$RUN_DIR/report.txt"

rm -rf "$RUN_DIR/work"

# ---------- collection log ----------
END_EPOCH=$(date -u +%s)
{
  echo "COLLECTION LOG"
  echo "=============="
  echo
  printf '%-22s %s\n' "Case ID:" "$CASE_ID"
  printf '%-22s %s\n' "Run by:" "$RUN_BY"
  printf '%-22s %s\n' "Start (local):" "$(epoch_to_local "$TIMEZONE" "$START_EPOCH")"
  printf '%-22s %s\n' "Start (UTC):" "$(epoch_to_utc "$START_EPOCH")"
  printf '%-22s %s\n' "End (local):" "$(epoch_to_local "$TIMEZONE" "$END_EPOCH")"
  printf '%-22s %s\n' "End (UTC):" "$(epoch_to_utc "$END_EPOCH")"
  printf '%-22s %s\n' "Host name:" "$HOST_NAME"
  printf '%-22s %s\n' "Serial number:" "$SERIAL"
  printf '%-22s %s\n' "macOS version:" "$MACOS_VERSION"
  printf '%-22s %s\n' "macOS build:" "$MACOS_BUILD"
  printf '%-22s %s\n' "Script version:" "$VERSION"
  printf '%-22s %s\n' "Script SHA-256:" "$SCRIPT_SHA"
  printf '%-22s %s\n' "Command line:" "$CMDLINE"
  printf '%-22s %s\n' "Output folder:" "$RUN_DIR"
} | LC_ALL=C tr -c '\12\40-\176' '?' > "$RUN_DIR/collection-log.txt"

# ---------- manifest ----------
(
  cd "$RUN_DIR" || exit 1
  for f in report.txt collection-log.txt raw/*; do
    [ -f "$f" ] || continue
    printf '%s  %s\n' "$(sha256_file "$f")" "$f"
  done
) > "$RUN_DIR/manifest-sha256.txt"

echo "macos-usb-audit: report written to $RUN_DIR/report.txt"
exit 0
