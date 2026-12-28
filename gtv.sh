#!/usr/bin/env bash
# gtv.sh — Debloat, speed up and redesign Android TV / Google TV over ADB.
#
# Every change is reversible: apps are removed for user 0 only
# (`pm uninstall --user 0`), never deleted from the system partition, and
# `./gtv.sh restore` puts everything back from the automatic backup.
#
# Usage: ./gtv.sh [-s SERIAL|IP[:PORT]] [-n] <command> [args]
#   Run ./gtv.sh help for the full list.

set -euo pipefail

if (( BASH_VERSINFO[0] < 4 )); then
  echo "gtv.sh needs bash 4 or newer (you have $BASH_VERSION)." >&2
  echo "On a Mac: brew install bash   then run:  $(command -v brew >/dev/null && echo "\$(brew --prefix)/bin/bash" || echo bash) ./gtv.sh" >&2
  exit 1
fi

# Folder of this script, following the `gtv` symlink (readlink -f is missing on older macOS).
SELF="${BASH_SOURCE[0]}"
while [[ -L "$SELF" ]]; do
  target="$(readlink "$SELF")"
  [[ "$target" == /* ]] && SELF="$target" || SELF="$(dirname "$SELF")/$target"
done
ROOT="$(cd "$(dirname "$SELF")" && pwd)"
LISTS="$ROOT/lists"
BACKUPS="$ROOT/backups"
GLASS_PKG="io.github.debloatgtv.glass"
GLASS_URL="${GLASS_URL:-https://github.com/haziqfikri96/Debloat-google-TV/releases/download/glass-latest/glass-launcher.apk}"
DEVICE_FILE="$ROOT/.gtv-device"   # last TV we connected to (handy on a phone)
DRY_RUN=0
SERIAL="${ANDROID_SERIAL:-}"
IS_TERMUX=0
[[ -n "${TERMUX_VERSION:-}" || -d /data/data/com.termux/files/usr ]] && IS_TERMUX=1
IS_ISH=0
[[ -e /proc/ish ]] && IS_ISH=1   # iSH on iPhone/iPad
# Windows (Git Bash) rewrites arguments that start with "/" into C:/... paths, which would
# break TV paths such as /sdcard/Pictures. Tell it to leave those alone (no effect elsewhere).
export MSYS2_ARG_CONV_EXCL='/sdcard;/storage;/proc;/data;/system;/sys'

# ---------------------------------------------------------------- output ----
if [[ -t 1 ]]; then
  C_R=$'\e[31m' C_G=$'\e[32m' C_Y=$'\e[33m' C_B=$'\e[36m' C_0=$'\e[0m'
else
  C_R='' C_G='' C_Y='' C_B='' C_0=''
fi
info() { printf '%s==>%s %s\n' "$C_B" "$C_0" "$*"; }
ok()   { printf '  %s✔%s %s\n' "$C_G" "$C_0" "$*"; }
warn() { printf '  %s!%s %s\n' "$C_Y" "$C_0" "$*" >&2; }
die()  { printf '%sError:%s %s\n' "$C_R" "$C_0" "$*" >&2; exit 1; }

confirm() {
  [[ "${ASSUME_YES:-0}" == 1 ]] && return 0
  local reply
  read -r -p "$1 [y/N] " reply
  [[ "$reply" =~ ^[Yy]$ ]]
}

# ------------------------------------------------------------------- adb ----
adb_() {
  if [[ -n "$SERIAL" ]]; then adb -s "$SERIAL" "$@"; else adb "$@"; fi
}

# Run a shell command on the device; prints instead of running in dry-run mode.
sh_() {
  if (( DRY_RUN )); then printf '    [dry-run] adb shell %s\n' "$*"; return 0; fi
  adb_ shell "$@" | tr -d '\r'
}

# Read-only shell command: always runs, even in dry-run mode.
q_() { adb_ shell "$@" | tr -d '\r'; }

require_adb() {
  command -v adb >/dev/null && return
  if (( IS_TERMUX )); then die "adb not found. Run: pkg install android-tools   (or ./setup-phone.sh)"; fi
  if (( IS_ISH )); then die "adb not found. Run: apk add android-tools   (or sh setup-ios.sh)"; fi
  die "adb not found. Install Android platform-tools: https://developer.android.com/tools/releases/platform-tools"
}

is_ip() { [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(:[0-9]+)?$ ]]; }

connect_tv() {
  local addr="${1:-}"
  is_ip "$addr" || die "'$addr' is not an IP address (example: 192.168.1.50 or 192.168.1.50:37123)"
  [[ "$addr" == *:* ]] || addr="$addr:5555"
  info "Connecting to $addr — accept the 'Allow debugging?' prompt on the TV if it appears"
  local out; out="$(adb connect "$addr" 2>&1 || true)"
  if [[ "$out" != *"connected to"* ]]; then
    local why
    case "$out" in
      *[Rr]efused*)
        why="The TV answered, but nothing is listening on port ${addr##*:}.
       - Google TV and Android 11+ TVs: use option 2 (Pair TV) with Developer options > Wireless debugging,
         then connect to the IP:PORT shown on that screen. Port 5555 is closed on them.
       - Older TVs: turn on Developer options > USB debugging (and Network debugging if you see it)." ;;
      *[Tt]imed*|*[Uu]nreachable*|*"No route"*|*[Ff]ailed*|*[Cc]annot*|*"unable to"*)
        why="Nothing answered at $addr, so the TV was never asked to show the 'Allow debugging?' box.
       - Is the IP still right? Check TV Settings > Network (it can change).
       - Hotel, office and guest Wi-Fi usually BLOCK devices from talking to each other ('client isolation'),
         even on the same Wi-Fi name. Use your own network instead: home Wi-Fi, a travel router, or another
         phone's hotspot (connect BOTH the TV and this device to it).
       - Wireless debugging TVs also need pairing first (option 2)." ;;
      *) why="Unexpected answer from adb." ;;
    esac
    die "Could not connect: $out
       $why
       - Phone and TV must be on the same Wi-Fi.$( (( IS_ISH )) && printf '\n       - iPhone/iPad: allow iSH under Settings > Privacy & Security > Local Network.')
       More help: docs/TROUBLESHOOTING.md (run: gtv doctor)"
  fi
  SERIAL="$addr"
  echo "$addr" > "$DEVICE_FILE"
}

require_device() {
  require_adb
  # Fall back to the TV remembered from the last connect.
  if [[ -z "$SERIAL" && -s "$DEVICE_FILE" ]]; then SERIAL="$(cat "$DEVICE_FILE")"; fi
  if is_ip "$SERIAL"; then
    [[ "$SERIAL" == *:* ]] || SERIAL="$SERIAL:5555"
    adb connect "$SERIAL" >/dev/null 2>&1 || true
  fi
  local state
  state="$(adb_ get-state 2>&1 || true)"
  [[ "$state" == "device" ]] && return
  if [[ "$state" == *"more than one"* ]]; then
    adb devices -l >&2
    die "Several devices are connected; pick the TV with -s <serial|IP>."
  fi
  if [[ "$state" == *unauthorized* ]]; then
    die "The TV hasn't allowed this device yet. Accept the 'Allow debugging?' prompt on the TV and retry."
  fi
  die "No TV connected. Connect first:  ./gtv.sh connect <TV-IP>
       (Developer options > USB/Network/Wireless debugging must be on; see README)."
}

pair_tv() {
  require_adb
  local addr="${1:-}" code="${2:-}"
  [[ -n "$addr" && -n "$code" ]] || die "Usage: ./gtv.sh pair <IP:PAIRING-PORT> <6-digit-code>
       (TV: Developer options > Wireless debugging > Pair device with pairing code)"
  if ! is_ip "$addr" || [[ "$addr" != *:* ]]; then die "Pairing needs IP:PORT, e.g. 192.168.1.50:41235"; fi
  local out; out="$(adb pair "$addr" "$code" 2>&1 || true)"
  [[ "$out" == *Successfully* ]] || die "Pairing failed: $out"
  ok "Paired. Now connect to the IP:PORT shown on the Wireless debugging screen (not the pairing port)."
}

installed_packages() { q_ pm list packages | sed 's/^package://' | sort; }
installed_for_any() { q_ pm list packages -u | sed 's/^package://' | sort; }

# Strip comments/blank lines from a list file.
read_list() { sed -e 's/#.*//' -e 's/[[:space:]]//g' -e '/^$/d' "$1"; }

# Everything gtv removed, so `status` / `recheck` can spot apps that came back.
REMOVED_LOG="$ROOT/.removed"
note_removed() { (( DRY_RUN )) && return 0; grep -qxF "$1" "$REMOVED_LOG" 2>/dev/null || echo "$1" >> "$REMOVED_LOG"; }

came_back() {
  [[ -s "$REMOVED_LOG" ]] || return 0
  local installed p; installed="$(installed_packages)"
  while IFS= read -r p; do
    [[ -n "$p" ]] && grep -qxF "$p" <<<"$installed" && echo "$p"
  done < "$REMOVED_LOG"
  return 0
}

recheck() {
  require_device
  local -a back=()
  mapfile -t back <<<"$(came_back)"
  [[ -z "${back[0]:-}" ]] && back=()
  if (( ${#back[@]} == 0 )); then ok "Nothing came back. Everything gtv removed is still gone."; return 0; fi
  info "These came back (a TV update or a system app re-installed them):"
  printf '    %s\n' "${back[@]}"
  [[ " ${back[*]} " == *" com.netflix.ninja "* || " ${back[*]} " == *" com.amazon.amazonvideo.livingroom "* ]] \
    && warn "On Xiaomi, com.mstar.netflixobserver re-installs Netflix/Prime at boot: see lists/xiaomi.txt."
  confirm "Remove them again?" || return 0
  local p out
  for p in "${back[@]}"; do
    out="$(sh_ pm uninstall -k --user 0 "$p" 2>&1 || true)"
    if [[ "$out" == *Success* ]]; then ok "removed $p again"; else warn "$p: ${out:-failed}"; fi
  done
}

# Bring back apps that gtv removed (numbered picker, or package names).
bring_back() {
  require_device
  local -a list=() chosen=()
  if (( $# )); then
    chosen=("$@")
  else
    [[ -s "$REMOVED_LOG" ]] || die "gtv hasn't removed anything yet (or the TV was reset)."
    local installed p; installed="$(installed_packages)"
    while IFS= read -r p; do
      [[ -n "$p" ]] && ! grep -qxF "$p" <<<"$installed" && list+=("$p")
    done < "$REMOVED_LOG"
    (( ${#list[@]} )) || { ok "Everything gtv removed is already back."; return 0; }
    info "Apps gtv removed"
    local i; for i in "${!list[@]}"; do
      p="${list[$i]}"; printf '  %2d) %s\n' $((i + 1)) "${APP_NAMES[$p]:-$p}"
    done
    local nums; read -r -p "Numbers to bring back (e.g. 1 3), Enter = cancel: " nums || return 0
    for i in ${nums//,/ }; do
      [[ "$i" =~ ^[0-9]+$ ]] && (( i >= 1 && i <= ${#list[@]} )) && chosen+=("${list[$((i - 1))]}")
    done
  fi
  local p out
  for p in "${chosen[@]}"; do
    out="$(sh_ cmd package install-existing --user 0 "$p" 2>&1 || true)"
    [[ "$out" == *nstalled* || "$out" == *Success* ]] || out="$(sh_ pm enable "$p" 2>&1 || true)"
    if [[ "$out" == *nstalled* || "$out" == *Success* || "$out" == *enabled* ]]; then
      ok "brought back ${APP_NAMES[$p]:-$p}"
      [[ -f "$REMOVED_LOG" ]] && { grep -vxF "$p" "$REMOVED_LOG" > "$REMOVED_LOG.tmp" || true; mv "$REMOVED_LOG.tmp" "$REMOVED_LOG"; }
    else
      warn "$p: ${out:-failed} (apps you installed yourself must be reinstalled from the Play Store)"
    fi
  done
}

is_protected() { read_list "$LISTS/protected.txt" | grep -qxF "$1"; }

# ---------------------------------------------------------------- backup ----
backup() {
  require_device
  local dir i=1; dir="$BACKUPS/$(date +%Y%m%d-%H%M%S)"
  while [[ -e "$dir" ]]; do dir="${dir%-[0-9]}-$i"; i=$((i + 1)); done
  mkdir -p "$dir"
  installed_packages > "$dir/packages.txt"
  q_ pm list packages -d | sed 's/^package://' | sort > "$dir/disabled.txt"
  q_ cmd package resolve-activity --brief -c android.intent.category.HOME \
      -a android.intent.action.MAIN | tail -n1 > "$dir/home.txt" || true
  {
    for k in window_animation_scale transition_animation_scale animator_duration_scale \
             wifi_scan_always_enabled ble_scan_always_enabled; do
      printf 'global %s %s\n' "$k" "$(q_ settings get global "$k")"
    done
    for k in screensaver_enabled screensaver_activate_on_sleep screensaver_components; do
      printf 'secure %s %s\n' "$k" "$(q_ settings get secure "$k")"
    done
  } > "$dir/settings.txt"
  q_ getprop ro.product.model > "$dir/device.txt"
  ln -sfn "$(basename "$dir")" "$BACKUPS/latest"
  # The first backup is the untouched factory state; never overwrite it.
  [[ -e "$BACKUPS/original" ]] || ln -sfn "$(basename "$dir")" "$BACKUPS/original"
  ok "Backup saved to ${dir#"$ROOT"/}"
}

ensure_backup() {
  if [[ ! -e "$BACKUPS/original" ]]; then info "No backup yet — creating one first"; backup; fi
}

# --------------------------------------------------------------- debloat ----
profile_files() {
  case "$1" in
    safe)        echo safe ;;
    recommended) echo safe recommended ;;
    aggressive)  echo safe recommended aggressive ;;
    custom)      echo custom ;;
    xiaomi)      echo xiaomi ;;
    *) if [[ -f "$1" ]]; then echo "$1"; else die "Unknown profile '$1' (safe|recommended|aggressive|xiaomi|custom|<file>)"; fi ;;
  esac
}

debloat() {
  local profile="${1:-recommended}"
  local files; files="$(profile_files "$profile")" || exit 1
  require_device
  (( DRY_RUN )) || ensure_backup

  local -a targets=()
  local f path
  for f in $files; do
    path="$f"; [[ -f "$path" ]] || path="$LISTS/$f.txt"
    mapfile -t -O "${#targets[@]}" targets <<<"$(read_list "$path")"
  done

  local installed; installed="$(installed_packages)"
  local -a todo=()
  local p
  for p in "${targets[@]}"; do
    [[ -z "$p" ]] && continue
    if is_protected "$p"; then warn "Skipping protected package $p"; continue; fi
    grep -qxF "$p" <<<"$installed" && todo+=("$p")
  done

  if (( ${#todo[@]} == 0 )); then ok "Nothing to remove for profile '$profile' — already clean."; return; fi

  info "Profile '$profile' will remove ${#todo[@]} package(s) for user 0:"
  printf '    %s\n' "${todo[@]}"
  [[ "$profile" == aggressive ]] && warn "Aggressive removes voice search, Chromecast built-in and TTS."
  (( DRY_RUN )) || confirm "Continue?" || die "Aborted."

  local removed=0 out
  for p in "${todo[@]}"; do
    sh_ am force-stop "$p" >/dev/null 2>&1 || true
    out="$(sh_ pm uninstall -k --user 0 "$p" 2>&1 || true)"
    if (( DRY_RUN )) || [[ "$out" == *Success* ]]; then
      ok "$p"; removed=$((removed + 1)); note_removed "$p"
    else
      # Some system packages refuse uninstall; disabling is the next best thing.
      out="$(sh_ pm disable-user --user 0 "$p" 2>&1 || true)"
      if [[ "$out" == *disabled* ]]; then ok "$p (disabled)"; removed=$((removed + 1)); note_removed "$p"
      else warn "$p: ${out:-failed}"; fi
    fi
  done
  info "Done: $removed/${#todo[@]} removed. Reboot recommended: ./gtv.sh reboot"
}

# ---------------------------------------------------------------- tweaks ----
tweaks() {
  local anim="${1:-0.5}"
  [[ "$anim" =~ ^(0|0\.5|1)$ ]] || die "Animation scale must be 0, 0.5 or 1"
  require_device
  (( DRY_RUN )) || ensure_backup

  info "Animations → ${anim}x (snappier menus)"
  sh_ settings put global window_animation_scale "$anim"
  sh_ settings put global transition_animation_scale "$anim"
  sh_ settings put global animator_duration_scale "$anim"
  ok "animation scales set"

  info "Stopping always-on Wi-Fi/Bluetooth background scanning"
  sh_ settings put global wifi_scan_always_enabled 0
  sh_ settings put global ble_scan_always_enabled 0
  ok "background scanning off"

  info "Disabling screensaver (ambient mode keeps loading images over the network)"
  sh_ settings put secure screensaver_enabled 0
  sh_ settings put secure screensaver_activate_on_sleep 0
  ok "screensaver off"

  info "Trimming app caches"
  sh_ pm trim-caches 999G >/dev/null 2>&1 || true
  ok "caches trimmed"

  compile_apps
  info "Done. Reboot to apply everything: ./gtv.sh reboot"
}

# download URL FILE: quiet download with a short progress line every few seconds.
# (curl's own progress table prints hundreds of lines in iSH and Termux.)
download() {
  command -v curl >/dev/null || die "curl not found"
  local url="$1" out="$2" pid mb last=-1 rc=0
  curl -fL --retry 3 -sS -o "$out" "$url" &
  pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    sleep "${GTV_DL_TICK:-3}"
    mb=0; [[ -f "$out" ]] && mb=$(( $(wc -c < "$out") / 1048576 ))
    if (( mb != last )); then printf '    %d MB downloaded...\n' "$mb"; last=$mb; fi
  done
  wait "$pid" || rc=$?
  return "$rc"
}

# The APK in the latest stable GitHub release of OWNER/REPO that fits this TV's processor.
github_apk_url() {
  local repo="$1" json tag abis abi u
  local -a urls=()
  command -v curl >/dev/null || die "curl not found"
  json="$(curl -fsSL --max-time 30 -H 'Accept: application/vnd.github+json' \
    "https://api.github.com/repos/$repo/releases/latest" 2>/dev/null)" \
    || die "Could not read the latest release of $repo from GitHub. Check the internet, or give a direct link: gtv install https://...apk"
  tag="$(json_str tag_name <<<"$json")"
  mapfile -t urls <<<"$(grep -o '"browser_download_url": *"[^"]*\.apk"' <<<"$json" | sed 's/.*: *"//; s/"$//')"
  [[ -n "${urls[0]:-}" ]] || die "The latest release of $repo (${tag:-?}) has no APK file."
  abis="$(q_ getprop ro.product.cpu.abilist 2>/dev/null || true)"
  info "$repo ${tag:-latest}; this TV runs: ${abis:-unknown}" >&2
  for abi in ${abis//,/ }; do
    for u in "${urls[@]}"; do [[ "$u" == *"$abi"* ]] && { echo "$u"; return; }; done
  done
  for u in "${urls[@]}"; do [[ "$u" == *universal* ]] && { echo "$u"; return; }; done
  (( ${#urls[@]} == 1 )) && { echo "${urls[0]}"; return; }
  printf '    %s\n' "${urls[@]}" >&2
  die "Several APK files and none fits this TV by name. Pick one above and run: gtv install <link>"
}

# gtv install <file.apk | https://link.apk | nuvio | github:OWNER/REPO>
install_app() {
  local src="${1:-}" apk url size
  [[ -n "$src" ]] || die "Usage: ./gtv.sh install <file.apk | https://link-to.apk | nuvio | github:OWNER/REPO>"
  require_device
  [[ "$src" == nuvio ]] && src="github:NuvioMedia/NuvioTV"
  if [[ "$src" == github:* ]]; then
    url="$(github_apk_url "${src#github:}")"
  elif [[ "$src" == https://* ]]; then
    url="$src"
  else
    apk="$(find_file "$src")" || die "File not found: $src (looked here, in Downloads and Pictures)"
  fi
  if [[ -n "${url:-}" ]]; then
    command -v curl >/dev/null || die "curl not found"
    mkdir -p "$ROOT/.cache"
    apk="$ROOT/.cache/$(basename "${url%%\?*}")"
    [[ "$apk" == *.apk ]] || apk="$apk.apk"
    info "Downloading $(basename "$apk") from $(sed 's#^https://##; s#/.*##' <<<"$url")"
    download "$url" "$apk.part" || die "Download failed: $url"
    mv "$apk.part" "$apk"
  fi
  size="$(du -h "$apk" | cut -f1)"
  info "Installing $(basename "$apk") ($size) on the TV (large apps take a minute or two; the screen stays quiet)"
  if (( DRY_RUN )); then printf '    [dry-run] adb install -r %s\n' "$apk"; return 0; fi
  install_apk "$apk" safe
  ok "Installed. Find it in the app list on the TV (Glass shows it in the dock)."
}

# Auto-sleep: show or change when the TV goes to sleep (a sleeping TV also stops the music).
AWAKE_BACKUP="$ROOT/.awake-before"
awake() {
  local mode="${1:-status}" v ms
  require_device
  show_awake() {
    local s; s="$(q_ settings get secure sleep_timeout 2>/dev/null || true)"
    case "$s" in null|""|-1|0) s="off (never)" ;; *) s="$(( s / 60000 )) minutes" ;; esac
    echo "    Put device to sleep after: $s"
    echo "    Screen saver:              $(q_ settings get secure screensaver_enabled 2>/dev/null || echo ?) (1 = on)"
    echo "    Screen-off timeout:        $(q_ settings get system screen_off_timeout 2>/dev/null || echo ?) ms"
  }
  case "$mode" in
    status|"")
      info "How the TV sleeps now"; show_awake
      echo "    Change it: gtv awake never | gtv awake <hours> | gtv awake reset"
      ;;
    reset)
      [[ -s "$AWAKE_BACKUP" ]] || die "Nothing to reset: auto-sleep was not changed with gtv."
      local k val
      while IFS=$'\t' read -r k val; do
        [[ -z "$k" ]] && continue
        if [[ "$val" == null ]]; then sh_ settings delete "${k%%:*}" "${k#*:}" >/dev/null
        else sh_ settings put "${k%%:*}" "${k#*:}" "$val" >/dev/null; fi
      done < "$AWAKE_BACKUP"
      rm -f "$AWAKE_BACKUP"
      ok "Auto-sleep is back to how it was"; show_awake
      ;;
    never|[0-9]*)
      if [[ "$mode" != never ]]; then
        [[ "$mode" =~ ^[0-9]+$ ]] && (( mode >= 1 && mode <= 24 )) || die "Usage: gtv awake never | gtv awake <1-24 hours> | gtv awake reset"
        ms=$(( mode * 3600000 ))
      fi
      if [[ ! -e "$AWAKE_BACKUP" ]] && (( ! DRY_RUN )); then
        for v in secure:sleep_timeout system:screen_off_timeout; do
          printf '%s\t%s\n' "$v" "$(q_ settings get "${v%%:*}" "${v#*:}" 2>/dev/null || echo null)" >> "$AWAKE_BACKUP"
        done
      fi
      if [[ "$mode" == never ]]; then
        sh_ settings put secure sleep_timeout 0 >/dev/null
        sh_ settings put system screen_off_timeout 2147483647 >/dev/null
        ok "The TV will not go to sleep by itself"
      else
        sh_ settings put secure sleep_timeout "$ms" >/dev/null
        ok "The TV will go to sleep after $mode hour(s) without use"
      fi
      show_awake
      warn "Some brands (Xiaomi, TCL...) also have their own timer: TV Settings > Device Preferences > Power (or System > Power & energy). Set it to Never there too if the TV still sleeps."
      warn "Undo any time: gtv awake reset"
      ;;
    *) die "Usage: gtv awake [status | never | <hours> | reset]" ;;
  esac
}

# Restart the TV. adb can hang once the TV drops the connection, so give it a few
# seconds and then move on (the TV restarts either way).
reboot_tv() {
  require_device
  info "Restarting the TV"
  if (( DRY_RUN )); then sh_ reboot; return 0; fi
  local pid i
  adb_ reboot >/dev/null 2>&1 &
  pid=$!
  for ((i = 0; i < 10; i++)); do
    kill -0 "$pid" 2>/dev/null || break
    sleep 1
  done
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  ok "Restart sent. The TV is restarting; it is back in about a minute."
}

# Pre-compile apps (they start faster). The TV prints nothing while it works, so show a
# heartbeat, and stop waiting after 20 minutes (the TV keeps going on its own).
compile_apps() {
  info "Pre-compiling apps (optional, 5 to 15 minutes; the TV may look frozen but is working)"
  if (( DRY_RUN )); then sh_ cmd package compile -m speed-profile -a; return 0; fi
  local pid start=$SECONDS next="${GTV_TICK:-30}" rc=0
  adb_ shell cmd package compile -m speed-profile -a >/dev/null 2>&1 &
  pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    sleep 1
    if (( SECONDS - start >= next )); then
      printf '    still working... %dm%02ds   (Ctrl-C skips this step; everything else is already done)\n' \
        $(( (SECONDS - start) / 60 )) $(( (SECONDS - start) % 60 ))
      next=$(( next + ${GTV_TICK:-30} ))
    fi
    if (( SECONDS - start >= ${GTV_MAX_WAIT:-1200} )); then
      kill "$pid" 2>/dev/null || true
      warn "Still compiling after 20 minutes. Not waiting any longer; the TV finishes by itself."
      return 0
    fi
  done
  wait "$pid" || rc=$?
  if (( rc == 0 )); then ok "apps compiled"; else warn "compile not supported on this Android version, skipped"; fi
}

# -------------------------------------------------------------- launcher ----
STOCK_LAUNCHERS=(com.google.android.apps.tv.launcherx com.google.android.tvlauncher com.google.android.leanbacklauncher)

# Home activities offered by a package, e.g. com.spocky.projengmenu/.ui.MainActivity
home_activity_of() {
  local pkg="$1" re out
  re="${pkg//./\\.}/[A-Za-z0-9_.\$]+"
  # Newer Android: list HOME activities (output format varies, so match anywhere on a line).
  out="$(q_ cmd package query-activities --brief -a android.intent.action.MAIN \
         -c android.intent.category.HOME 2>/dev/null || true)"
  out="$(grep -oE "$re" <<<"$out" | head -n1 || true)"
  # Older Android: the package's own dump lists its activities.
  if [[ -z "$out" ]]; then
    out="$(q_ dumpsys package "$pkg" 2>/dev/null | grep -A3 'android.intent.category.HOME' | grep -oE "$re" | head -n1 || true)"
  fi
  if [[ -z "$out" ]]; then
    out="$(q_ dumpsys package "$pkg" 2>/dev/null | grep -oE "$re" | head -n1 || true)"
  fi
  echo "$out"
}

# Resolve an APK path, also checking the phone's / PC's Downloads folder.
find_apk() {
  local f="$1" d
  [[ -f "$f" ]] && { echo "$f"; return; }
  for d in "$HOME/storage/downloads" /sdcard/Download /storage/emulated/0/Download "$HOME/Downloads" /mnt; do
    [[ -f "$d/$(basename "$f")" ]] && { echo "$d/$(basename "$f")"; return; }
  done
  return 1
}

downloaded_apks() {
  local d
  for d in "$HOME/storage/downloads" /sdcard/Download "$HOME/Downloads" /mnt; do
    [[ -d "$d" ]] && find "$d" -maxdepth 1 -name '*.apk' 2>/dev/null
  done | sort -u
}

# adb install, retrying after uninstall if an old copy was signed differently.
install_apk() {
  # install_apk FILE [safe]: "safe" never uninstalls an installed copy (no data loss).
  local out pkg
  out="$(adb_ install -r "$1" 2>&1 || true)"
  [[ "$out" == *Success* ]] && return 0
  # Wi-Fi ADB links can drop mid-transfer (common from a phone): reconnect, retry once.
  if [[ "$out" == *offline* || "$out" == *closed* || "$out" == *"no devices"* ]]; then
    warn "Connection to the TV dropped; reconnecting and retrying"
    if [[ "$SERIAL" == *:* ]]; then
      adb disconnect "$SERIAL" >/dev/null 2>&1 || true
      adb connect "$SERIAL" >/dev/null 2>&1 || true
    fi
    local i; for i in 1 2 3 4 5 6 7 8 9 10; do
      [[ "$(adb_ get-state 2>/dev/null || true)" == device ]] && break
      sleep 1
    done
    out="$(adb_ install -r "$1" 2>&1 || true)"
    [[ "$out" == *Success* ]] && return 0
  fi
  if [[ "${2:-}" == safe && ( "$out" == *UPDATE_INCOMPATIBLE* || "$out" == *INCONSISTENT_CERTIFICATES* ) ]]; then
    pkg="$(sed -n 's/.*Package \([a-zA-Z0-9_.]*\) signatures.*/\1/p' <<<"$out" | head -n1)"
    die "${pkg:-This app} is already installed from another source (different signature), so it can't be updated in place.
       To switch, remove the old one first (this deletes its data):  gtv uninstall ${pkg:-<package>}   then run this again."
  fi
  if [[ "$out" == *UPDATE_INCOMPATIBLE* || "$out" == *INCONSISTENT_CERTIFICATES* ]]; then
    pkg="$(sed -n 's/.*Package \([a-zA-Z0-9_.]*\) signatures.*/\1/p' <<<"$out" | head -n1)"
    [[ -z "$pkg" && "$(basename "$1")" == glass-launcher*.apk ]] && pkg="$GLASS_PKG"
    if [[ -n "$pkg" ]]; then
      warn "An older build of $pkg is signed differently; reinstalling it"
      adb_ uninstall "$pkg" >/dev/null 2>&1 || true
      out="$(adb_ install -r "$1" 2>&1 || true)"
      [[ "$out" == *Success* ]] && return 0
    fi
  fi
  die "Install failed: $out"
}

# ------------------------------------------------------------ glass launcher --
# Finds a Glass Launcher APK: local build, Downloads, or the latest GitHub release.
glass_apk() {
  local f
  for f in "${GLASS_APK:-}" \
           "$ROOT/glass-launcher/app/build/outputs/apk/release/app-release.apk" \
           "$HOME/storage/downloads/glass-launcher.apk" "$HOME/Downloads/glass-launcher.apk"; do
    [[ -n "$f" && -f "$f" ]] && { echo "$f"; return; }
  done
  command -v curl >/dev/null || die "curl not found (Termux: pkg install curl)"
  mkdir -p "$ROOT/.cache"
  f="$ROOT/.cache/glass-launcher.apk"
  info "Downloading Glass Launcher" >&2
  download "$GLASS_URL" "$f.part" >&2 \
    || die "Download failed. Build it yourself (see glass-launcher/README.md) or
       download glass-launcher.apk from the repo's Releases page into Downloads."
  mv "$f.part" "$f"
  echo "$f"
}

# --------------------------------------------------------- HOME takeover ----
# Google TV ignores the default-home setting on many TVs (e.g. Xiaomi). Glass
# then catches the stock home screen with its accessibility service, exactly
# like Projectivy's "override launcher". The stock launcher stays enabled so
# the Google Home panel keeps working.
GLASS_A11Y="$GLASS_PKG/$GLASS_PKG.HomeKeeperService"
A11Y_BACKUP="$ROOT/.a11y-before"

a11y_list() {
  local v; v="$(q_ settings get secure enabled_accessibility_services 2>/dev/null || true)"
  [[ "$v" == null ]] && v=""
  echo "$v"
}

a11y_set() {
  if [[ -z "$1" ]]; then
    sh_ settings delete secure enabled_accessibility_services >/dev/null
  else
    sh_ settings put secure enabled_accessibility_services "'$1'" >/dev/null
    sh_ settings put secure accessibility_enabled 1 >/dev/null
  fi
}

# Is Glass's HOME helper (accessibility service) switched on?
home_takeover_on() {
  [[ "$(a11y_list)" == *"$GLASS_A11Y"* ]] && [[ "$(q_ settings get secure accessibility_enabled 2>/dev/null || true)" == 1 ]]
}

enable_home_keeper() {
  local cur new="" svc; cur="$(a11y_list)"
  [[ -e "$A11Y_BACKUP" ]] || printf '%s\n' "$cur" > "$A11Y_BACKUP"
  local drop_projectivy=0
  if [[ "$cur" == *com.spocky.projengmenu/* ]]; then
    warn "Projectivy's HOME override is on; it would fight with Glass for the HOME button."
    if confirm "Turn off Projectivy's override? (Projectivy stays installed; gtv launcher-reset turns it back on)"; then
      drop_projectivy=1
    fi
  fi
  local IFS=:
  for svc in $cur; do
    [[ -z "$svc" || "$svc" == "$GLASS_A11Y" ]] && continue
    (( drop_projectivy )) && [[ "$svc" == com.spocky.projengmenu/* ]] && continue
    new="${new:+$new:}$svc"
  done
  unset IFS
  new="${new:+$new:}$GLASS_A11Y"
  a11y_set "$new"
  if (( ! DRY_RUN )) && ! home_takeover_on; then
    warn "Could not switch on the HOME helper. Turn it on by hand: TV Settings > Accessibility > Glass Launcher: open on HOME."
  else
    ok "HOME takeover on: the HOME button and waking the TV now open Glass"
  fi
  (( drop_projectivy )) && ok "Projectivy's override turned off"
  [[ "$cur" == *flar2.homebutton/* ]] \
    && warn "Button Mapper is on: make sure its Home button isn't set to open another launcher."
  return 0
}

restore_home_keeper() {
  [[ -e "$A11Y_BACKUP" ]] || return 0
  a11y_set "$(cat "$A11Y_BACKUP")"
  rm -f "$A11Y_BACKUP"
  ok "Accessibility settings restored (Projectivy's override back if it was on)"
}

# Glass's StandBy clock (big clock + next prayer, offline, burn-in safe).
screensaver() {
  local mode="${1:-on}"
  require_device
  case "$mode" in
    on)
      sh_ settings put secure screensaver_components "$GLASS_PKG/$GLASS_PKG.ClockDream" >/dev/null
      sh_ settings put secure screensaver_enabled 1 >/dev/null
      ok "StandBy clock screensaver on (shows after the TV's screensaver delay; change it in TV Settings > System > Ambient mode / Screen saver)"
      ;;
    off)
      sh_ settings put secure screensaver_enabled 0 >/dev/null
      ok "Screensaver off"
      ;;
    *) die "Usage: ./gtv.sh screensaver on|off" ;;
  esac
}

glass() {
  require_device
  local apk; apk="$(glass_apk)"
  local keep=1; [[ "${1:-}" == --replace ]] && keep=0
  KEEP_STOCK=$keep HOME_ACTIVITY="$GLASS_PKG/.HomeActivity" launcher "$apk"
  sh_ pm grant "$GLASS_PKG" android.permission.ACCESS_COARSE_LOCATION >/dev/null 2>&1 || true
  enable_home_keeper
  # Now-playing widget (Spotify etc.): lets Glass read media sessions. No notifications are read.
  sh_ cmd notification allow_listener "$GLASS_PKG/$GLASS_PKG.MediaListener" >/dev/null 2>&1 || true
  screensaver on
  reapply_config
  apply_pending
  # Lets the launcher read a wallpaper pushed with `./gtv.sh wallpaper`.
  sh_ pm grant "$GLASS_PKG" android.permission.READ_MEDIA_IMAGES >/dev/null 2>&1 \
    || sh_ pm grant "$GLASS_PKG" android.permission.READ_EXTERNAL_STORAGE >/dev/null 2>&1 || true
  ok "Glass Launcher is your home screen. Change the look with the palette icon,"
  ok "or use your own photo: ./gtv.sh wallpaper <photo.jpg>"
}

wallpaper() {
  local img="${1:-}"
  [[ -n "$img" ]] || die "Usage: ./gtv.sh wallpaper <photo.jpg|png> | --remove"
  require_device
  local pics=/sdcard/Pictures/glass-wallpaper.jpg
  local own="/sdcard/Android/data/$GLASS_PKG/files/wallpaper.jpg"
  if [[ "$img" == --remove ]]; then
    sh_ rm -f "$pics" "$own" >/dev/null 2>&1 || true
    ok "Custom wallpaper removed"
  else
    img="$(find_file "$img")" || die "Image not found: $1 (looked here, in Downloads and Pictures)"
    info "Sending $(basename "$img") to the TV"
    if (( DRY_RUN )); then printf '    [dry-run] adb push %s %s\n' "$img" "$pics"
    else
      adb_ push "$img" "$pics" >/dev/null || die "Could not copy the image to the TV"
      # Also into the app's own folder (readable without any permission).
      sh_ mkdir -p "$(dirname "$own")" >/dev/null 2>&1 || true
      sh_ cp "$pics" "$own" >/dev/null 2>&1 || true
    fi
    sh_ pm grant "$GLASS_PKG" android.permission.READ_MEDIA_IMAGES >/dev/null 2>&1 \
      || sh_ pm grant "$GLASS_PKG" android.permission.READ_EXTERNAL_STORAGE >/dev/null 2>&1 || true
    ok "Wallpaper set (Style: Photo). The glass now frosts your photo."
  fi
  sh_ am force-stop "$GLASS_PKG" >/dev/null 2>&1 || true
  sh_ am start -a android.intent.action.MAIN -c android.intent.category.HOME >/dev/null 2>&1 || true
}

# --------------------------------------------------------------- prayer ----
# Tiny JSON helpers (no jq on a stock Termux / macOS).
json_num() { grep -o "\"$1\":[ ]*-\?[0-9.]*" | head -n1 | sed 's/.*:[ ]*//'; }
json_str() { grep -o "\"$1\":[ ]*\"[^\"]*\"" | head -n1 | sed 's/.*:[ ]*"//; s/"$//'; }
# Town or city at LAT LNG (OpenStreetMap Nominatim), or nothing when offline.
place_name() {
  command -v curl >/dev/null || return 0
  local j k v
  j="$(curl -fsS --max-time 15 -A "gtv-debloat-google-tv" \
    "https://nominatim.openstreetmap.org/reverse?format=json&zoom=12&lat=$1&lon=$2" 2>/dev/null || true)"
  for k in city town suburb municipality county village; do
    v="$(json_str "$k" <<<"$j")"
    [[ -n "$v" ]] && { echo "$v"; return 0; }
  done
}
urlencode() { local s="$1" out="" c i; for ((i = 0; i < ${#s}; i++)); do c="${s:i:1}"
  case "$c" in [a-zA-Z0-9.~_-]) out+="$c" ;; ' ') out+="%20" ;; *) out+="$(printf '%%%02X' "'$c")" ;; esac; done; echo "$out"; }

# Sends settings to Glass Launcher on the TV (it applies them instantly).
glass_installed() { q_ pm list packages "$GLASS_PKG" | grep -qxF "package:$GLASS_PKG"; }

PENDING_FILE="$ROOT/.glass-pending"

# Sends settings to Glass Launcher. If it isn't installed yet, saves them and
# returns 1; `glass` applies saved settings right after installing.
glass_config() {
  if (( ! DRY_RUN )) && ! glass_installed; then
    printf '%q ' "$@" >> "$PENDING_FILE"; echo >> "$PENDING_FILE"
    return 1
  fi
  local args="" k v out
  local -a saved_args=("$@")
  while (( $# )); do
    k="$1" v="$2"; shift 2
    case "$k" in
      lat|lng) args+=" --ef $k $v" ;;
      *) args+=" --es $k $(printf '%q' "$v")" ;;
    esac
  done
  out="$(sh_ "am start -n $GLASS_PKG/.HomeActivity -a io.github.debloatgtv.glass.CONFIG$args" 2>&1 || true)"
  if [[ "$out" == *Error* ]]; then warn "Glass Launcher didn't accept the settings: ${out##*Error: }"; return 2; fi
  remember_config "${saved_args[@]}"
  return 0
}

# Settings sent to Glass, so they survive a reinstall (CI builds are signed with a
# fresh key each time, so an update means uninstall + install, which wipes app data).
CONFIG_FILE="$ROOT/.glass-config"
remember_config() {
  (( DRY_RUN )) && return 0
  local k v tmp
  while (( $# >= 2 )); do
    k="$1" v="$2"; shift 2
    tmp="$(grep -v "^$k	" "$CONFIG_FILE" 2>/dev/null || true)"
    printf '%s\n%s\t%s\n' "$tmp" "$k" "$v" | grep -v '^$' > "$CONFIG_FILE"
  done
}

reapply_config() {
  [[ -s "$CONFIG_FILE" ]] || return 0
  local -a args=()
  local k v
  while IFS=$'\t' read -r k v; do
    [[ -n "$k" ]] && args+=("$k" "$v")
  done < "$CONFIG_FILE"
  (( ${#args[@]} )) || return 0
  glass_config "${args[@]}" >/dev/null 2>&1 && ok "Restored your Glass settings (prayer location, Google Home, suggestions)"
  return 0
}

# Settings saved before Glass was installed.
apply_pending() {
  [[ -s "$PENDING_FILE" ]] || return 0
  glass_installed || return 0
  local line todo; todo="$(cat "$PENDING_FILE")"; rm -f "$PENDING_FILE"
  while IFS= read -r line; do
    [[ -n "$line" ]] && { eval "glass_config $line" || true; }
  done <<<"$todo"
  ok "Applied your saved settings (prayer location, Google Home, suggestions)"
}

not_yet() {
  ok "$1 saved. The Glass home screen isn't installed yet:"
  ok "choose g in the menu (or ./gtv.sh glass) and it will be applied automatically."
}

prayer() {
  local where="" method="" asr="" zone="" lang="" adjust="" name=""
  while (( $# )); do
    case "$1" in
      --method) method="$2"; shift 2 ;;
      --asr) asr="$2"; shift 2 ;;
      --zone) zone="$2"; shift 2 ;;
      --lang) lang="$2"; shift 2 ;;
      --adjust) adjust="$2"; shift 2 ;;
      --name) name="$2"; shift 2 ;;
      *) where="${where:+$where }$1"; shift ;;
    esac
  done
  [[ -n "$where$method$asr$zone$lang$adjust" ]] || die 'Usage: ./gtv.sh prayer <gps | "City name" | LAT,LNG> [options]
       --zone WLY01        JAKIM zone (Malaysia; normally found automatically)
       --method jakim|muis|kemenag|mwl|isna|egypt|makkah|karachi|turkey|...  (default: auto)
       --asr shafi|hanafi  --lang ms|en  --adjust fajr=+2,isha=-1  --name "Label"'
  require_device

  local lat="" lng="" tz=""
  if [[ "$where" == gps ]]; then
    (( IS_ISH )) && die "iSH can't read the iPhone's GPS. Type your town instead, e.g.: gtv prayer \"Shah Alam\""
    command -v termux-location >/dev/null \
      || die "GPS needs Termux:API: install the Termux:API app, then run: pkg install termux-api"
    info "Getting your phone's location (allow Location for Termux:API)"
    local j; j="$(termux-location -p gps -r once 2>/dev/null || termux-location -p network -r once 2>/dev/null || true)"
    lat="$(json_num latitude <<<"$j")"; lng="$(json_num longitude <<<"$j")"
    [[ -n "$lat" && -n "$lng" ]] || die "Could not read the phone's location. Is Location turned on?"
  elif [[ "$where" =~ ^(-?[0-9]+\.?[0-9]*)[,\ ]+(-?[0-9]+\.?[0-9]*)$ ]]; then
    lat="${BASH_REMATCH[1]}"; lng="${BASH_REMATCH[2]}"
  elif [[ -n "$where" ]]; then
    command -v curl >/dev/null || die "curl not found (Termux: pkg install curl)"
    info "Looking up \"$where\""
    local j; j="$(curl -fsS --max-time 20 "https://geocoding-api.open-meteo.com/v1/search?count=1&name=$(urlencode "$where")" || true)"
    lat="$(json_num latitude <<<"$j")"; lng="$(json_num longitude <<<"$j")"; tz="$(json_str timezone <<<"$j")"
    [[ -n "$lat" ]] || die "Place not found: $where (try a bigger nearby town, or LAT,LNG)"
    local found country; found="$(json_str name <<<"$j")"; country="$(json_str country <<<"$j")"
    name="${name:-$found}"
    ok "Found $found${country:+, $country} ($lat, $lng)"
  fi

  # Coordinates only: name the place (shown on the prayer card) from OpenStreetMap.
  if [[ -n "$lat" && -z "$name" ]]; then
    name="$(place_name "$lat" "$lng")"
    [[ -n "$name" ]] && ok "Location: $name" || name="My location"
  fi

  # Time zone of the place (to check the TV's), when the lookup didn't give one.
  if [[ -n "$lat" && -z "$tz" ]] && command -v curl >/dev/null; then
    tz="$(curl -fsS --max-time 15 "https://api.open-meteo.com/v1/forecast?latitude=$lat&longitude=$lng&timezone=auto" 2>/dev/null \
      | json_str timezone || true)"
  fi

  local -a cfg=()
  [[ -n "$lat" ]] && cfg+=(lat "$lat" lng "$lng" city "${name:-$where}")
  [[ -n "$method" ]] && cfg+=(method "$method")
  [[ -n "$asr" ]] && cfg+=(asr "$asr")
  [[ -n "$zone" ]] && cfg+=(zone "$zone")
  [[ -n "$lang" ]] && cfg+=(lang "$lang")
  [[ -n "$adjust" ]] && cfg+=(adjust "$adjust")
  local rc=0; glass_config "${cfg[@]}" || rc=$?
  case $rc in
    0) ok "Prayer settings sent to Glass Launcher" ;;
    1) not_yet "Prayer location" ;;
  esac

  # Accuracy checks: the TV's clock and time zone must be right for the times to be right.
  local tv_tz tv_now my_now
  tv_tz="$(q_ getprop persist.sys.timezone)"
  if [[ -n "$tz" && -n "$tv_tz" && "$tz" != "$tv_tz" ]]; then
    warn "TV time zone is $tv_tz but ${name:-this location} is in $tz."
    warn "Fix it on the TV: Settings > System > Date & time > Time zone (or turn on automatic)."
  fi
  if [[ -z "$tz" && -n "$lng" ]]; then
    # Offline sanity check: solar time zone ~ longitude / 15.
    local z h; z="$(q_ date +%z 2>/dev/null)"
    if [[ "$z" =~ ^([+-])([0-9]{2})([0-9]{2})$ ]]; then
      h=$(( 10#${BASH_REMATCH[2]} * 60 + 10#${BASH_REMATCH[3]} )); [[ "${BASH_REMATCH[1]}" == - ]] && h=$(( -h ))
      if awk -v h="$h" -v l="$lng" 'BEGIN { d = h / 60 - l / 15; exit !(d > 2.5 || d < -2.5) }'; then
        warn "TV time zone (UTC$z${tv_tz:+, $tv_tz}) doesn't fit this location."
        warn "Fix it on the TV: Settings > System > Date & time > Time zone (or turn on automatic)."
      fi
    fi
  fi
  tv_now="$(q_ date +%s 2>/dev/null || echo 0)"; my_now="$(date +%s)"
  if [[ "$tv_now" =~ ^[0-9]+$ ]] && (( tv_now > 0 )); then
    local skew=$(( tv_now > my_now ? tv_now - my_now : my_now - tv_now ))
    if (( skew > 90 )); then
      warn "TV clock is $((skew / 60)) min off. Turn on Settings > System > Date & time > Automatic."
    else
      ok "TV clock is correct${tv_tz:+ (time zone $tv_tz)}"
    fi
  fi
  ok "Malaysia: official JAKIM zone times are downloaded automatically. Elsewhere: calculated offline."
}

# ----------------------------------------------------------- google home ----
google_home() {
  require_device
  local all; all="$(installed_packages)"
  info "Checking what Google Home control needs"
  local p missing=0
  # katniss = Assistant, mediashell = Chromecast built-in, dreamx = Home panel + Ambient mode.
  for p in com.google.android.katniss com.google.android.apps.mediashell com.google.android.apps.tv.dreamx; do
    if grep -qxF "$p" <<<"$all"; then ok "$p present"
    else
      warn "$p was removed (aggressive debloat). Restoring it."
      if sh_ cmd package install-existing --user 0 "$p" >/dev/null 2>&1; then ok "restored $p"
      else warn "could not restore $p"; missing=1; fi
    fi
  done

  info "Looking for the Google TV Home panel"
  local -a panels=()
  local dump; dump="$(q_ dumpsys package 2>/dev/null | tr -d '\000' || true)"
  mapfile -t panels <<<"$(printf '%s\n' "$dump" \
    | grep -oE '[a-z][a-z0-9_.]*/[A-Za-z0-9_.$]*(HomePanel|SmartHome|HomeControl|Dashboard)[A-Za-z0-9_.$]*' \
    | grep -E '^com\.google\.' | grep -vE 'Provider|Handler|Receiver|Service|Privacy' | sort -u || true)"
  [[ -z "${panels[0]:-}" ]] && panels=()
  local pick="" c
  # Google TV's smart home panel (seen on Xiaomi / Chromecast Google TV).
  for c in "${panels[@]}"; do [[ "$c" == *SmartHomeMainActivity ]] && { pick="$c"; break; }; done
  if [[ -n "$pick" ]]; then
    :
  elif (( ${#panels[@]} == 1 )); then
    pick="${panels[0]}"
  elif (( ${#panels[@]} > 1 )); then
    local i; for i in "${!panels[@]}"; do printf '    %d) %s\n' $((i + 1)) "${panels[$i]}"; done
    read -r -p "Which one opens the Home panel? (number, Enter to skip): " i || true
    [[ "$i" =~ ^[0-9]+$ ]] && (( i >= 1 && i <= ${#panels[@]} )) && pick="${panels[$((i - 1))]}"
  fi
  if [[ -n "$pick" ]]; then
    glass_config homePanel "$pick" || not_yet "Google Home button setting"
    ok "Google Home button opens $pick"
  else
    glass_config homePanel "" || true
    ok "No separate Home panel app found: the Google Home button starts Google Assistant."
  fi
  echo
  ok "Ways to control your Google Home devices from the TV:"
  echo "    - Google Home button on the Glass home screen (Assistant: \"turn off the lights\")"
  echo "    - Press the mic button on the remote and ask Google"
  echo "    - Long-press HOME for the Home panel (Google TV 12+; needs the stock launcher enabled)"
  (( missing )) && warn "Some Google parts could not be restored; run ./gtv.sh restore if voice control fails."
  return 0
}

suggestions() {
  local mode="${1:-}"
  [[ "$mode" =~ ^(on|off|reset)$ ]] || die "Usage: ./gtv.sh suggestions on|off|reset"
  require_device
  if ! glass_config suggestions "$mode"; then not_yet "Suggestions setting"; return 0; fi
  ok "Suggested apps: $mode"
}

find_file() {
  local f="$1" base dir d
  [[ -f "$f" ]] && { echo "$f"; return; }
  base="$(basename "$f")"; dir="$(dirname "$f")"
  for d in "$dir" "$HOME/storage/downloads" "$HOME/storage/pictures" /sdcard/Download /sdcard/Pictures /mnt \
           "$HOME/Downloads" "$HOME/Pictures"; do
    [[ -d "$d" ]] || continue
    [[ -f "$d/$base" ]] && { echo "$d/$base"; return; }
    # iPhone often saves "photo.jpg" as "photo.jpg.JPG", and letter case may differ.
    local hit; hit="$(match_name "$d" "$base")" && { echo "$hit"; return; }
  done
  return 1
}

# A file in DIR named NAME ignoring case, or NAME plus an extra extension (NAME.JPG).
match_name() {
  local dir="$1" want c n
  want="$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]')"
  for c in "$dir"/*; do
    [[ -f "$c" ]] || continue
    n="$(basename "$c" | tr '[:upper:]' '[:lower:]')"
    if [[ "$n" == "$want" || ( "$n" == "$want".* && "${n#"$want".}" != *.* ) ]]; then
      echo "$c"; return 0
    fi
  done
  return 1
}

# Apps that can grab the HOME button before Android's default home app:
# accessibility services such as Button Mapper or a launcher's "override home".
check_home_overrides() {
  local want="${1:-}" svcs svc pkg found=0 name="${1:-your launcher}"
  [[ "$want" == "$GLASS_PKG" ]] && return 0   # `glass` sets up the HOME takeover itself
  [[ "$want" == "$GLASS_PKG" ]] && name="Glass Launcher"
  svcs="$(q_ settings get secure enabled_accessibility_services 2>/dev/null || true)"
  [[ -z "$svcs" || "$svcs" == null ]] && return 0
  local IFS=:
  for svc in $svcs; do
    pkg="${svc%%/*}"
    [[ -z "$pkg" || "$pkg" == "$want" || "$pkg" == "$GLASS_PKG" ]] && continue
    case "$pkg" in
      com.google.android.marvin.talkback|com.android.talkback) continue ;;
      flar2.homebutton)
        warn "Button Mapper is active: if it remaps HOME, set Home > Single tap > Launch app > $name." ;;
      com.spocky.projengmenu)
        warn "Projectivy Launcher is active: turn off its 'Override home button / launcher' setting." ;;
      *)
        warn "$pkg runs as an accessibility service and may catch the HOME button." ;;
    esac
    found=1
  done
  (( found )) && warn "If HOME still opens another launcher, change the app(s) above (TV Settings > Accessibility)."
  return 0
}

launcher() {
  local target="${1:-}"
  [[ -n "$target" ]] || die "Usage: ./gtv.sh launcher <launcher.apk | package.name>"
  require_device
  (( DRY_RUN )) || ensure_backup

  local pkg="$target"
  if [[ "$target" == *.apk ]]; then
    target="$(find_apk "$target")" || die "APK not found: $1 (looked here and in Downloads)"
    info "Installing $(basename "$target") on the TV"
    local before; before="$(installed_packages)"
    if (( DRY_RUN )); then printf '    [dry-run] adb install -r %s\n' "$target"
    else install_apk "$target"; fi
    # Package name: from aapt if available, otherwise whatever is new on the TV
    # (aapt usually isn't installed on a phone).
    # Known component (e.g. Glass): no need to guess the package.
    [[ -n "${HOME_ACTIVITY:-}" ]] && pkg="${HOME_ACTIVITY%%/*}" || pkg=""
    [[ -z "$pkg" ]] && pkg="$(aapt dump badging "$target" 2>/dev/null | sed -n "s/^package: name='\([^']*\)'.*/\1/p" || true)"
    if [[ -z "$pkg" ]] && (( ! DRY_RUN )); then
      local p
      for p in $(installed_packages); do
        grep -qxF "$p" <<<"$before" || { pkg="$p"; break; }
      done
    fi
    if [[ -z "$pkg" ]]; then
      if (( DRY_RUN )); then pkg="<launcher>"
      else read -r -p "Package name of the launcher you just installed: " pkg; fi
    fi
  fi
  is_protected "$pkg" && [[ ! " ${STOCK_LAUNCHERS[*]} " == *" $pkg "* ]] && die "$pkg is not a launcher"

  local activity="${HOME_ACTIVITY:-}"
  [[ -n "$activity" ]] || activity="$(home_activity_of "$pkg")"
  [[ -n "$activity" || $DRY_RUN == 1 ]] || die "$pkg is not installed or has no HOME activity"

  info "Setting $pkg as the home screen"
  if ! sh_ cmd package set-home-activity "${activity:-$pkg}" >/dev/null 2>&1; then
    warn "set-home-activity unsupported; you will be asked to pick a home app after the next step"
  fi

  if [[ "${KEEP_STOCK:-0}" == 1 ]]; then
    ok "Stock launcher kept enabled (long-press HOME still opens the Google Home panel)."
    [[ "$pkg" == "$GLASS_PKG" ]] || warn "If HOME still opens Google TV, turn on the launcher's own 'override home' option."
    check_home_overrides "$pkg"
    return 0
  fi
  info "Disabling the stock launcher(s) so HOME goes to the new one"
  local s installed; installed="$(installed_packages)"
  for s in "${STOCK_LAUNCHERS[@]}"; do
    [[ "$s" == "$pkg" ]] && continue
    if grep -qxF "$s" <<<"$installed"; then
      sh_ pm disable-user --user 0 "$s" >/dev/null && ok "disabled $s"
    fi
  done
  check_home_overrides "$pkg"
  info "Done. Press HOME on the remote. Undo with: ./gtv.sh launcher-reset"
}

launcher_reset() {
  require_device
  info "Re-enabling stock launcher(s)"
  local s all; all="$(installed_for_any)"
  for s in "${STOCK_LAUNCHERS[@]}"; do
    grep -qxF "$s" <<<"$all" || continue
    sh_ pm enable "$s" >/dev/null 2>&1 && ok "enabled $s" || true
    local act; act="$(home_activity_of "$s")"
    [[ -n "$act" ]] && sh_ cmd package set-home-activity "$act" >/dev/null 2>&1 || true
  done
  restore_home_keeper
  info "Done. Press HOME on the remote."
}

# --------------------------------------------------------------- restore ----
restore() {
  local which="${1:-original}"
  local dir="$BACKUPS/$which"
  [[ -d "$dir" ]] || die "No backup '$which' in ${BACKUPS#"$ROOT"/}/ (try: ./gtv.sh backups)"
  require_device
  info "Restoring from ${dir#"$ROOT"/} ($(cat "$dir/device.txt" 2>/dev/null))"
  confirm "Reinstall every removed app and reset tweaked settings?" || die "Aborted."

  local now p n=0; now="$(installed_packages)"
  while read -r p; do
    [[ -z "$p" ]] && continue
    if ! grep -qxF "$p" <<<"$now"; then
      sh_ cmd package install-existing --user 0 "$p" >/dev/null 2>&1 \
        || sh_ pm install-existing --user 0 "$p" >/dev/null 2>&1 \
        || { warn "could not restore $p"; continue; }
      ok "restored $p"; n=$((n + 1))
    fi
  done < "$dir/packages.txt"

  # Re-enable anything we disabled that wasn't disabled at backup time.
  local disabled_now; disabled_now="$(q_ pm list packages -d | sed 's/^package://')"
  for p in $disabled_now; do
    grep -qxF "$p" "$dir/disabled.txt" || { sh_ pm enable "$p" >/dev/null 2>&1 && ok "re-enabled $p"; n=$((n + 1)); }
  done

  local ns k v
  while read -r ns k v; do
    if [[ "$v" == null ]]; then sh_ settings delete "$ns" "$k" >/dev/null
    else sh_ settings put "$ns" "$k" "$v"; fi
  done < "$dir/settings.txt"
  ok "settings restored"

  local home; home="$(cat "$dir/home.txt" 2>/dev/null || true)"
  [[ "$home" == */* ]] && sh_ cmd package set-home-activity "$home" >/dev/null 2>&1 || true

  info "Restored $n package(s). Reboot recommended: ./gtv.sh reboot"
}

# ---------------------------------------------------------------- status ----
status() {
  require_device
  info "Device"
  printf '    %-14s %s\n' Model "$(q_ getprop ro.product.model)" \
    Android "$(q_ getprop ro.build.version.release) (SDK $(q_ getprop ro.build.version.sdk))" \
    Packages "$(installed_packages | wc -l | tr -d ' ') installed"
  info "Memory"
  q_ cat /proc/meminfo | awk '/MemTotal|MemAvailable/ {printf "    %-14s %d MB\n", $1, $2/1024}'
  info "Animations"
  printf '    %s / %s / %s\n' "$(q_ settings get global window_animation_scale)" \
    "$(q_ settings get global transition_animation_scale)" "$(q_ settings get global animator_duration_scale)"
  info "Home app"
  printf '    %s\n' "$(q_ cmd package resolve-activity --brief -c android.intent.category.HOME -a android.intent.action.MAIN | tail -n1)"
  info "HOME button overrides"
  local before_warn; before_warn="$(check_home_overrides "" 2>&1)"
  if [[ -n "$before_warn" ]]; then printf '%s\n' "$before_warn"; else ok "none"; fi
  info "Removed apps that came back"
  local back; back="$(came_back)"
  if [[ -n "$back" ]]; then
    local -a b; mapfile -t b <<<"$back"; printf '    %s\n' "${b[@]}"; warn "Run: gtv recheck"
  else ok "none"; fi
  info "Bloat still installed"
  local installed f p any=0; installed="$(installed_packages)"
  for f in safe recommended aggressive; do
    while read -r p; do
      grep -qxF "$p" <<<"$installed" && { printf '    [%s] %s\n' "$f" "$p"; any=1; }
    done <<<"$(read_list "$LISTS/$f.txt")"
  done
  (( any )) || ok "none"
  info "Top memory users"
  q_ dumpsys meminfo 2>/dev/null | awk '/Total PSS by process/{f=1;next} f&&NF==0{exit} f' | head -n 8 | sed 's/^ */    /' || true
}

# Remove apps you installed yourself (Play Store / sideloaded). System apps go
# through `debloat` instead, which keeps them restorable.
uninstall_apps() {
  (( $# )) || die "Usage: ./gtv.sh uninstall <package> [package...]   (find names with: ./gtv.sh packages)"
  require_device
  local p out installed system
  installed="$(installed_packages)"
  system="$(q_ pm list packages -s | sed 's/^package://')"
  for p in "$@"; do
    if is_protected "$p" || [[ "$p" == "$GLASS_PKG" ]]; then warn "Not removing $p (needed by the TV or Glass)"; continue; fi
    if ! grep -qxF "$p" <<<"$installed"; then ok "$p is not installed (already removed)"; continue; fi
    if grep -qxF "$p" <<<"$system"; then
      # Preinstalled: remove for this user only (like debloat), so `restore` can bring it back.
      (( DRY_RUN )) || ensure_backup
      out="$(sh_ pm uninstall -k --user 0 "$p" 2>&1 || true)"
      if (( DRY_RUN )) || [[ "$out" == *Success* ]]; then ok "removed $p (preinstalled; ./gtv.sh restore brings it back)"; note_removed "$p"
      else
        out="$(sh_ pm disable-user --user 0 "$p" 2>&1 || true)"
        if [[ "$out" == *disabled* ]]; then ok "disabled $p"; else warn "$p: ${out:-failed}"; fi
      fi
      continue
    fi
    if (( DRY_RUN )); then printf '    [dry-run] adb uninstall %s\n' "$p"; continue; fi
    out="$(adb_ uninstall "$p" 2>&1 || true)"
    if [[ "$out" == *Success* ]]; then ok "removed $p"; note_removed "$p"
    else warn "$p: ${out:-failed}"; fi
  done
}

# Friendly names for package names (adb can't read app labels).
declare -A APP_NAMES=(
  [com.amazon.amazonvideo.livingroom]="Prime Video"   [com.android.tv.settings]="Settings"
  [com.android.vending]="Google Play Store"           [com.cybercat.adbappcontrol.tv]="ADB AppControl"
  [com.disney.disneyplus]="Disney+"                   [com.google.android.youtube.tv]="YouTube"
  [com.google.android.youtube.tvmusic]="YouTube Music" [com.google.android.youtube.tvkids]="YouTube Kids"
  [com.mitv.gallery]="Gallery (Xiaomi)"              [com.mitv.livetv]="Live TV (Xiaomi)"
  [com.mitv.tvhome.atv]="PatchWall"                   [com.mitv.tvhome.mitvplus]="Xiaomi TV+"
  [com.netflix.ninja]="Netflix"                       [com.spotify.tv.android]="Spotify"
  [com.tcl.browser]="BrowseHere (browser)"            [com.vuclip.viu.tv]="Viu"
  [com.xiaomi.mitv.mediaexplorer]="Media Explorer (USB player)"
  [com.xiaomi.mitv.smartshare]="Screen mirroring (Miracast)"
  [com.xiaomi.mitv.tvmanager]="TV Manager"            [flar2.homebutton]="Button Mapper"
  [com.spocky.projengmenu]="Projectivy Launcher"      [org.videolan.vlc]="VLC"
  [com.plexapp.android]="Plex"                        [com.niklabs.pp]="Perfect Player"                        [com.google.android.videos]="Google TV (Play Movies)"
)
# Worth a warning before removing.
declare -A APP_NOTES=(
  [com.mitv.livetv]="shows the HDMI inputs: keep it"
  [com.xiaomi.mitv.smartshare]="needed to mirror a phone screen"
  [flar2.homebutton]="your remote button shortcuts"
)

# Numbered list of home-screen apps; pick numbers to remove.
apps() {
  require_device
  local out system p
  out="$(q_ cmd package query-activities --brief -a android.intent.action.MAIN \
         -c android.intent.category.LEANBACK_LAUNCHER 2>/dev/null || true)"
  if [[ -z "$(grep -oE '[a-z][a-zA-Z0-9_.]*/' <<<"$out" | head -n1 || true)" ]]; then
    out="$(q_ dumpsys package 2>/dev/null | tr -d '\000' | grep -B3 'android.intent.category.LEANBACK_LAUNCHER' || true)"
  fi
  system="$(q_ pm list packages -s | sed 's/^package://')"
  local -a list=()
  for p in $(grep -oE '[a-z][a-zA-Z0-9_]*(\.[a-zA-Z0-9_]+)+/' <<<"$out" | tr -d / | sort -u); do
    [[ "$p" == "$GLASS_PKG" ]] && continue
    list+=("$p")
  done
  (( ${#list[@]} )) || die "Couldn't list the TV's apps."

  info "Apps on your TV"
  local i n=0 name tag
  for i in "${!list[@]}"; do
    p="${list[$i]}"; name="${APP_NAMES[$p]:-$p}"
    if is_protected "$p"; then tag="keep (needed)"
    elif grep -qxF "$p" <<<"$system"; then tag="preinstalled"
    else tag="yours"; fi
    printf '  %2d) %s  [%s]\n' $((i + 1)) "$name" "$tag"
    [[ -n "${APP_NOTES[$p]:-}" ]] && printf '      ! %s\n' "${APP_NOTES[$p]}"
    n=$((n + 1))
  done
  [[ -t 0 ]] || return 0

  local picks
  echo
  read -r -p "Numbers to remove (e.g. 1 4 7), Enter = cancel: " picks || return 0
  [[ -n "$picks" ]] || return 0
  local -a chosen=()
  for i in ${picks//,/ }; do
    if [[ "$i" =~ ^[0-9]+$ ]] && (( i >= 1 && i <= n )); then
      p="${list[$((i - 1))]}"
      if is_protected "$p"; then warn "Skipping ${APP_NAMES[$p]:-$p} (the TV needs it)"; else chosen+=("$p"); fi
    else
      warn "Ignoring '$i' (not a number from the list)"
    fi
  done
  (( ${#chosen[@]} )) || return 0
  info "Will remove:"
  for p in "${chosen[@]}"; do printf '    %s\n' "${APP_NAMES[$p]:-$p}"; done
  confirm "Remove these ${#chosen[@]} app(s)? Preinstalled ones can be brought back with 'Undo everything'." || return 0
  uninstall_apps "${chosen[@]}"
}

# Open an app's Play Store page on the TV, so it is installed only when you press Install.
# gtv get <app name or package>: open the app's Play Store page (or a search) on the TV.
get_app() {
  local q="$*" key p
  [[ -n "$q" ]] || die "Usage: gtv get <app name>     e.g.  gtv get appletv   gtv get \"disney plus\"   gtv get com.niklabs.pp"
  # Known apps by name (letters and numbers only, so "Apple TV+", "apple-tv" and "appletv" all match).
  key="$(tr '[:upper:]' '[:lower:]' <<<"$q" | tr -cd 'a-z0-9.')"
  p=""
  case "$key" in
    appletv|apple|appletvplus)             p=com.apple.atve.androidtv.appletv ;;
    spotify)                               p=com.spotify.tv.android ;;
    netflix)                               p=com.netflix.ninja ;;
    youtube)                               p=com.google.android.youtube.tv ;;
    youtubemusic)                          p=com.google.android.youtube.tvmusic ;;
    disney|disneyplus|disneyhotstar)       p=com.disney.disneyplus ;;
    prime|primevideo|amazonprimevideo)     p=com.amazon.amazonvideo.livingroom ;;
    plex)                                  p=com.plexapp.android ;;
    vlc)                                   p=org.videolan.vlc ;;
    kodi)                                  p=org.xbmc.kodi ;;
    viu)                                   p=com.vuclip.viu ;;
    perfect|perfectplayer)                 p=com.niklabs.pp ;;
    *.*) [[ "$q" != *" "* ]] && p="$q" ;;   # looks like a package name
  esac
  require_device
  if [[ -n "$p" ]]; then
    if grep -qxF "$p" <<<"$(installed_packages)"; then ok "${APP_NAMES[$p]:-$p} is already installed"; return 0; fi
    sh_ am start -a android.intent.action.VIEW -d "market://details?id=$p" >/dev/null
    ok "Play Store opened on the TV: press Install with the remote"
  else
    # Any other name: search the Play Store for it.
    sh_ am start -a android.intent.action.VIEW -d "'market://search?q=$(urlencode "$q")&c=apps'" >/dev/null
    ok "Play Store opened on the TV, searching for \"$q\": pick the app and press Install"
  fi
}

packages() {
  require_device
  if [[ -n "${1:-}" ]]; then installed_packages | grep -i -- "$1" || true; else installed_packages; fi
}

# ------------------------------------------------------------------ menu ----
# Number-driven menu: easy to use from a phone keyboard in Termux.
menu() {
  local choice ip code apk p i cur
  local -a apks
  while true; do
    cur="not connected"
    [[ -s "$DEVICE_FILE" ]] && cur="$(cat "$DEVICE_FILE")"
    [[ -n "$SERIAL" ]] && cur="$SERIAL"
    printf '\n%sDebloat Google TV%s   TV: %s\n' "$C_B" "$C_0" "$cur"
    printf '  %s\n' \
      "1) Connect to TV" \
      "2) Pair TV (Google TV 12+ wireless debugging)" \
      "3) Make it fast (backup + recommended debloat + speed tweaks)" \
      "4) Debloat only (choose level)" \
      "5) Speed tweaks only" \
      "d) Check my setup (run this if something fails)" \
      "g) Glass home screen (frosted-glass launcher)" \
      "w) Glass wallpaper from a photo" \
      "p) Prayer times location" \
      "h) Google Home control" \
      "u) Remove apps (pick by number)" \
      "a) Get an app by name (opens the Play Store on the TV)" \
      "i) Install an app (APK file, link, or nuvio)" \
      "b) Bring back removed apps" \
      "6) Other launcher (APK or package)" \
      "7) Bring back stock home screen" \
      "8) Status" \
      "9) Undo everything" \
      "r) Reboot TV" \
      "0) Exit"
    read -r -p "Choose: " choice || return 0
    case "$choice" in
      1) read -r -p "TV IP address (TV: Settings > Network; Enter = back): " ip
         [[ -z "$ip" ]] && continue
         if ( connect_tv "$ip" ); then SERIAL="$(cat "$DEVICE_FILE")"; ok "Connected to $SERIAL"; fi ;;
      2) read -r -p "IP:PORT under 'Pair device with pairing code' (Enter = back): " ip
         [[ -z "$ip" ]] && continue
         read -r -p "6-digit code: " code
         ( pair_tv "$ip" "$code" ) || continue
         read -r -p "IP:PORT shown on the Wireless debugging screen: " ip
         if ( connect_tv "$ip" ); then SERIAL="$(cat "$DEVICE_FILE")"; ok "Connected to $SERIAL"; fi ;;
      3) ( debloat recommended && tweaks ) || true ;;
      4) echo "  a) safe   b) recommended   c) aggressive (no voice search/casting)   x) Xiaomi extras   d) custom"
         read -r -p "Level: " p
         case "$p" in a) p=safe ;; b) p=recommended ;; c) p=aggressive ;; x) p=xiaomi ;; d) p=custom ;; *) continue ;; esac
         ( debloat "$p" ) || true ;;
      5) read -r -p "Animation speed: 0 = off, 0.5 = fast (default), 1 = normal: " p
         ( tweaks "${p:-0.5}" ) || true ;;
      6) mapfile -t apks <<<"$(downloaded_apks)"
         [[ -z "${apks[0]:-}" ]] && apks=()
         if (( ${#apks[@]} )); then
           echo "APKs in Downloads:"
           for i in "${!apks[@]}"; do printf '  %d) %s\n' $((i + 1)) "$(basename "${apks[$i]}")"; done
         fi
         read -r -p "Number from the list, an APK path, or an installed package name: " apk
         if [[ "$apk" =~ ^[0-9]+$ ]] && (( apk >= 1 && apk <= ${#apks[@]} )); then apk="${apks[$((apk - 1))]}"; fi
         [[ -n "$apk" ]] && { ( launcher "$apk" ) || true; } ;;
      d|D) ( doctor ) || true ;;
      g|G) ( glass ) || true ;;
      p|P) echo "  Type 'gps' for this phone's location, a city (e.g. Shah Alam), or LAT,LNG"
           read -r -p "Location: " p
           [[ -n "$p" ]] && { ( prayer "$p" ) || true; } ;;
      h|H) ( google_home ) || true ;;
      u|U) ( apps ) || true ;;
      a|A) read -r -p "App name, e.g. appletv, disney plus, spotify (Enter = back): " p
           [[ -n "$p" ]] && { ( get_app "$p" ) || true; } ;;
      i|I) read -r -p "APK file name, https link, or nuvio (Enter = back): " p
           [[ -n "$p" ]] && { ( install_app "$p" ) || true; } ;;
      b|B) ( bring_back ) || true ;;
      w|W) read -r -p "Photo file name in Downloads/Pictures (or full path), or 'remove': " p
           [[ "$p" == remove ]] && p=--remove
           [[ -n "$p" ]] && { ( wallpaper "$p" ) || true; } ;;
      7) ( launcher_reset ) || true ;;
      8) ( status ) || true ;;
      9) ( restore ) || true ;;
      r|R) ( reboot_tv ) || true ;;
      0|q|Q) return 0 ;;
      *) warn "Unknown choice '$choice'" ;;
    esac
  done
}

# Pre-flight check: is this device ready to set up the TV? Prints a fix for every problem.
doctor() {
  local bad=0 v state addr
  local ok_=$'  \e[32m✔\e[0m' no_=$'  \e[31m✘\e[0m'
  [[ -t 1 ]] || { ok_='  [ok]'; no_='  [!!]'; }
  info "Checking your setup"

  local where="a computer"
  (( IS_TERMUX )) && where="an Android phone (Termux)"
  (( IS_ISH )) && where="an iPhone/iPad (iSH)"
  echo "$ok_ Running on $where, bash $BASH_VERSION"

  if command -v adb >/dev/null; then
    echo "$ok_ adb is installed ($(adb version 2>/dev/null | head -n1 | awk '{print $NF}'))"
  else
    echo "$no_ adb is missing."
    if (( IS_TERMUX )); then echo "      Fix: pkg install android-tools   (or: bash setup-phone.sh)"
    elif (( IS_ISH )); then echo "      Fix: apk add android-tools   (or: sh setup-ios.sh)"
    else echo "      Fix: install Android platform-tools and add it to PATH (see docs/INSTALL-LAPTOP.md)"; fi
    bad=$((bad + 1))
  fi

  if command -v curl >/dev/null; then
    echo "$ok_ curl is installed"
    if curl -fsSL --max-time 20 -r 0-0 -o /dev/null "$GLASS_URL" 2>/dev/null; then
      echo "$ok_ Internet works and Glass Launcher can be downloaded"
    else
      echo "$no_ Cannot download Glass Launcher from GitHub: check this device's internet (Wi-Fi, VPN, DNS)."
      bad=$((bad + 1))
    fi
  else
    echo "$no_ curl is missing. Fix: $( (( IS_TERMUX )) && echo 'pkg install curl' || { (( IS_ISH )) && echo 'apk add curl' || echo 'install curl'; } )"
    bad=$((bad + 1))
  fi

  if ! command -v adb >/dev/null; then
    echo; warn "Fix the problem above, then run: gtv doctor"; return 1
  fi

  addr="$SERIAL"
  [[ -z "$addr" && -s "$DEVICE_FILE" ]] && addr="$(cat "$DEVICE_FILE")"
  if [[ -z "$addr" ]]; then
    echo "$no_ No TV chosen yet."
    echo "      Fix: turn on debugging on the TV (docs/TV-SETUP.md), then run: gtv   and choose 1 (or 2 on Google TV 12+)"
    bad=$((bad + 1))
  else
    SERIAL="$addr"
    is_ip "$SERIAL" && [[ "$SERIAL" != *:* ]] && SERIAL="$SERIAL:5555"
    is_ip "$SERIAL" && adb connect "$SERIAL" >/dev/null 2>&1 || true
    state="$(adb_ get-state 2>&1 || true)"
    case "$state" in
      device)
        echo "$ok_ TV connected ($SERIAL)"
        v="$(q_ getprop ro.product.model 2>/dev/null || true)"
        echo "$ok_ $(q_ getprop ro.product.manufacturer 2>/dev/null) ${v:-TV}, Android $(q_ getprop ro.build.version.release 2>/dev/null)"
        if glass_installed 2>/dev/null; then
          echo "$ok_ Glass Launcher is installed"
          if home_takeover_on; then
            echo "$ok_ HOME takeover is on (the HOME button and a restart open Glass)"
          else
            echo "$no_ HOME takeover is OFF, so the TV opens its old home screen."
            echo "      Fix: run menu g (or: gtv glass) once more, then restart the TV (menu r)."
            bad=$((bad + 1))
          fi
        else
          echo "  - Glass Launcher not installed yet (menu g)"
        fi
        ;;
      *unauthorized*)
        echo "$no_ The TV has not allowed this device."
        echo "      Fix: look at the TV screen and choose Allow on the 'Allow USB debugging?' prompt (tick 'Always allow')."
        bad=$((bad + 1)) ;;
      *offline*)
        echo "$no_ The TV is 'offline' (stale connection)."
        echo "      Fix: run: adb disconnect   then connect again (menu 1). If it stays offline, restart the TV."
        bad=$((bad + 1)) ;;
      *)
        echo "$no_ Cannot reach the TV at $SERIAL."
        echo "      - TV on and awake? Same Wi-Fi as this device? The TV's IP can change: check Settings > Network."
        echo "      - Hotel, office or guest Wi-Fi often blocks devices from reaching each other. Use home Wi-Fi, a travel router or a phone hotspot."
        echo "      - Google TV 12+: Developer options > Wireless debugging must be ON; pair again (menu 2) if it was off."
        (( IS_ISH )) && echo "      - iPhone/iPad: Settings > Privacy & Security > Local Network > turn iSH on."
        bad=$((bad + 1)) ;;
    esac
  fi

  echo
  if (( bad == 0 )); then ok "Everything looks good."; else warn "$bad problem(s) found. Fix them, then run: gtv doctor"; return 1; fi
}

