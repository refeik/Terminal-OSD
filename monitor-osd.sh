#!/usr/bin/env bash
# monitor-osd - control monitor settings over DDC/CI (TUI + CLI). User docs: README.md
#
# Design notes
#  - A "monitor" is an index into the M_* arrays and CUR is the active one. ddcutil is
#    always addressed with --bus (skips its slow bus scan), never --display.
#  - `ddcutil detect` is slow, so its result is cached in $CACHE_DIR/scan and reused
#    while the set of connected DRM connectors (EDID checksums) is unchanged.
#  - Capabilities strings come in several shapes and are often wrong: see parse_caps
#    and the per-monitor override file ($CONF_DIR/<key>.conf).
#  - Discrete features (inputs, presets) are staged in the TUI: arrows pick, Enter sends.
#  - Range changes are coalesced: the UI updates at once, setvcp is sent once the key
#    repeat pauses.
#  - Exit codes: 0 ok, 1 error, 2 bad usage / monitor selection, 3 no controllable display.

set -uo pipefail

# ----------------------------------------------------------------- globals
CONF_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/monitor-osd"
CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/monitor-osd"
LOCK_FILE="${XDG_RUNTIME_DIR:-/tmp}/monitor-osd.lock"
DDC_SLEEP="${MONITOR_OSD_SLEEP:-0.5}"
DDC_CMD="ddcutil"           # becomes "sudo ddcutil" when only sudo can reach the bus
SHOW_RAW=0                  # 1 = also list every VCP code the monitor reports
FORCE_REFRESH=0             # 1 = ignore the scan and capabilities caches
QUIET=0 NOTIFY=0 ALL=0
SELECTOR=""                 # --monitor value
CUR=0                       # index of the active monitor
EOL=$'\e[K\n'

# Monitors (all indexed alike)
declare -a M_KIND=() M_NUM=() M_BUS=() M_CONN=() M_MFG=() M_MODEL=() M_SER=()
declare -a M_MON=() M_KEY=() M_BL=() M_NAME=()
declare -A M_SPEC=()

# Per-monitor caches, keyed "<mon>" or "<mon>:<code>"
declare -A CAPS_STR CAPS_CODES CAPS_NAME CAPS_VALS CAPS_MCCS CAPS_LOADED
declare -A OV_VALS OV_LABEL OV_SLEEP OV_SAVE
declare -A R_TYPE R_CUR R_MAX       # last parsed getvcp output, keyed by code

# ----------------------------------------------------------------- colours
if [[ -t 1 ]]; then
    C0=$'\e[0m'  C_DIM=$'\e[2m'     C_BOLD=$'\e[1m'
    C_CYN=$'\e[36m' C_YEL=$'\e[33m' C_GRN=$'\e[32m'
    C_RED=$'\e[31m' C_MAG=$'\e[35m' C_SEL=$'\e[30;46m'
else
    C0='' C_DIM='' C_BOLD='' C_CYN='' C_YEL='' C_GRN='' C_RED='' C_MAG='' C_SEL=''
fi

have()   { command -v "$1" >/dev/null 2>&1; }
notify() { (( NOTIFY )) && have notify-send && notify-send -a monitor-osd -t 2500 "Monitor OSD" "$*" >/dev/null 2>&1; return 0; }
err()    { printf '%serror:%s %s\n' "$C_RED" "$C0" "$*" >&2; notify "$*"; }
warn()   { printf '%swarn:%s %s\n'  "$C_YEL" "$C0" "$*" >&2; }
ok()     { (( QUIET )) || printf '%s%s%s\n' "$C_GRN" "$*" "$C0"; notify "$*"; }
say()    { (( QUIET )) || printf '%s\n' "$*"; }
die()    { err "$*"; exit 1; }
die_rc() { local rc=$1; shift; err "$*"; exit "$rc"; }

# trim / norm return through REPLY to avoid subshells.
trim() { REPLY=${1#"${1%%[![:space:]]*}"}; REPLY=${REPLY%"${REPLY##*[![:space:]]}"}; }
norm() { local s=${1,,}; REPLY=${s//[^a-z0-9]/}; }

# -------------------------------------------------------------- VCP catalog
# "HEXCODE|Name|kind". Only "action" is consumed (write-only, never read); real kinds
# (range / discrete) come from what the monitor answers.
FEATURES=(
    "10|Brightness|range"
    "12|Contrast|range"
    "87|Sharpness|range"
    "62|Volume|range"
    "8D|Mute|discrete"
    "60|Input Source|discrete"
    "14|Color Preset|discrete"
    "DC|Display Mode|discrete"
    "16|Red Gain|range"
    "18|Green Gain|range"
    "1A|Blue Gain|range"
    "6C|Red Black Level|range"
    "6E|Green Black Level|range"
    "70|Blue Black Level|range"
    "D6|Power Mode|discrete"
    "CA|OSD Control|discrete"
    "04|Restore Factory Defaults|action"
    "05|Restore Brightness/Contrast|action"
    "08|Restore Color Defaults|action"
)

# Read-only or informational codes hidden unless --raw.
IGNORE_CODES=" 02 03 52 B6 C8 DF "

# Label lookup for values the capabilities string does not name, and the option
# list of features whose capabilities carry none (never for 60: inputs vary too much).
# Format: "<code>:<hexvalue>=Label"
DISCRETE_MAP=(
    "60:01=VGA-1"   "60:02=VGA-2"   "60:03=DVI-1"  "60:04=DVI-2"
    "60:05=Composite-1" "60:06=Composite-2" "60:07=S-Video-1" "60:08=S-Video-2"
    "60:0F=DisplayPort-1" "60:10=DisplayPort-2"
    "60:11=HDMI-1"  "60:12=HDMI-2"
    "60:1B=USB-C-1" "60:1C=USB-C-2" "60:1D=USB-C-3" "60:1E=USB-C-4"
    "8D:01=Muted"   "8D:02=Unmuted"
    "14:01=sRGB"    "14:02=Native"  "14:03=4000K" "14:04=5000K" "14:05=6500K"
    "14:06=7500K"   "14:07=8200K"   "14:08=9300K" "14:09=10000K" "14:0A=11500K"
    "14:0B=User-1"  "14:0C=User-2"  "14:0D=User-3"
    "DC:00=Standard" "DC:01=Productivity" "DC:02=Mixed" "DC:03=Movie"
    "DC:04=User-defined" "DC:05=Games" "DC:06=Sports" "DC:07=Professional"
    "DC:0B=Reading"
    "D6:01=On" "D6:02=Standby" "D6:03=Suspend" "D6:04=SoftOff" "D6:05=HardOff"
    "CA:01=OsdDisabled" "CA:02=OsdEnabled"
)

# catalog_lookup <code> -> CAT_NAME, CAT_KIND ; status 1 if not in the catalog
catalog_lookup() {
    local c=${1^^} f rest
    for f in "${FEATURES[@]}"; do
        if [[ ${f%%|*} == "$c" ]]; then
            rest=${f#*|}; CAT_NAME=${rest%%|*}; CAT_KIND=${rest#*|}
            return 0
        fi
    done
    return 1
}

# feature_name <code> -> REPLY (catalog, then capabilities name, then VCP_0xNN)
feature_name() {
    local c=${1^^}
    if catalog_lookup "$c"; then REPLY=$CAT_NAME
    else REPLY=${CAPS_NAME["$CUR:$c"]:-VCP_0x$c}; fi
}

# resolve_code <name|hex> -> CODE (uppercase hex); status 1 if unknown
resolve_code() {
    local q=$1 f c n
    if [[ $q =~ ^(0[xX])?[0-9a-fA-F]{1,2}$ ]]; then
        printf -v CODE '%02X' "0x${q#0[xX]}"; return 0
    fi
    norm "$q"; local nq=$REPLY
    case $nq in
        input|source)  CODE=60; return 0 ;;
        bright|bl)     CODE=10; return 0 ;;
        vol)           CODE=62; return 0 ;;
    esac
    for f in "${FEATURES[@]}"; do
        c=${f%%|*}; n=${f#*|}; norm "${n%%|*}"
        [[ $REPLY == "$nq" ]] && { CODE=$c; return 0; }
    done
    load_caps
    for c in ${CAPS_CODES[$CUR]:-}; do
        norm "${CAPS_NAME["$CUR:$c"]:-}"
        [[ -n $REPLY && $REPLY == "$nq" ]] && { CODE=$c; return 0; }
    done
    return 1
}

# ----------------------------------------------------------- monitor discovery

mfg_name() {   # PnP id -> REPLY
    case ${1^^} in
        ACR) REPLY=Acer ;;    AOC) REPLY=AOC ;;      AUS|ACI) REPLY=ASUS ;;
        BNQ) REPLY=BenQ ;;    DEL) REPLY=Dell ;;     GBT) REPLY=Gigabyte ;;
        GSM) REPLY=LG ;;      HWP|HPN) REPLY=HP ;;   IVM) REPLY=Iiyama ;;
        LEN) REPLY=Lenovo ;;  MSI) REPLY=MSI ;;      NEC) REPLY=NEC ;;
        PHL) REPLY=Philips ;; SAM) REPLY=Samsung ;;  SNY) REPLY=Sony ;;
        VSC) REPLY=ViewSonic ;;
        *)   REPLY=$1 ;;
    esac
}