usage() {
  cat <<EOF
gtv.sh — make Android TV / Google TV fast again (all changes reversible)

Usage: ./gtv.sh                      (interactive menu - easiest on a phone)
       ./gtv.sh [-s SERIAL|IP] [-n] [-y] <command> [args]

Options
  -s SERIAL|IP   Target device (an IP like 192.168.1.50 auto-connects on :5555)
  -n             Dry run: show what would happen, change nothing
  -y             Don't ask for confirmation

Commands
  menu                   Interactive numbered menu (default with no command)
  doctor                 Check that this device and the TV are ready (run this first)
  connect <IP[:PORT]>    Connect to the TV over Wi-Fi and remember it
  pair <IP:PORT> <CODE>  Pair using Wireless debugging (Google TV / Android 11+)
  all [profile]          backup + debloat + tweaks (default profile: recommended)
  debloat [profile]      Remove bloat: safe | recommended | aggressive | xiaomi | custom | <file>
  tweaks [0|0.5|1]       Speed tweaks; arg = animation scale (default 0.5, 0 = off)
  glass [--replace]      Redesign: install the frosted-glass home screen (Glass Launcher)
                         --replace also disables the stock launcher (if HOME ignores Glass)
  prayer <gps|city|lat,lng> [opts]  Prayer times location (JAKIM official in Malaysia)
  google-home            Set up Google Home control (Assistant + Home panel)
  suggestions on|off|reset  App icons for popular apps you haven't installed
  wallpaper <img|--remove>  Use your own photo behind the glass
  launcher <apk|pkg>     Use any other launcher instead
  launcher-reset         Go back to the stock Google TV / Android TV home screen
  backup                 Snapshot packages + settings (done automatically before changes)
  backups                List backups
  restore [name]         Undo everything (default: 'original' = state before first run)
  status                 Device info, memory, remaining bloat, apps that came back
  recheck                Remove again any removed app that came back (after updates/reboots)
  bring-back [pkg...]    Bring back apps gtv removed (numbered picker without arguments)
  screensaver on|off     Glass StandBy clock screensaver (clock + next prayer)
  packages [filter]      List installed packages
  apps                   Numbered list of home-screen apps; pick numbers to remove
  get <app name>         Open the app's Play Store page on the TV: gtv get appletv | gtv get "disney plus"
                         (any name works: unknown ones open a Play Store search)
  install <apk|link|nuvio|github:OWNER/REPO>
                         Install an APK file, a download link, or the newest release of a GitHub project
  uninstall <pkg>...     Remove apps (preinstalled ones reversibly, like debloat)
  awake [never|<hours>|reset]  Show or change when the TV goes to sleep (e.g. it sleeps while music plays)
  reboot                 Reboot the TV
EOF
}

# ------------------------------------------------------------------ main ----
while getopts ":s:nyh" opt; do
  case "$opt" in
    s) SERIAL="$OPTARG" ;;
    n) DRY_RUN=1 ;;
    y) ASSUME_YES=1 ;;
    h) usage; exit 0 ;;
    *) usage; exit 1 ;;
  esac
done
shift $((OPTIND - 1))

if [[ $# -eq 0 && -t 0 ]]; then cmd=menu; else cmd="${1:-help}"; shift || true; fi
case "$cmd" in
  menu)           menu ;;
  doctor)         doctor ;;
  connect)        require_adb; connect_tv "${1:-}"; ok "Connected to $SERIAL (remembered for next time)" ;;
  pair)           pair_tv "$@" ;;
  all)            debloat "${1:-recommended}"; tweaks ;;
  debloat)        debloat "$@" ;;
  tweaks)         tweaks "$@" ;;
  glass)          glass "$@" ;;
  prayer)         prayer "$@" ;;
  google-home)    google_home ;;
  suggestions)    suggestions "$@" ;;
  wallpaper)      wallpaper "$@" ;;
  launcher)       launcher "$@" ;;
  launcher-reset) launcher_reset ;;
  backup)         backup ;;
  backups)        found=0
                  for d in "$BACKUPS"/*/; do
                    [[ -d "$d" && ! -L "${d%/}" ]] && { basename "$d"; found=1; }
                  done
                  (( found )) || echo "(none)" ;;
  restore)        restore "$@" ;;
  status)         status ;;
  packages)       packages "$@" ;;
  uninstall)      uninstall_apps "$@" ;;
  apps)           apps ;;
  get)            get_app "$@" ;;
  install)        install_app "$@" ;;
  awake)          awake "$@" ;;
  recheck)        recheck ;;
  bring-back)     bring_back "$@" ;;
  screensaver)    screensaver "$@" ;;
  reboot)         reboot_tv ;;
  help|-h|--help) usage ;;
  *)              usage; exit 1 ;;
esac