# Connector directory name (e.g. card0-DP-1) that owns I2C bus $1.
find_connector_by_bus() {
    local d
    for d in /sys/class/drm/card*-*/; do
        [[ -e ${d}ddc && $(readlink -f "${d}ddc") == */i2c-$1 ]] || continue
        REPLY=${d%/}; REPLY=${REPLY##*/}; return 0
    done
    return 1
}

# EDID -> REPLY like '23.8" 1920x1080@60Hz, 2020'; status 1 if unreadable.
edid_specs() {   # <connector>
    local f=/sys/class/drm/$1/edid
    [[ -n $1 && -r $f ]] || return 1
    local -a e
    read -ra e <<<"$(od -An -v -tu1 -w128 -N128 "$f" 2>/dev/null)"
    (( ${#e[@]} >= 128 )) || return 1
    local -a parts=()
    local w=${e[21]} h=${e[22]} pclk hact hblk vact vblk tot
    if (( w > 0 && h > 0 )) && have awk; then
        parts+=("$(awk -v w="$w" -v h="$h" 'BEGIN { printf "%.1f\"", sqrt(w*w + h*h) / 2.54 }')")
    fi
    # First detailed timing descriptor (byte 54) is the preferred / native mode.
    pclk=$(( e[54] + 256 * e[55] ))
    if (( pclk > 0 )); then
        hact=$(( e[56] + ((e[58] & 240) << 4) )); hblk=$(( e[57] + ((e[58] & 15) << 8) ))
        vact=$(( e[59] + ((e[61] & 240) << 4) )); vblk=$(( e[60] + ((e[61] & 15) << 8) ))
        tot=$(( (hact + hblk) * (vact + vblk) ))
        if (( tot > 0 && hact > 0 )); then
            parts+=("${hact}x${vact}@$(( (pclk * 10000 + tot / 2) / tot ))Hz")
        fi
    fi
    (( e[17] > 0 && e[16] != 255 )) && parts+=("$(( 1990 + e[17] ))")
    printf -v REPLY '%s, ' "${parts[@]}"; REPLY=${REPLY%, }
    [[ -n $REPLY ]]
}

monitor_spec() {   # <idx> -> REPLY (cached)
    local i=$1 s=""
    if [[ -z ${M_SPEC[$i]+x} ]]; then
        if [[ ${M_KIND[$i]} == backlight ]]; then
            s="sysfs backlight"
        else
            mfg_name "${M_MFG[$i]}"; s=$REPLY
            edid_specs "${M_CONN[$i]}" && s+="${s:+, }$REPLY"
        fi
        M_SPEC[$i]=$s
    fi
    REPLY=${M_SPEC[$i]}
}

# add_ddc_monitor <display-num> <bus> <connector> <"MFG:Model:Serial">
add_ddc_monitor() {
    local num=$1 bus=$2 conn=$3 mon=$4 mfg="" model="" ser="" rest k
    if [[ $mon == *:*:* ]]; then
        mfg=${mon%%:*}; rest=${mon#*:}; model=${rest%:*}; ser=${rest##*:}
    else
        model=$mon
    fi
    trim "$model"; model=$REPLY
    trim "$ser";   ser=$REPLY
    [[ -n $bus ]] || return 0
    for k in "${M_BUS[@]:-}"; do [[ $k == "$bus" ]] && return 0; done   # same bus listed twice
    if [[ -z $conn ]] && find_connector_by_bus "$bus"; then conn=$REPLY; fi
    M_KIND+=(ddc); M_NUM+=("$num"); M_BUS+=("$bus"); M_CONN+=("$conn")
    M_MFG+=("$mfg"); M_MODEL+=("$model"); M_SER+=("$ser"); M_MON+=("$mon")
    M_NAME+=("${model:-Unknown monitor}"); M_BL+=("")
}

add_backlight_monitors() {
    local d
    for d in /sys/class/backlight/*/; do
        [[ -r ${d}brightness && -r ${d}max_brightness ]] || continue
        d=${d%/}
        M_KIND+=(backlight); M_NUM+=(""); M_BUS+=(""); M_CONN+=(""); M_MFG+=("")
        M_MODEL+=("${d##*/}"); M_SER+=(""); M_MON+=(""); M_BL+=("$d")
        M_NAME+=("Built-in panel (${d##*/})")
        return 0
    done
}

# Stable per-monitor key (cache and override file names); duplicates get the connector.
assign_keys() {
    local i k j dup
    M_KEY=()
    for i in "${!M_KIND[@]}"; do
        k="${M_MFG[$i]}-${M_MODEL[$i]}-${M_SER[$i]}"
        [[ ${M_KIND[$i]} == backlight ]] && k="backlight-${M_MODEL[$i]}"
        k=${k//[^A-Za-z0-9._-]/_}
        dup=0
        for j in "${M_KEY[@]:-}"; do [[ $j == "$k" ]] && dup=1; done
        (( dup )) && k+="-${M_CONN[$i]#card*-}"
        M_KEY+=("${k//[^A-Za-z0-9._-]/_}")
    done
}

reset_monitors() {
    M_KIND=(); M_NUM=(); M_BUS=(); M_CONN=(); M_MFG=(); M_MODEL=(); M_SER=()
    M_MON=(); M_KEY=(); M_BL=(); M_NAME=(); M_SPEC=()
}

parse_detect() {   # <ddcutil detect --brief output>
    local line num="" bus="" conn="" mon=""
    local re_disp='^Display[[:space:]]+([0-9]+)'
    local re_bus='I2C bus:[[:space:]]*/dev/i2c-([0-9]+)'
    local re_conn='DRM[_ ]connector:[[:space:]]*([^[:space:]]+)'
    local re_mon='Monitor:[[:space:]]*(.*)$'
    while IFS= read -r line; do
        if [[ $line =~ $re_disp ]]; then
            [[ -n $num ]] && add_ddc_monitor "$num" "$bus" "$conn" "$mon"
            num=${BASH_REMATCH[1]}; bus=""; conn=""; mon=""
        elif [[ $line =~ ^[^[:space:]] ]]; then
            # "Invalid display" / "Phantom display" blocks must not leak into the last valid one.
            [[ -n $num ]] && add_ddc_monitor "$num" "$bus" "$conn" "$mon"
            num=""
        elif [[ -n $num ]]; then
            [[ $line =~ $re_bus  ]] && bus=${BASH_REMATCH[1]}
            [[ $line =~ $re_conn ]] && conn=${BASH_REMATCH[1]}
            [[ $line =~ $re_mon  ]] && mon=${BASH_REMATCH[1]}
        fi
    done <<<"$1"
    [[ -n $num ]] && add_ddc_monitor "$num" "$bus" "$conn" "$mon"
    (( ${#M_KIND[@]} > 0 ))
}

detect_displays() {
    have ddcutil || return 1
    local raw raw2
    raw=$(ddcutil detect --brief 2>/dev/null)
    if ! grep -qE '^Display +[0-9]+' <<<"$raw" && have sudo; then
        raw2=$(sudo -n ddcutil detect --brief 2>/dev/null)
        if grep -qE '^Display +[0-9]+' <<<"$raw2"; then
            raw=$raw2; DDC_CMD="sudo ddcutil"
            warn "Using 'sudo ddcutil'. Run --setup to fix permissions so sudo isn't needed."
        fi
    fi
    parse_detect "$raw"
}

# One line per connected DRM connector: path + EDID checksum. Changes on hotplug.
drm_signature() {
    local d s sig=""
    for d in /sys/class/drm/card*-*/; do
        [[ -r ${d}status ]] || continue
        read -r s <"${d}status"
        [[ $s == connected ]] || continue
        sig+="${d%/}:$(cksum <"${d}edid" 2>/dev/null) "
    done
    printf '%s' "$sig"
}

read_scan_cache() {
    local f="$CACHE_DIR/scan" sig line num bus conn mon
    [[ -r $f ]] || return 1
    sig=$(drm_signature); [[ -n $sig ]] || return 1
    while IFS= read -r line; do
        case $line in
            '#sig '*) [[ ${line#'#sig '} == "$sig" ]] || return 1 ;;
            '#cmd '*) DDC_CMD=${line#'#cmd '} ;;
            ''|'#'*) ;;
            *)
                IFS='|' read -r num bus conn mon <<<"$line"
                [[ -e /dev/i2c-$bus ]] || return 1
                add_ddc_monitor "$num" "$bus" "$conn" "$mon" ;;
        esac
    done <"$f"
    (( ${#M_KIND[@]} > 0 ))
}

write_scan_cache() {
    local sig i f="$CACHE_DIR/scan"
    sig=$(drm_signature); [[ -n $sig ]] || return 0
    mkdir -p "$CACHE_DIR" 2>/dev/null || return 0
    {
        printf '#sig %s\n#cmd %s\n' "$sig" "$DDC_CMD"
        for i in "${!M_KIND[@]}"; do
            printf '%s|%s|%s|%s\n' "${M_NUM[$i]}" "${M_BUS[$i]}" "${M_CONN[$i]}" "${M_MON[$i]}"
        done
    } >"$f.$$" 2>/dev/null && mv -f "$f.$$" "$f"
}

discover_monitors() {
    reset_monitors
    if have ddcutil; then
        if (( FORCE_REFRESH )) || ! read_scan_cache; then
            reset_monitors; DDC_CMD="ddcutil"
            detect_displays && write_scan_cache
        fi
    fi
    add_backlight_monitors
    (( ${#M_KIND[@]} > 0 )) || die_rc 3 "No controllable display found.

  Checklist:
    1. Install ddcutil:   sudo dnf install ddcutil          (Fedora)
                          sudo apt install ddcutil           (Debian/Ubuntu)
                          sudo pacman -S ddcutil             (Arch)
    2. Load i2c module:   sudo modprobe i2c-dev
    3. Persist module:    echo i2c-dev | sudo tee /etc/modules-load.d/i2c-dev.conf
    4. Fix permissions:   sudo usermod -aG i2c \"\$USER\"  && re-login
    5. Verify:            ddcutil detect
    6. Enable DDC/CI in the monitor's own OSD menu.
    (If the monitor is on another input right now, it may not answer DDC.)

  Run '$0 --setup' for step-by-step instructions."
    assign_keys
}

# ------------------------------------------------------- monitor selection

saved_monitor() {   # -> REPLY = saved key
    local a b
    [[ -r $CONF_DIR/config ]] || return 1
    while IFS='=' read -r a b; do
        [[ $a == monitor && -n $b ]] && { REPLY=$b; return 0; }
    done <"$CONF_DIR/config"
    return 1
}
save_monitor() {
    mkdir -p "$CONF_DIR" 2>/dev/null || return 0
    printf 'monitor=%s\n' "${M_KEY[$CUR]}" >"$CONF_DIR/config" 2>/dev/null
    return 0
}

find_key() {   # <key> -> IDX
    local i
    for i in "${!M_KEY[@]}"; do [[ ${M_KEY[$i]} == "$1" ]] && { IDX=$i; return 0; }; done
    return 1
}

# find_monitor <number|text> -> CUR ; 1 = no match, 2 = several match
find_monitor() {
    local sel=$1 i hay n=${#M_KIND[@]}
    local -a hits=()
    if [[ $sel =~ ^[0-9]+$ ]]; then
        (( 10#$sel >= 1 && 10#$sel <= n )) || return 1
        CUR=$(( 10#$sel - 1 )); return 0
    fi
    sel=${sel,,}
    for i in "${!M_KIND[@]}"; do
        hay="${M_CONN[$i]} ${M_MFG[$i]} ${M_NAME[$i]} ${M_SER[$i]} ${M_KEY[$i]}"
        [[ ${hay,,} == *"$sel"* ]] && hits+=("$i")
    done
    (( ${#hits[@]} == 0 )) && return 1
    (( ${#hits[@]} > 1 )) && return 2
    CUR=${hits[0]}
}

print_monitor_list() {
    local i conn
    printf '%s %-4s %-28s %-12s %s%s\n' "$C_BOLD" "#" "MONITOR" "CONNECTOR" "SPECS" "$C0"
    for i in "${!M_KIND[@]}"; do
        monitor_spec "$i"
        conn=${M_CONN[$i]#card*-}
        printf ' %-4s %-28s %-12s %s\n' "$(( i + 1 ))" "${M_NAME[$i]}" "${conn:--}" "$REPLY"
    done
}

# Sets CUR. In TUI mode the caller shows a picker when this leaves several candidates.
choose_monitor() {
    local n=${#M_KIND[@]} rc
    CUR=0
    if [[ -n $SELECTOR ]]; then
        find_monitor "$SELECTOR"; rc=$?
        (( rc == 0 )) && return 0
        print_monitor_list >&2
        if (( rc == 1 )); then die_rc 2 "No monitor matches '$SELECTOR'."
        else die_rc 2 "'$SELECTOR' matches several monitors; use the number from the list."; fi
    fi
    (( n > 1 )) || return 0
    if saved_monitor && find_key "$REPLY"; then CUR=$IDX; return 0; fi
    [[ $ACTION == tui ]] && return 0
    print_monitor_list >&2
    die_rc 2 "Several monitors found; choose one with --monitor N (or --all), or pick one in the interactive mode once."
}

# for_targets <cmd...>: run on the chosen monitor, or on every monitor with --all.
for_targets() {
    local rc=0 i
    if (( ALL )); then
        for i in "${!M_KIND[@]}"; do
            CUR=$i
            (( ${#M_KIND[@]} > 1 )) && say "[${M_NAME[$i]}]"
            "$@" || rc=1
        done
    else
        "$@" || rc=1
    fi
    return $rc
}

# ----------------------------------------------------- capabilities + overrides

# Fills CAPS_* for CUR. Handles every shape ddcutil has printed:
#   Values (  parsed):          Values:                    Values: 0f (DP-1), 11 (HDMI-1)
#      0f: DisplayPort-1           0f: DisplayPort-1       Values (unparsed): 01 03
#      11: HDMI-1                  11: HDMI-1
parse_caps() {   # <raw>
    local line cur="" mode="" unp_for="" rest body hex lbl pair
    local re_feat='^[[:space:]]*Feature:[[:space:]]*([0-9A-Fa-f]{2})([[:space:]]*\((.*)\))?'
    local re_vals='^[[:space:]]*(Values|Presets)(.*)$'
    local re_line='^[[:space:]]*([0-9A-Fa-f]{2}):[[:space:]]*(.*)$'
    local re_mccs='^[[:space:]]*MCCS[[:space:]]+version:[[:space:]]*(.*)$'
    local re_inl='([0-9A-Fa-f]{2})[[:space:]]*\(([^)]*)\)(.*)'
    CAPS_CODES[$CUR]=""; CAPS_MCCS[$CUR]=""
    while IFS= read -r line; do
        if [[ $line =~ $re_feat ]]; then
            cur=${BASH_REMATCH[1]^^}; mode=""
            CAPS_CODES[$CUR]+="$cur "
            [[ -n ${BASH_REMATCH[3]} ]] && CAPS_NAME["$CUR:$cur"]=${BASH_REMATCH[3]}
        elif [[ $line =~ $re_mccs ]]; then
            CAPS_MCCS[$CUR]=${BASH_REMATCH[1]}
        elif [[ -n $cur && $line =~ $re_vals ]]; then
            rest=${BASH_REMATCH[2]}; body=${rest#*:}; trim "$body"; body=$REPLY
            mode=""
            if [[ $rest == *unparsed* ]]; then
                pair=""
                for hex in $body; do [[ $hex =~ ^[0-9A-Fa-f]{2}$ ]] && pair+="${hex^^}=;"; done
                CAPS_VALS["$CUR:$cur"]=${pair%;}; unp_for=$cur
            elif [[ $rest == *parsed* || -z $body ]]; then
                mode=vals
            elif [[ $body == *\(* ]]; then
                pair=""
                while [[ $body =~ $re_inl ]]; do
                    lbl=${BASH_REMATCH[2]}; trim "$lbl"
                    pair+="${BASH_REMATCH[1]^^}=${REPLY};"
                    body=${BASH_REMATCH[3]}
                done
                CAPS_VALS["$CUR:$cur"]=${pair%;}
            else
                pair=""
                for hex in $body; do [[ $hex =~ ^[0-9A-Fa-f]{2}$ ]] && pair+="${hex^^}=;"; done
                CAPS_VALS["$CUR:$cur"]=${pair%;}
            fi
        elif [[ $mode == vals && -n $cur && $line =~ $re_line ]]; then
            hex=${BASH_REMATCH[1]^^}; trim "${BASH_REMATCH[2]}"; lbl=$REPLY
            [[ ${lbl,,} == *unrecognized* || ${lbl,,} == *unknown* ]] && lbl=""
            if [[ $unp_for == "$cur" ]]; then CAPS_VALS["$CUR:$cur"]=""; unp_for=""; fi
            pair=${CAPS_VALS["$CUR:$cur"]:-}
            CAPS_VALS["$CUR:$cur"]="${pair:+$pair;}$hex=$lbl"
        fi
    done <<<"$1"
}

# Per-monitor overrides for monitors whose capabilities lie. Keys:
#   inputs=0f,11        values.XX=hex,hex     label.XX.HH=Name     sleep=1.0     save=1
load_overrides() {
    local f="$CONF_DIR/${M_KEY[$CUR]}.conf" line k v c
    [[ -r $f ]] || return 0
    while IFS= read -r line || [[ -n $line ]]; do
        line=${line%%#*}; [[ $line == *=* ]] || continue
        trim "${line%%=*}"; k=${REPLY,,}; trim "${line#*=}"; v=$REPLY
        case $k in
            inputs)     OV_VALS["$CUR:60"]=$v ;;
            values.??)  c=${k#values.}; OV_VALS["$CUR:${c^^}"]=$v ;;
            label.??.*) c=${k#label.}; c="${c%%.*}:${c#*.}"; OV_LABEL["$CUR:${c^^}"]=$v ;;
            sleep)      [[ $v =~ ^[0-9.]+$ ]] && OV_SLEEP[$CUR]=$v ;;
            save)       OV_SAVE[$CUR]=$v ;;
        esac
    done <"$f"
}

load_caps() {   # for CUR, once
    [[ -n ${CAPS_LOADED[$CUR]:-} ]] && return 0
    CAPS_LOADED[$CUR]=1
    load_overrides
    [[ ${M_KIND[$CUR]} == ddc ]] || return 0
    local f="$CACHE_DIR/${M_KEY[$CUR]}.caps" raw=""
    if (( ! FORCE_REFRESH )) && [[ -s $f ]]; then raw=$(<"$f"); fi
    if [[ $raw != *Feature:* ]]; then
        raw=$(ddcb capabilities)
        if [[ $raw == *Feature:* ]] && mkdir -p "$CACHE_DIR" 2>/dev/null; then
            printf '%s\n' "$raw" >"$f" 2>/dev/null
        fi
    fi
    CAPS_STR[$CUR]=$raw
    [[ $raw == *Feature:* ]] && parse_caps "$raw"
    return 0
}

# ----------------------------------------------------------------- backends

# Run ddcutil on the current monitor; retries once with a doubled sleep multiplier.
ddcb() {
    local m=${OV_SLEEP[$CUR]:-$DDC_SLEEP} out rc
    # shellcheck disable=SC2086
    out=$($DDC_CMD --bus "${M_BUS[$CUR]}" --sleep-multiplier "$m" "$@" 2>/dev/null); rc=$?
    if (( rc != 0 )) && [[ -z $out ]]; then
        m=$(awk -v m="$m" 'BEGIN { m *= 2; if (m > 2) m = 2; print m }')
        # shellcheck disable=SC2086
        out=$($DDC_CMD --bus "${M_BUS[$CUR]}" --sleep-multiplier "$m" "$@" 2>/dev/null); rc=$?
    fi
    [[ -n $out ]] && printf '%s\n' "$out"
    return $rc
}

# Parse `getvcp --brief` output into R_TYPE (C = range, NC = discrete), R_CUR, R_MAX.
parse_vcp() {
    local line code type f4 f5 v
    while IFS= read -r line; do
        [[ $line == "VCP "* ]] || continue
        read -r _ code type f4 f5 _ <<<"$line"
        code=${code^^}
        case $type in
            C)       R_TYPE[$code]=C; R_CUR[$code]=$f4; R_MAX[$code]=${f5:-0} ;;
            SNC|CNC) v=${f4#[xX]}
                     [[ $v =~ ^[0-9A-Fa-f]+$ ]] || continue
                     R_TYPE[$code]=NC; R_CUR[$code]=$(( 16#$v )); R_MAX[$code]=0 ;;
        esac
    done <<<"$1"
}

ddc_get() {   # <code> -> "type cur max"
    local out code=${1^^}
    out=$(ddcb --brief getvcp "$code") || [[ -n $out ]] || return 1
    R_TYPE=(); R_CUR=(); R_MAX=()
    parse_vcp "$out"
    [[ -n ${R_TYPE[$code]:-} ]] || return 1
    printf '%s %s %s\n' "${R_TYPE[$code]}" "${R_CUR[$code]}" "${R_MAX[$code]}"
}

ddc_set() {   # <code> <decimal value>
    ddcb --noverify setvcp "$1" "$2" >/dev/null || return 1
    [[ ${OV_SAVE[$CUR]:-} == 1 ]] && ddcb scs >/dev/null
    return 0
}

bl_get() {
    local cur max
    cur=$(<"${M_BL[$CUR]}/brightness"); max=$(<"${M_BL[$CUR]}/max_brightness")
    echo "C $(( cur * 100 / max )) 100"
}
bl_set() {
    local pct=$1 max target p=${M_BL[$CUR]}
    max=$(<"$p/max_brightness")
    target=$(( pct * max / 100 ))
    (( target < 1 )) && target=1
    if have brightnessctl && brightnessctl --quiet set "${pct}%" >/dev/null 2>&1; then return 0; fi
    if printf '%s' "$target" >"$p/brightness" 2>/dev/null; then return 0; fi
    have sudo && echo "$target" | sudo tee "$p/brightness" >/dev/null 2>&1
}

get_val() { if [[ ${M_KIND[$CUR]} == backlight ]]; then bl_get; else ddc_get "$1"; fi; }
set_val() { if [[ ${M_KIND[$CUR]} == backlight ]]; then bl_set "$2"; else ddc_set "$1" "$2"; fi; }

# ------------------------------------------------------- values and options

# value_label <code> <decimal> -> REPLY (override, capabilities, built-in map, then 0xNN)
value_label() {
    local code=${1^^} hex p
    local -a pairs=()
    printf -v hex '%02X' "$2"
    REPLY=${OV_LABEL["$CUR:$code:$hex"]:-}
    [[ -n $REPLY ]] && return 0
    IFS=';' read -ra pairs <<<"${CAPS_VALS["$CUR:$code"]:-}"
    for p in "${pairs[@]}"; do
        [[ ${p%%=*} == "$hex" && -n ${p#*=} ]] && { REPLY=${p#*=}; return 0; }
    done
    for p in "${DISCRETE_MAP[@]}"; do
        [[ $p == "$code:$hex="* ]] && { REPLY=${p#*=}; return 0; }
    done
    REPLY="0x$hex"
}

# build_options <code> <current-decimal|-1> -> REPLY "dec=label;dec=label"; OPT_IDX = index of current.
# Source order: override file, capabilities, built-in map (never for inputs).
build_options() {
    local code=$1 cur=$2 hex d m pair out="" n=0
    local -a hexes=() pairs=()
    OPT_IDX=-1
    if [[ -n ${OV_VALS["$CUR:$code"]:-} ]]; then
        IFS=, read -ra hexes <<<"${OV_VALS["$CUR:$code"]}"
    elif [[ -n ${CAPS_VALS["$CUR:$code"]:-} ]]; then
        IFS=';' read -ra pairs <<<"${CAPS_VALS["$CUR:$code"]}"
        for pair in "${pairs[@]}"; do hexes+=("${pair%%=*}"); done
    elif [[ $code != 60 ]]; then
        for m in "${DISCRETE_MAP[@]}"; do
            [[ $m == "$code:"* ]] || continue
            hex=${m#*:}; hexes+=("${hex%%=*}")
        done
    fi
    for hex in "${hexes[@]}"; do
        trim "$hex"; hex=${REPLY^^}; hex=${hex#0X}; hex=${hex#X}
        [[ $hex =~ ^[0-9A-F]{1,4}$ ]] || continue
        d=$(( 16#$hex ))
        value_label "$code" "$d"
        (( d == cur )) && OPT_IDX=$n
        out+="$d=$REPLY;"; n=$(( n + 1 ))
    done
    if (( cur >= 0 && OPT_IDX < 0 )); then
        value_label "$code" "$cur"; out+="$cur=$REPLY;"; OPT_IDX=$n
    fi
    REPLY=${out%;}
}

# resolve_value <code> <label> -> VALUE ; 1 = unknown, 2 = ambiguous. Sets OPT_LABELS and AMBIG.
# Matching ignores case/punctuation; dp -> DisplayPort, a bare "hdmi" works if only one HDMI exists.
resolve_value() {
    local code=$1 nw pair d lbl
    local -a o=() hits=()
    load_caps
    build_options "$code" -1
    IFS=';' read -ra o <<<"$REPLY"
    OPT_LABELS=""
    for pair in "${o[@]}"; do OPT_LABELS+="${OPT_LABELS:+ | }${pair#*=}"; done
    norm "$2"; nw=$REPLY
    [[ -n $nw ]] || return 1
    case $nw in dp|dp[0-9]*) nw=displayport${nw#dp} ;; esac
    for pair in "${o[@]}"; do
        d=${pair%%=*}; lbl=${pair#*=}; norm "$lbl"
        [[ $REPLY == "$nw" ]] && { VALUE=$d; return 0; }
        [[ $REPLY == "$nw"* ]] && hits+=("$pair")
    done
    AMBIG=""
    for pair in "${hits[@]}"; do AMBIG+="${AMBIG:+ | }${pair#*=}"; done
    (( ${#hits[@]} == 1 )) && { VALUE=${hits[0]%%=*}; return 0; }
    (( ${#hits[@]} > 1 )) && return 2
    return 1
}

# ------------------------------------------------------------ plain CLI

cmd_caps() {
    [[ ${M_KIND[$CUR]} == ddc ]] || { err "Capabilities need DDC/CI (this is a backlight panel)."; return 1; }
    load_caps
    [[ -n ${CAPS_STR[$CUR]:-} ]] || { err "No capabilities returned. Is DDC/CI enabled in the monitor OSD?"; return 1; }
    printf '%s\n' "${CAPS_STR[$CUR]}"
}

cmd_get() {   # <feature>
    resolve_code "$1" || { err "Unknown feature '$1'. Try a name from --info or a hex code like 0x10."; return 1; }
    local code=$CODE res type cur max
    feature_name "$code"; local name=$REPLY
    res=$(get_val "$code") || { err "Monitor did not answer for 0x$code. Is DDC/CI enabled in its OSD? Try: ddcutil getvcp $code"; return 1; }
    read -r type cur max <<<"$res"
    if [[ $type == NC ]]; then
        load_caps; value_label "$code" "$cur"
        printf '%s = %s  (0x%02X)\n' "$name" "$REPLY" "$cur"
    else
        printf '%s = %s%s\n' "$name" "$cur" "$( (( ${max:-0} > 0 )) && printf ' / %s' "$max" )"
    fi
}

cmd_set() {   # <feature> <value | +n | -n | label>
    resolve_code "$1" || { err "Unknown feature '$1'."; return 1; }
    local code=$CODE raw=$2 target res type cur max rc shown
    feature_name "$code"; local name=$REPLY

    if [[ $raw =~ ^[+-][0-9]+$ ]]; then
        res=$(get_val "$code") || { err "Cannot read the current $name for a relative change."; return 1; }
        read -r type cur max <<<"$res"
        target=$(( cur + raw ))
        (( target < 0 )) && target=0
        (( max > 0 && target > max )) && target=$max
    elif [[ $raw =~ ^[0-9]+$ ]]; then
        target=$(( 10#$raw ))
    elif [[ $raw =~ ^0[xX][0-9a-fA-F]+$ ]]; then
        target=$(( raw ))
    else
        resolve_value "$code" "$raw"; rc=$?
        case $rc in
            0) target=$VALUE ;;
            2) err "'$raw' is ambiguous for $name on ${M_NAME[$CUR]}: $AMBIG"; return 1 ;;
            *) err "'$raw' is not an option for $name on ${M_NAME[$CUR]}. Available: ${OPT_LABELS:-none reported; use a hex value or add 'inputs=' to the override file}"; return 1 ;;
        esac
    fi

    if [[ ${M_KIND[$CUR]} == backlight ]]; then
        (( target > 100 )) && target=100
        bl_set "$target" || { err "Could not set the backlight."; return 1; }
    else
        ddc_set "$code" "$target" || { err "setvcp failed for 0x$code = $target on ${M_NAME[$CUR]}."; return 1; }
    fi
    shown=$target
    load_caps
    if [[ -n ${CAPS_VALS["$CUR:$code"]:-}${OV_VALS["$CUR:$code"]:-} ]]; then
        value_label "$code" "$target"; shown=$REPLY
    fi
    ok "$name -> $shown"
}

cmd_inputs() {
    [[ ${M_KIND[$CUR]} == ddc ]] || { err "Inputs need DDC/CI (this is a backlight panel)."; return 1; }
    load_caps
    local res cur=-1 pair d
    local -a o=()
    if res=$(ddc_get 60); then read -r _ cur _ <<<"$res"; fi
    build_options 60 "$cur"
    IFS=';' read -ra o <<<"$REPLY"
    for pair in "${o[@]}"; do
        d=${pair%%=*}
        printf '  %-20s 0x%02X %s\n' "${pair#*=}" "$d" "$( (( d == cur )) && echo '*')"
    done
    [[ -n ${CAPS_VALS["$CUR:60"]:-}${OV_VALS["$CUR:60"]:-} ]] || \
        warn "The monitor reported no input list; add 'inputs=' to ${CONF_DIR}/${M_KEY[$CUR]}.conf (see README)."
}

cmd_info() {
    local conn=${M_CONN[$CUR]#card*-} i
    local -a o=()
    monitor_spec "$CUR"
    printf '%sMonitor%s   %s\n' "$C_BOLD" "$C0" "${M_NAME[$CUR]}"
    [[ -n $REPLY ]] && printf '  Specs      %s\n' "$REPLY"
    if [[ ${M_KIND[$CUR]} == ddc ]]; then
        printf '  Connector  %s   (I2C bus /dev/i2c-%s)\n' "${conn:--}" "${M_BUS[$CUR]}"
        [[ -n ${M_SER[$CUR]} ]] && printf '  Serial     %s\n' "${M_SER[$CUR]}"
    fi
    load_features
    [[ -n ${CAPS_MCCS[$CUR]:-} ]] && printf '  MCCS       %s\n' "${CAPS_MCCS[$CUR]}"
    printf '  Override   %s/%s.conf%s\n' "$CONF_DIR" "${M_KEY[$CUR]}" "$([[ -r $CONF_DIR/${M_KEY[$CUR]}.conf ]] || echo '  (not present)')"
    printf '\n%sSettings%s\n' "$C_BOLD" "$C0"
    (( ${#T_CODE[@]} )) || printf '  none answered; is DDC/CI enabled in the monitor OSD?\n'
    for i in "${!T_CODE[@]}"; do
        case ${T_KIND[$i]} in
            range)    printf '  %-28s %s / %s\n' "${T_NAME[$i]}" "${T_CUR[$i]}" "${T_MAX[$i]}" ;;
            action)   printf '  %-28s (action, not read)\n' "${T_NAME[$i]}" ;;
            discrete)
                IFS=';' read -ra o <<<"${T_OPTS[$i]}"
                local lbls="" k
                for k in "${!o[@]}"; do lbls+="${lbls:+ | }${o[$k]#*=}"; done
                printf '  %-28s %-16s options: %s\n' "${T_NAME[$i]}" "${o[${T_CIDX[$i]}]#*=}" "$lbls" ;;
        esac
    done
}

cmd_setup() {
    local distro=""
    [[ -f /etc/os-release ]] && distro=$(. /etc/os-release; echo "${ID:-}")

    cat <<EOF
${C_BOLD}${C_CYN}=== monitor-osd setup ===${C0}

${C_BOLD}1. Install ddcutil${C0}
EOF
    case "$distro" in
        fedora|rhel|centos|rocky|alma)
            echo "   sudo dnf install ddcutil" ;;
        debian|ubuntu|pop|linuxmint|elementary)
            echo "   sudo apt install ddcutil" ;;
        arch|manjaro|endeavouros)
            echo "   sudo pacman -S ddcutil" ;;
        opensuse*)
            echo "   sudo zypper install ddcutil" ;;
        *)
            echo "   (see https://www.ddcutil.com/packages/ for your distro)" ;;
    esac

    cat <<EOF

${C_BOLD}2. Load i2c-dev kernel module${C0}
   sudo modprobe i2c-dev
   echo i2c-dev | sudo tee /etc/modules-load.d/i2c-dev.conf

${C_BOLD}3. Fix permissions so sudo is not needed${C0}
EOF
    local ver=""
    have ddcutil && ver=$(ddcutil --version 2>/dev/null | awk 'NR==1{print $NF}')
    local maj=0
    [[ $ver =~ ^([0-9]+) ]] && maj=${BASH_REMATCH[1]}
    if (( maj >= 2 )); then
        cat <<EOF
   ddcutil $ver is installed.
   ddcutil >=2.0 ships udev rules (/usr/lib/udev/rules.d/60-ddcutil-i2c.rules)
   that grant access automatically. Reload rules and re-login:

   sudo udevadm control --reload-rules && sudo udevadm trigger
   # then log out and back in (or: newgrp i2c  for the current shell)

   If it still doesn't work, fall back to the manual step below.
EOF
    else
        cat <<EOF
   sudo groupadd -f i2c
   sudo usermod -aG i2c "\$USER"
   printf 'SUBSYSTEM=="i2c-dev", GROUP="i2c", MODE="0660"\n' | \\
       sudo tee /etc/udev/rules.d/60-ddcutil-i2c.rules
   sudo udevadm control --reload-rules && sudo udevadm trigger
   # then log out and back in
EOF
    fi

    cat <<EOF

${C_BOLD}4. Verify${C0}
   ddcutil environment           # check i2c visibility
   ddcutil detect                # should list your monitor(s)
   ddcutil getvcp 10             # should print brightness

${C_BOLD}5. Enable DDC/CI in your monitor OSD${C0}
   The monitor itself must have DDC/CI enabled (usually under
   'Others', 'Settings', or 'System' in the OSD menu).

See README.md for details and troubleshooting.
EOF
}

usage() {
    cat <<'EOF'
monitor-osd - control monitor settings over DDC/CI (details: README.md)

Usage:
  monitor-osd.sh                           interactive controller
  monitor-osd.sh --list                    list detected monitors
  monitor-osd.sh --info                    specs and every setting of a monitor
  monitor-osd.sh --inputs                  inputs the monitor really has
  monitor-osd.sh --get <feature>
  monitor-osd.sh --set <feature> <value>   number, +n / -n, hex, or label
  monitor-osd.sh --caps                    raw DDC/CI capabilities
  monitor-osd.sh --setup                   setup guide for this distro

Options:
  -m, --monitor <sel>   number from --list, or text of the model/connector/serial
  -d <n>                same as --monitor <n>
  -a, --all             apply --get/--set/--info/--inputs to every monitor
  -q, --quiet           no output on success
  -n, --notify          desktop notification (notify-send)
  -r, --refresh         ignore cached detection and capabilities
      --raw             TUI: also show vendor-specific VCP codes
      --sleep <x>       ddcutil sleep multiplier (default 0.5)
  -h, --help

Examples:
  monitor-osd.sh --set input dp -q -n       switch to DisplayPort
  monitor-osd.sh --set brightness +10
  monitor-osd.sh -m dell --set contrast 75
EOF
}

# ----------------------------------------------------------------------- TUI

declare -a T_CODE=() T_NAME=() T_KIND=() T_CUR=() T_MAX=() T_OPTS=() T_PEND=() T_CIDX=()
SEL=0
STATUS="Ready."
ARMED=""          # code awaiting a second Enter (destructive features)
PEND_ROW=""       # range row whose new value has not been sent yet
LOADING=0
WINCHED=0
ROWS=24 COLS=80
KEY=""
BAR_ON="####################" BAR_OFF="...................."
printf -v RULE '%*s' 80 ''; RULE=${RULE// /─}

needs_confirm() { case "${1^^}" in D6|04|05|08) return 0 ;; esac; return 1; }

update_size() {
    local r c
    read -r r c < <(stty size 2>/dev/null)
    ROWS=${r:-24}; COLS=${c:-80}
}

# Reads one key (escape sequences included) into KEY. Extra args go to read (e.g. -t 0.15).
read_key() {
    local c
    IFS= read -rsn1 "$@" KEY || return $?
    [[ $KEY == $'\e' ]] || return 0
    IFS= read -rsn1 -t 0.05 c || return 0          # bare Esc
    KEY+=$c
    if [[ $c == '[' || $c == O ]]; then
        while IFS= read -rsn1 -t 0.05 c; do
            KEY+=$c
            [[ $c =~ [A-Za-z~] ]] && break
        done
    fi
    return 0
}

# Rebuild T_* for CUR: one batched getvcp, rows only for what the monitor answers.
load_features() {
    T_CODE=(); T_NAME=(); T_KIND=(); T_CUR=(); T_MAX=(); T_OPTS=(); T_PEND=(); T_CIDX=()

    if [[ ${M_KIND[$CUR]} == backlight ]]; then
        local type cur max; read -r type cur max <<<"$(bl_get)"
        T_CODE=(10); T_NAME=("Brightness"); T_KIND=(range)
        T_CUR=("$cur"); T_MAX=("$max"); T_OPTS=(""); T_PEND=(0); T_CIDX=(0)
        return
    fi

    load_caps
    local supported=" ${CAPS_CODES[$CUR]:-}" probing=0
    [[ -z ${CAPS_CODES[$CUR]:-} ]] && probing=1     # no usable capabilities: probe the catalog
    local -a cc=() cn=() ck=() q=()
    local f code name kind rest k

    for f in "${FEATURES[@]}"; do
        code=${f%%|*}; rest=${f#*|}; name=${rest%%|*}; kind=${rest#*|}
        (( probing )) || [[ $supported == *" $code "* ]] || continue
        (( probing )) && [[ $kind == action ]] && continue
        cc+=("$code"); cn+=("$name"); ck+=("$kind")
    done
    if (( ! probing )); then
        for code in ${CAPS_CODES[$CUR]}; do
            catalog_lookup "$code" && continue
            (( SHOW_RAW )) || [[ $IGNORE_CODES != *" $code "* && -n ${CAPS_VALS["$CUR:$code"]:-} ]] || continue
            cc+=("$code"); cn+=("${CAPS_NAME["$CUR:$code"]:-VCP_0x$code}"); ck+=(unknown)
        done
    fi

    for k in "${!cc[@]}"; do [[ ${ck[$k]} == action ]] || q+=("${cc[$k]}"); done
    R_TYPE=(); R_CUR=(); R_MAX=()
    if (( ${#q[@]} )); then
        parse_vcp "$(ddcb --brief getvcp "${q[@]}")"
        if (( ${#R_TYPE[@]} == 0 )); then          # batch refused: ask one by one
            for code in "${q[@]}"; do parse_vcp "$(ddcb --brief getvcp "$code")"; done
        fi
    fi

    local cur max
    for k in "${!cc[@]}"; do
        code=${cc[$k]}
        if [[ ${ck[$k]} == action ]]; then
            T_CODE+=("$code"); T_NAME+=("${cn[$k]}"); T_KIND+=(action)
            T_CUR+=(0); T_MAX+=(0); T_OPTS+=(""); T_PEND+=(0); T_CIDX+=(0)
            continue
        fi
        [[ -n ${R_TYPE[$code]:-} ]] || continue
        cur=${R_CUR[$code]}; max=${R_MAX[$code]}
        T_CODE+=("$code"); T_NAME+=("${cn[$k]}"); T_CUR+=("$cur"); T_MAX+=("$max")
        if [[ ${R_TYPE[$code]} == C ]]; then
            T_KIND+=(range); T_OPTS+=(""); T_PEND+=(0); T_CIDX+=(0)
        else
            build_options "$code" "$cur"
            T_KIND+=(discrete); T_OPTS+=("$REPLY"); T_PEND+=("$OPT_IDX"); T_CIDX+=("$OPT_IDX")
        fi
    done
}

# render_row <idx> -> REPLY (one styled line)
render_row() {
    local i=$1 mark=" " val="" bar="" line max cur fill k n p s lbl
    local -a o=()
    (( i == SEL )) && mark=">"
    case ${T_KIND[$i]} in
        action) val="[Enter]" ;;
        range)
            cur=${T_CUR[$i]}; max=${T_MAX[$i]}; val=$cur
            if (( max > 0 )); then
                fill=$(( 20 * cur / max )); (( fill > 20 )) && fill=20
                bar="[${BAR_ON:0:fill}${BAR_OFF:0:20-fill}]"
            fi ;;
        discrete)
            IFS=';' read -ra o <<<"${T_OPTS[$i]}"
            n=${#o[@]}; p=${T_PEND[$i]}
            if (( i != SEL )); then
                val=${o[${T_CIDX[$i]}]#*=}
            else
                s=""
                for k in "${!o[@]}"; do
                    lbl=${o[$k]#*=}
                    (( k < 9 )) && lbl="$(( k + 1 )):$lbl"
                    (( k == T_CIDX[i] )) && lbl+="*"
                    if (( k == p )); then s+="[$lbl]"; else s+=" $lbl "; fi
                done
                if (( ${#s} > COLS - 33 )); then s="< ${o[$p]#*=} >  $(( p + 1 ))/$n"; fi
                val=$s
            fi ;;
    esac
    printf -v line '  %s %-26s %-14s %s' "$mark" "${T_NAME[$i]}" "$val" "$bar"
    line=${line:0:COLS-1}
    if   (( i == SEL ));                then REPLY=$C_SEL$line$C0
    elif [[ ${T_KIND[$i]} == action ]]; then REPLY=$C_MAG$line$C0
    else REPLY=$line; fi
}

# Whole frame is built first and written once; nothing is cleared up front, so no flicker.
draw() {
    local F=$'\e[H' i n=${#M_KIND[@]} w=$(( COLS - 4 )) label="DDC/CI" conn spec
    (( w > 64 )) && w=64
    [[ ${M_KIND[$CUR]} == backlight ]] && label="sysfs backlight"
    conn=${M_CONN[$CUR]#card*-}
    F+="  ${C_BOLD}${C_CYN}Monitor OSD${C0}  ${C_DIM}monitor $(( CUR + 1 ))/$n  $label${C0}$EOL"
    F+="  ${C_DIM}${RULE:0:w}${C0}$EOL"
    F+="  ${C_YEL}${M_NAME[$CUR]}${C0}${conn:+  ($conn)}$EOL"
    monitor_spec "$CUR"; spec=$REPLY
    [[ -n ${CAPS_MCCS[$CUR]:-} ]] && spec+="${spec:+, }MCCS ${CAPS_MCCS[$CUR]}"
    [[ -n $spec ]] && F+="  ${C_DIM}${spec:0:COLS-4}${C0}$EOL"
    (( n > 1 )) && F+="  ${C_DIM}[Tab] switch monitor${C0}$EOL"
    F+=$EOL

    if (( LOADING )); then
        F+="  ${C_DIM}Reading the monitor (the first run can take a few seconds)...${C0}$EOL"
    elif (( ${#T_CODE[@]} == 0 )); then
        F+="  ${C_RED}No settings answered. Is DDC/CI enabled in the monitor OSD?${C0}$EOL"
        F+="  ${C_DIM}Press r to retry, or run: ddcutil detect${C0}$EOL"
    else
        for i in "${!T_CODE[@]}"; do render_row "$i"; F+="$REPLY$EOL"; done
    fi

    F+="$EOL  ${C_DIM}${RULE:0:w}${C0}$EOL"
    F+="  ${C_DIM}Up/Down select   Left/Right adjust or choose   PgUp/PgDn +-10   Home/End min/max${C0}$EOL"
    F+="  ${C_DIM}Enter apply   1-9 pick option   Tab monitor   r refresh   ? help   q quit${C0}$EOL"
    F+="$EOL  $STATUS$EOL"
    F+=$'\e[J'
    printf '%s' "$F"
}

# Sends a coalesced range change.
flush_pending() {
    [[ -n $PEND_ROW ]] || return 0
    local i=$PEND_ROW max pct=""
    PEND_ROW=""
    max=${T_MAX[$i]}
    (( max > 0 )) && pct="  $(( T_CUR[i] * 100 / max ))%"
    if set_val "${T_CODE[$i]}" "${T_CUR[$i]}"; then
        STATUS="${C_GRN}✓ ${T_NAME[$i]} = ${T_CUR[$i]} / $max$pct${C0}"
    else
        STATUS="${C_RED}✗ Failed to set ${T_NAME[$i]}.${C0}"
    fi
}

# apply_option <row> <option-index>
apply_option() {
    local i=$1 p=$2 d lbl
    local -a o=()
    IFS=';' read -ra o <<<"${T_OPTS[$i]}"
    d=${o[$p]%%=*}; lbl=${o[$p]#*=}
    if set_val "${T_CODE[$i]}" "$d"; then
        T_CUR[$i]=$d; T_CIDX[$i]=$p; T_PEND[$i]=$p
        STATUS="${C_GRN}✓ ${T_NAME[$i]} = $lbl${C0}"
        [[ ${T_CODE[$i]} == 60 ]] && STATUS+="  ${C_DIM}(the screen goes blank if that input has no signal)${C0}"
    else
        STATUS="${C_RED}✗ Failed to set ${T_NAME[$i]}.${C0}"
    fi
}

# apply_change <-1|1|-10|10|min|max|enter>
apply_change() {
    local step=$1 i=$SEL code kind cur max new n p
    local -a o=()
    (( ${#T_CODE[@]} == 0 )) && return
    code=${T_CODE[$i]}; kind=${T_KIND[$i]}

    if [[ $step == enter ]] && needs_confirm "$code"; then
        if [[ $ARMED != "$code" ]]; then
            ARMED=$code
            STATUS="${C_YEL}! ${T_NAME[$i]} is destructive. Press Enter again to confirm.${C0}"
            return
        fi
        ARMED=""
    elif [[ $step != enter ]]; then
        ARMED=""
    fi

    case $kind in
    action)
        [[ $step == enter ]] || { STATUS="Press Enter to run '${T_NAME[$i]}'."; return; }
        if set_val "$code" 1; then
            STATUS="${C_GRN}✓ ${T_NAME[$i]} sent.${C0}"
            sleep 0.5; load_features
        else
            STATUS="${C_RED}✗ ${T_NAME[$i]} failed.${C0}"
        fi ;;
    discrete)
        IFS=';' read -ra o <<<"${T_OPTS[$i]}"
        n=${#o[@]}; p=${T_PEND[$i]}
        case $step in
            enter) apply_option "$i" "$p"; return ;;
            min)   p=0 ;;
            max)   p=$(( n - 1 )) ;;
            *)     p=$(( (p + (step > 0 ? 1 : -1) + n) % n )) ;;
        esac
        T_PEND[$i]=$p
        STATUS="${C_DIM}Enter to switch to ${o[$p]#*=}${C0}" ;;
    *)  # range
        cur=${T_CUR[$i]}; max=${T_MAX[$i]}
        (( max <= 0 )) && max=100
        case $step in
            min)   new=0 ;;
            max)   new=$max ;;
            enter) new=$cur ;;
            *)     new=$(( cur + step )) ;;
        esac
        (( new < 0 )) && new=0
        (( new > max )) && new=$max
        if [[ $new -eq $cur && $step != enter ]]; then
            STATUS="${T_NAME[$i]} is at limit ($new / $max)."
        else
            T_CUR[$i]=$new; PEND_ROW=$i
            STATUS="${T_NAME[$i]} = $new / $max  $(( new * 100 / max ))%  ${C_DIM}(sending...)${C0}"
            [[ $step == enter ]] && flush_pending
        fi ;;
    esac
}

pick_option() {   # <1-9>
    local i=$SEL n
    local -a o=()
    (( ${#T_CODE[@]} )) && [[ ${T_KIND[$i]} == discrete ]] || return 0
    IFS=';' read -ra o <<<"${T_OPTS[$i]}"
    n=${#o[@]}
    (( $1 <= n )) || return 0
    apply_option "$i" "$(( $1 - 1 ))"
}

stage_reset() { local i=$SEL; (( ${#T_CODE[@]} )) && T_PEND[$i]=${T_CIDX[$i]}; }

enter_monitor() {
    SEL=0; ARMED=""; PEND_ROW=""
    LOADING=1; draw
    load_features
    LOADING=0
    save_monitor
    STATUS="Ready.  ${C_DIM}(? for help)${C0}"
}

pick_monitor() {
    local sel=$CUR i n=${#M_KIND[@]} F conn line
    while :; do
        F=$'\e[H'
        F+="  ${C_BOLD}${C_CYN}Monitor OSD${C0}  ${C_DIM}choose a monitor${C0}$EOL"
        F+="  ${C_DIM}${RULE:0:64}${C0}$EOL$EOL"
        for i in "${!M_KIND[@]}"; do
            monitor_spec "$i"; conn=${M_CONN[$i]#card*-}
            printf -v line '  %s %s  %-26s %-10s %s' "$( (( i == sel )) && echo '>' || echo ' ')" "$(( i + 1 ))" "${M_NAME[$i]}" "${conn:--}" "$REPLY"
            line=${line:0:COLS-1}
            if (( i == sel )); then F+="$C_SEL$line$C0$EOL"; else F+="$line$EOL"; fi
        done
        F+="$EOL  ${C_DIM}Up/Down select   Enter or 1-$n open   q quit${C0}$EOL"$'\e[J'
        printf '%s' "$F"
        read_key || return 1
        case $KEY in
            $'\e[A'|$'\eOA') sel=$(( (sel - 1 + n) % n )) ;;
            $'\e[B'|$'\eOB') sel=$(( (sel + 1) % n )) ;;
            ''|$'\r'|$'\n')  CUR=$sel; return 0 ;;
            [1-9])           (( KEY <= n )) && { CUR=$(( KEY - 1 )); return 0; } ;;
            q|Q|$'\e')       return 1 ;;
        esac
    done
}

tui() {
    [[ -t 0 && -t 1 ]] || die "Interactive mode needs a terminal."
    local restore_tty rc
    restore_tty=$(stty -g 2>/dev/null)
    _cleanup() { stty "$restore_tty" 2>/dev/null; printf '\e[?25h\e[?1049l'; }
    trap _cleanup EXIT
    trap 'exit 130' INT TERM HUP
    trap 'WINCHED=1' WINCH
    printf '\e[?1049h\e[?25l'
    update_size

    if (( ${#M_KIND[@]} > 1 )) && [[ -z $SELECTOR ]]; then
        pick_monitor || return 0
    fi
    enter_monitor

    while :; do
        read -t 0 2>/dev/null || draw      # skip frames while keys are queued
        if [[ -n $PEND_ROW ]]; then read_key -t 0.15; rc=$?; else read_key; rc=$?; fi
        if (( rc > 128 )); then            # timeout or SIGWINCH
            if (( WINCHED )); then WINCHED=0; update_size; printf '\e[2J'; else flush_pending; fi
            continue
        fi
        (( rc == 0 )) || break

        case $KEY in
            $'\e[D'|$'\eOD'|$'\e[C'|$'\eOC'|$'\e[5~'|$'\e[6~'|$'\e[H'|$'\e[1~'|$'\eOH'|$'\e[F'|$'\e[4~'|$'\eOF') ;;
            *) flush_pending ;;
        esac

        case $KEY in
            $'\e[A'|$'\eOA')
                stage_reset; ARMED=""
                (( ${#T_CODE[@]} )) && SEL=$(( (SEL - 1 + ${#T_CODE[@]}) % ${#T_CODE[@]} )) ;;
            $'\e[B'|$'\eOB')
                stage_reset; ARMED=""
                (( ${#T_CODE[@]} )) && SEL=$(( (SEL + 1) % ${#T_CODE[@]} )) ;;
            $'\e[D'|$'\eOD')          apply_change -1 ;;
            $'\e[C'|$'\eOC')          apply_change 1 ;;
            $'\e[5~')                 apply_change 10 ;;
            $'\e[6~')                 apply_change -10 ;;
            $'\e[H'|$'\e[1~'|$'\eOH') apply_change min ;;
            $'\e[F'|$'\e[4~'|$'\eOF') apply_change max ;;
            ''|$'\r'|$'\n')           apply_change enter ;;
            [1-9])                    pick_option "$KEY" ;;
            $'\t')
                if (( ${#M_KIND[@]} > 1 )); then CUR=$(( (CUR + 1) % ${#M_KIND[@]} )); enter_monitor
                else STATUS="Only one monitor detected."; fi ;;
            r|R)
                ARMED=""; STATUS="Refreshing..."; LOADING=1; draw
                load_features; LOADING=0; STATUS="Refreshed from hardware." ;;
            q|Q|$'\e') break ;;
            '?')
                ARMED=""
                STATUS="${C_DIM}* = active option. Changes go straight to the monitor. Restore/Power need Enter twice.${C0}" ;;
        esac
    done
    flush_pending
}

# ----------------------------------------------------------------------- main
ACTION=tui
ARG1="" ARG2=""
while (( $# )); do
    case "$1" in
        --list|-l)           ACTION=list ;;
        --info|-i)           ACTION=info ;;
        --inputs|--list-inputs) ACTION=inputs ;;
        --caps|-c)           ACTION=caps ;;
        --get|-g)            (( $# >= 2 )) || die_rc 2 "$1 needs a feature name"
                             ACTION=get; ARG1=$2; shift ;;
        --set|-s)            (( $# >= 3 )) || die_rc 2 "$1 needs a feature and a value"
                             ACTION=set; ARG1=$2; ARG2=$3; shift 2 ;;
        --setup)             ACTION=setup ;;
        --raw)               SHOW_RAW=1 ;;
        --monitor|-m|--display|-d)
                             (( $# >= 2 )) || die_rc 2 "$1 needs a value"
                             SELECTOR=$2; shift ;;
        --all|-a)            ALL=1 ;;
        --quiet|-q)          QUIET=1 ;;
        --notify|-n)         NOTIFY=1 ;;
        --refresh|-r)        FORCE_REFRESH=1 ;;
        --sleep)             (( $# >= 2 )) || die_rc 2 "$1 needs a value"
                             DDC_SLEEP=$2; shift ;;
        --help|-h)           usage; exit 0 ;;
        *) die_rc 2 "Unknown argument '$1'  (try --help)" ;;
    esac
    shift
done

[[ $ACTION == setup ]] && { cmd_setup; exit 0; }

# Serialise macropad presses; ddcutil transactions must not overlap.
if [[ $ACTION == set || $ACTION == get ]] && have flock; then
    exec 9>"$LOCK_FILE" && { flock -w 10 9 || die "Another monitor-osd command is still running."; }
fi

discover_monitors
[[ $ACTION == list ]] && { print_monitor_list; exit 0; }
if ! (( ALL )) || [[ $ACTION == tui ]]; then choose_monitor; fi

case $ACTION in
    tui)    tui ;;
    info)   for_targets cmd_info ;;
    inputs) for_targets cmd_inputs ;;
    caps)   for_targets cmd_caps ;;
    get)    for_targets cmd_get "$ARG1" ;;
    set)    for_targets cmd_set "$ARG1" "$ARG2" ;;
esac
exit $?
