#!/usr/bin/env bash
# monitor-osd  - control your monitor's OSD (brightness, contrast, input,
# volume, colour...) from Linux over DDC/CI, with an arrow-key navigable TUI.
#
# USAGE
#   ./monitor-osd.sh                         interactive controller (default)
#   ./monitor-osd.sh --list                  list detected displays
#   ./monitor-osd.sh --caps  [-d N]          dump raw DDC/CI capabilities
#   ./monitor-osd.sh --get   <feature> [-d N]
#   ./monitor-osd.sh --set   <feature> <val> [-d N]
#   ./monitor-osd.sh --setup                 distro-specific setup guide
#   ./monitor-osd.sh --raw                   TUI with all VCP codes shown
#
# EXAMPLES
#   ./monitor-osd.sh --get brightness
#   ./monitor-osd.sh --set brightness 40
#   ./monitor-osd.sh --set brightness +10      (relative delta)
#   ./monitor-osd.sh --set input hdmi1         (friendly name)
#   ./monitor-osd.sh -d 2 --set contrast 75    (second display)
#   ./monitor-osd.sh --set 0x60 0x11           (raw hex)
#
# SETUP  (Fedora - run once, then re-login)
#   sudo dnf install ddcutil
#   sudo modprobe i2c-dev
#   echo i2c-dev | sudo tee /etc/modules-load.d/i2c-dev.conf
#   # ddcutil >=2.0 ships udev rules - no extra group needed on Fedora 37+.
#   # On older ddcutil: sudo usermod -aG i2c "$USER"
#
# SETUP  (Debian/Ubuntu)
#   sudo apt install ddcutil
#   sudo modprobe i2c-dev && echo i2c-dev | sudo tee /etc/modules-load.d/i2c-dev.conf
#   sudo usermod -aG i2c "$USER"   # then re-login
#
# SETUP  (Arch)
#   sudo pacman -S ddcutil
#   sudo modprobe i2c-dev && echo i2c-dev | sudo tee /etc/modules-load.d/i2c-dev.conf
#   sudo usermod -aG i2c "$USER"

set -uo pipefail

# ----------------------------------------------------------------- globals
DDC_SLEEP="${MONITOR_OSD_SLEEP:-0.5}"
DDC_CMD="ddcutil"           # may become "sudo ddcutil" if needed
DISPLAY_NUM=""
BACKEND=""                  # ddc | backlight
BL_PATH=""
SHOW_RAW=0                  # 1 = show all VCP codes in TUI, not just known ones

# Per-session caches  (populated once at startup / on refresh)
declare -a DISP_NUMS=()     # ("1" "2" ...)
declare -a DISP_NAMES=()    # ("DELL P2419H" ...)
declare -a DISP_BUSES=()    # ("/dev/i2c-4" ...)

# Per-display caches keyed by display number
declare -A CAPS_STR=()      # raw capabilities string
declare -A CAPS_CODES=()    # newline-separated supported VCP codes (uppercase hex)
declare -A CAPS_VALS=()     # "<code>:<v1> <v2>..." for each discrete code

# ----------------------------------------------------------------- colours
if [[ -t 1 ]]; then
    C0=$'\e[0m'  C_DIM=$'\e[2m'     C_BOLD=$'\e[1m'
    C_CYN=$'\e[36m' C_YEL=$'\e[33m' C_GRN=$'\e[32m'
    C_RED=$'\e[31m' C_MAG=$'\e[35m' C_SEL=$'\e[30;46m'
else
    C0='' C_DIM='' C_BOLD='' C_CYN='' C_YEL='' C_GRN='' C_RED='' C_MAG='' C_SEL=''
fi

die()  { printf '%serror:%s %s\n' "$C_RED" "$C0" "$*" >&2; exit 1; }
warn() { printf '%swarn:%s %s\n'  "$C_YEL" "$C0" "$*" >&2; }
have() { command -v "$1" >/dev/null 2>&1; }

# -------------------------------------------------------------- VCP catalog
# Format: "HEXCODE|FriendlyName|kind"    kind = range | discrete | action
FEATURES=(
    "10|Brightness|range"
    "12|Contrast|range"
    "62|Volume|range"
    "8D|Mute|discrete"
    "60|InputSource|discrete"
    "14|ColorPreset|discrete"
    "DC|DisplayMode|discrete"
    "16|RedGain|range"
    "18|GreenGain|range"
    "1A|BlueGain|range"
    "6C|RedBlackLevel|range"
    "6E|GreenBlackLevel|range"
    "70|BlueBlackLevel|range"
    "D6|PowerMode|discrete"
    "CA|OsdControl|discrete"
    "04|RestoreFactoryDefaults|action"
    "05|RestoreBrightnessContrast|action"
    "08|RestoreColorDefaults|action"
)

# Fallback discrete labels when monitor caps don't provide them.
# Format: "<HEXCODE>:<hexval>=Label"
DISCRETE_MAP=(
    "60:01=VGA1"   "60:02=VGA2"
    "60:03=DVI1"   "60:04=DVI2"
    "60:05=Composite1" "60:08=SVideo1"
    "60:0F=DisplayPort1" "60:10=DisplayPort2"
    "60:11=HDMI1"  "60:12=HDMI2"
    "60:1B=USBC1"  "60:1C=USBC2"
    "60:1D=USBC3"  "60:1E=USBC4"
    "8D:01=Unmuted" "8D:02=Muted"
    "14:01=sRGB"   "14:02=Native" "14:03=4000K" "14:04=5000K" "14:05=6500K"
    "14:06=7500K"  "14:07=8200K"  "14:08=9300K" "14:0B=UserDefined"
    "DC:00=Standard" "DC:01=Productivity" "DC:02=Mixed"   "DC:03=Movie"
    "DC:04=UserDefined" "DC:05=Games" "DC:06=Sports" "DC:07=Professional"
    "DC:0B=Reading"
    "D6:01=On" "D6:02=Standby" "D6:03=Suspend" "D6:04=SoftOff" "D6:05=HardOff"
    "CA:01=OsdDisabled" "CA:02=OsdEnabled"
)

feature_name() {
    local c=${1^^}
    local f; for f in "${FEATURES[@]}"; do
        IFS='|' read -r a b _ <<<"$f"
        [[ ${a^^} == "$c" ]] && { echo "$b"; return; }
    done
    echo "VCP_0x$c"
}
feature_kind() {
    local c=${1^^}
    local f; for f in "${FEATURES[@]}"; do
        IFS='|' read -r a _ k <<<"$f"
        [[ ${a^^} == "$c" ]] && { echo "$k"; return; }
    done
    echo range
}
code_for_name() {
    local q=${1,,}
    if [[ $q =~ ^(0x)?[0-9a-f]{1,2}$ ]]; then
        printf '%02X' "0x${q#0x}"; return
    fi
    local f; for f in "${FEATURES[@]}"; do
        IFS='|' read -r a b _ <<<"$f"
        [[ ${b,,} == "$q" ]] && { echo "${a^^}"; return; }
    done
    case "$q" in
        input|source)  echo 60; return ;;
        bright|bl)     echo 10; return ;;
        vol|volume)    echo 62; return ;;
    esac
    return 1
}

# Look up a discrete value label: first try capabilities-derived map, then
# the hardcoded fallback DISCRETE_MAP.
discrete_label() {
    local code=${1^^} raw_val=$2
    local hexval; hexval=$(printf '%02X' "$raw_val")

    # Check capabilities-derived values first
    local cvals="${CAPS_VALS["$DISPLAY_NUM:$code"]:-}"
    if [[ -n $cvals ]]; then
        local pair; for pair in $cvals; do
            local k=${pair%%=*} v=${pair#*=}
            [[ ${k^^} == "$hexval" ]] && { echo "$v"; return; }
        done
    fi

    # Fall back to hardcoded map
    local m; for m in "${DISCRETE_MAP[@]}"; do
        [[ $m == "$code:$hexval="* || $m == "$code:${hexval,,}="* ]] && { echo "${m#*=}"; return; }
    done
    echo "0x$hexval"
}

discrete_value_from_name() {   # code label -> decimal value
    local code=${1^^} want=${2,,}
    # Try caps-derived first
    local cvals="${CAPS_VALS["$DISPLAY_NUM:$code"]:-}"
    if [[ -n $cvals ]]; then
        local pair; for pair in $cvals; do
            local v=${pair#*=}
            [[ ${v,,} == "$want" ]] && { echo $(( 16#${pair%%=*} )); return; }
        done
    fi
    # Fall back to hardcoded
    local m; for m in "${DISCRETE_MAP[@]}"; do
        if [[ $m == "$code:"* ]]; then
            local lbl=${m#*=} hex=${m#*:}; hex=${hex%%=*}
            [[ ${lbl,,} == "$want" ]] && { echo $(( 16#$hex )); return; }
        fi
    done
    return 1
}

# Sorted decimal values for a discrete code (from caps, then hardcoded).
discrete_values_for() {
    local code=${1^^} out=()
    local cvals="${CAPS_VALS["$DISPLAY_NUM:$code"]:-}"
    if [[ -n $cvals ]]; then
        local pair; for pair in $cvals; do out+=( $(( 16#${pair%%=*} )) ); done
    else
        local m; for m in "${DISCRETE_MAP[@]}"; do
            if [[ $m == "$code:"* ]]; then
                local hex=${m#*:}; hex=${hex%%=*}
                out+=( $(( 16#$hex )) )
            fi
        done
    fi
    printf '%s\n' "${out[@]}" | sort -nu
}

# ----------------------------------------------------------------- backends

# Try ddcutil with and without sudo; set DDC_CMD accordingly.
init_ddc_cmd() {
    have ddcutil || return 1
    if ddcutil detect --brief >/dev/null 2>&1; then
        DDC_CMD="ddcutil"; return 0
    fi
    if have sudo && sudo -n ddcutil detect --brief >/dev/null 2>&1; then
        DDC_CMD="sudo ddcutil"
        warn "Using 'sudo ddcutil'. Run --setup to fix permissions so sudo isn't needed."
        return 0
    fi
    return 1
}

# Populate DISP_NUMS / DISP_NAMES / DISP_BUSES from ddcutil detect output.
# Uses --brief for speed but falls back to full output if needed.
scan_displays() {
    DISP_NUMS=(); DISP_NAMES=(); DISP_BUSES=()
    local raw; raw=$($DDC_CMD detect --brief 2>/dev/null) || return 1
    local num="" name="" bus=""
    while IFS= read -r line; do
        if [[ $line =~ ^Display[[:space:]]+([0-9]+) ]]; then
            if [[ -n $num ]]; then
                DISP_NUMS+=("$num"); DISP_NAMES+=("$name"); DISP_BUSES+=("$bus")
            fi
            num=${BASH_REMATCH[1]}; name=""; bus=""
        elif [[ $line =~ I2C[[:space:]]bus:[[:space:]]*(.*) ]]; then
            bus=$(tr -d ' ' <<<"${BASH_REMATCH[1]}")
        elif [[ $line =~ Monitor:[[:space:]]*(.*) ]]; then
            # Clean model from "DEL:DELL P2419H:ABC" -> "DELL P2419H"
            local raw_name="${BASH_REMATCH[1]}"
            local stripped; stripped=$(tr -d ' ' <<<"$raw_name")
            if [[ $stripped =~ ^[A-Z0-9]{3,4}:(.+):[^:]+$ ]]; then
                # Reconstruct: find second field in original (preserves spaces)
                name=$(awk -F: '{print $2}' <<<"$raw_name" | sed 's/^[[:space:]]*//')
            else
                name="$raw_name"
            fi
        fi
    done <<<"$raw"
    if [[ -n $num ]]; then
        DISP_NUMS+=("$num"); DISP_NAMES+=("$name"); DISP_BUSES+=("$bus")
    fi
    (( ${#DISP_NUMS[@]} > 0 ))
}

# Populate CAPS_STR / CAPS_CODES / CAPS_VALS for display $1.
load_caps() {
    local dnum=$1
    [[ -n "${CAPS_STR[$dnum]+x}" ]] && return 0   # already cached

    local raw; raw=$($DDC_CMD --display "$dnum" --sleep-multiplier "$DDC_SLEEP" \
                     capabilities 2>/dev/null) || { CAPS_STR[$dnum]=""; return 1; }
    CAPS_STR[$dnum]="$raw"

    # Extract supported feature codes
    local codes=""; local line
    while IFS= read -r line; do
        if [[ $line =~ ^[[:space:]]*Feature:[[:space:]]+([0-9A-Fa-f]{2}) ]]; then
            codes+=$'\n'"${BASH_REMATCH[1]^^}"
        fi
    done <<<"$raw"
    CAPS_CODES[$dnum]="$codes"

    # Extract discrete allowed values per feature, e.g.:
    #   Feature: 60 (Input Source)
    #      Values: 0f (DisplayPort-1), 11 (HDMI-1), 12 (HDMI-2)
    # or  Presets: 01 (sRGB), 05 (6500 K), ...
    local cur_code=""
    while IFS= read -r line; do
        if [[ $line =~ ^[[:space:]]*Feature:[[:space:]]+([0-9A-Fa-f]{2}) ]]; then
            cur_code=${BASH_REMATCH[1]^^}
        elif [[ -n $cur_code ]] && [[ $line =~ (Values|Presets):[[:space:]]*(.*) ]]; then
            local vlist="${BASH_REMATCH[2]}"
            local pairs="" hex lbl
            local re='([0-9A-Fa-f]{2})[[:space:]]*\(([^)]*)\)(.*)'
            while [[ $vlist =~ $re ]]; do
                hex=${BASH_REMATCH[1]^^}
                lbl="${BASH_REMATCH[2]}"
                # Clean up label: "DisplayPort-1" -> "DisplayPort1", "HDMI-1" -> "HDMI1"
                lbl=$(echo "$lbl" | sed 's/[[:space:]]//g; s/-\([0-9]\)/\1/g')
                [[ -n $lbl ]] && pairs+=" $hex=$lbl"
                vlist="${BASH_REMATCH[3]}"
            done
            [[ -n $pairs ]] && CAPS_VALS["$dnum:$cur_code"]="${pairs# }"
        elif [[ $line =~ ^[[:space:]]*Feature: ]]; then
            cur_code=""
        fi
    done <<<"$raw"
    return 0
}

detect_backlight() {
    local d
    for d in /sys/class/backlight/*/; do
        [[ -r "$d/brightness" ]] && { echo "${d%/}"; return 0; }
    done
    return 1
}

bl_get() {
    local cur max
    cur=$(<"$BL_PATH/brightness")
    max=$(<"$BL_PATH/max_brightness")
    echo "$(( cur * 100 / max )) 100"
}
bl_set() {
    local pct=$1 max target
    max=$(<"$BL_PATH/max_brightness")
    target=$(( pct * max / 100 ))
    (( target < 1 )) && target=1
    if have brightnessctl; then
        brightnessctl --quiet set "${pct}%" >/dev/null 2>&1 && return 0
    fi
    if printf '%s' "$target" > "$BL_PATH/brightness" 2>/dev/null; then return 0; fi
    have sudo && echo "$target" | sudo tee "$BL_PATH/brightness" >/dev/null 2>&1
}

ddc_get() {    # <code>  -> "current max" printed to stdout
    local code=$1 out line type f4 f5 v
    out=$($DDC_CMD --display "$DISPLAY_NUM" --sleep-multiplier "$DDC_SLEEP" \
          --brief getvcp "$code" 2>/dev/null) || return 1
    line=$(grep -m1 '^VCP' <<<"$out") || return 1
    read -r _ _ type f4 f5 <<<"$line"
    case "$type" in
        C)       printf '%s %s\n' "$f4" "${f5:-0}" ;;
        SNC|CNC) v=${f4#x}; v=${v#X}; printf '%s 0\n' "$(( 16#$v ))" ;;
        *)       return 1 ;;
    esac
}

ddc_set() {    # <code> <value>
    $DDC_CMD --display "$DISPLAY_NUM" --sleep-multiplier "$DDC_SLEEP" \
        --noverify setvcp "$1" "$2" >/dev/null 2>&1
}

get_val() {
    if   [[ $BACKEND == backlight ]]; then bl_get
    else ddc_get "$1"; fi
}
set_val() {
    if   [[ $BACKEND == backlight ]]; then bl_set "$2"
    else ddc_set "$1" "$2"; fi
}

# Select backend and validate display number.
select_backend() {
    if init_ddc_cmd && scan_displays; then
        BACKEND=ddc
        if [[ -z $DISPLAY_NUM ]]; then
            DISPLAY_NUM=${DISP_NUMS[0]}
        else
            local found=0 n
            for n in "${DISP_NUMS[@]}"; do [[ $n == "$DISPLAY_NUM" ]] && found=1; done
            (( found )) || die "Display $DISPLAY_NUM not found. Run --list to see available displays."
        fi
        load_caps "$DISPLAY_NUM" || true   # caps failure is non-fatal
    elif BL_PATH=$(detect_backlight); then
        BACKEND=backlight
        DISPLAY_NUM=0
    else
        die "No controllable display found.

  Checklist:
    1. Install ddcutil:   sudo dnf install ddcutil          (Fedora)
                          sudo apt install ddcutil           (Debian/Ubuntu)
                          sudo pacman -S ddcutil             (Arch)
    2. Load i2c module:   sudo modprobe i2c-dev
    3. Persist module:    echo i2c-dev | sudo tee /etc/modules-load.d/i2c-dev.conf
    4. Fix permissions:   sudo usermod -aG i2c \"\$USER\"  && re-login
       (ddcutil >=2.0 on Fedora ships udev rules - step 4 may not be needed)
    5. Verify:            ddcutil detect

  Run './monitor-osd.sh --setup' for step-by-step instructions."
    fi
}

# ------------------------------------------------------------ plain CLI

cmd_list() {
    if [[ $BACKEND == backlight ]]; then
        printf '%-6s %-36s %s\n' "DISP" "PANEL" "BACKEND"
        printf '%-6s %-36s %s\n' "0" "$(basename "$BL_PATH")" "sysfs backlight"
        return
    fi
    printf '%-6s %-36s %-16s %s\n' "DISP" "MONITOR" "I2C BUS" "CAPS"
    local i
    for i in "${!DISP_NUMS[@]}"; do
        local n=${DISP_NUMS[$i]}
        load_caps "$n" || true
        local codes="${CAPS_CODES[$n]:-}"
        local nc; nc=$(grep -c . <<<"$codes" 2>/dev/null || echo 0)
        printf '%-6s %-36s %-16s %s VCP codes\n' \
            "$n" "${DISP_NAMES[$i]:-unknown}" "${DISP_BUSES[$i]:-?}" "$nc"
    done
}

cmd_caps() {
    [[ $BACKEND == ddc ]] || die "Capabilities require DDC/CI (current backend: $BACKEND)."
    load_caps "$DISPLAY_NUM"
    local s="${CAPS_STR[$DISPLAY_NUM]:-}"
    [[ -n $s ]] || die "No capabilities returned. Is DDC/CI enabled in the monitor OSD?"
    printf '%s\n' "$s"
}

cmd_get() {
    local code; code=$(code_for_name "$1") || die "Unknown feature '$1'. Try a name from --help or a hex code like 0x10."
    if [[ $BACKEND == backlight ]]; then
        [[ $code == 10 ]] || die "Backlight backend supports only Brightness."
        local cur max; read -r cur max <<<"$(bl_get)"
        printf 'Brightness = %s / %s  (backlight)\n' "$cur" "$max"; return
    fi
    local res; res=$(ddc_get "$code") || die "Monitor did not answer for 0x$code.
  Is DDC/CI enabled in the monitor OSD (usually under 'Others' or 'Settings')?
  Run:  ddcutil getvcp $code  for verbose output."
    local cur max; read -r cur max <<<"$res"
    local kind; kind=$(feature_kind "$code")
    if [[ $kind == discrete ]]; then
        printf '%s = %s  (0x%02X)\n' "$(feature_name "$code")" "$(discrete_label "$code" "$cur")" "$cur"
    else
        printf '%s = %s%s\n' "$(feature_name "$code")" "$cur" \
            "$( (( ${max:-0} > 0 )) && printf ' / %s' "$max" )"
    fi
}

cmd_set() {
    local code; code=$(code_for_name "$1") || die "Unknown feature '$1'."
    local raw=$2 target

    if [[ $BACKEND == backlight ]]; then
        [[ $code == 10 ]] || die "Backlight backend supports only Brightness."
        target=$raw
        [[ $raw =~ ^[+-][0-9]+$ ]] && { local c m; read -r c m <<<"$(bl_get)"; target=$(( c + raw )); }
        (( target < 0 )) && target=0; (( target > 100 )) && target=100
        bl_set "$target" || die "bl_set failed"
        printf '%s%s -> %s%s\n' "$C_GRN" "$(feature_name "$code")" "$target" "$C0"; return
    fi

    local kind; kind=$(feature_kind "$code")

    # Resolve the value
    if [[ $raw =~ ^[+-][0-9]+$ ]]; then
        local res; res=$(ddc_get "$code") || die "Cannot read current value for relative change."
        local cur _; read -r cur _ <<<"$res"
        target=$(( cur + raw ))
    elif [[ $raw =~ ^[0-9]+$ ]]; then
        target=$raw
    elif [[ $raw =~ ^0[xX][0-9a-fA-F]+$ ]]; then
        target=$(( raw ))
    else
        target=$(discrete_value_from_name "$code" "$raw") \
            || die "Cannot interpret '$raw' for $(feature_name "$code"). Try a number or a label like HDMI1."
    fi

    # Clamp range values
    if [[ $kind == range ]]; then
        local res; res=$(ddc_get "$code") && { local _ max; read -r _ max <<<"$res"; (( max > 0 )) && { (( target < 0 )) && target=0; (( target > max )) && target=$max; }; }
    fi

    ddc_set "$code" "$target" || die "SetVCP failed for 0x$code. Check: ddcutil setvcp $code $target"
    printf '%s%s -> %s%s\n' "$C_GRN" "$(feature_name "$code")" "$target" "$C0"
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
   Dell: Menu > Others > DDC/CI > Enable
   LG:   Menu > General > DDC/CI > On
   BenQ: Menu > System > DDC/CI > On

${C_BOLD}Troubleshooting${C0}
   - Internal laptop panels have no DDC/CI; the backlight backend handles them.
   - DisplayLink docks and active adapters often block the DDC channel.
   - AMD GPU: may need  kernel param  amdgpu.dcdebugmask=0x10  (rare).
   - Run 'ddcutil environment' for a full diagnostic.
EOF
}

# ----------------------------------------------------------------------- TUI

declare -a T_CODE=() T_NAME=() T_KIND=() T_CUR=() T_MAX=()
SEL=0
STATUS="Ready."
ARMED=""      # code awaiting Enter confirmation (destructive features)

# Codes that are destructive and require a second Enter press.
needs_confirm() {
    case "${1^^}" in D6|04|05|08) return 0 ;; esac; return 1
}

# Build the feature list for the current display.
load_features() {
    T_CODE=(); T_NAME=(); T_KIND=(); T_CUR=(); T_MAX=()

    if [[ $BACKEND == backlight ]]; then
        local cur max; read -r cur max <<<"$(bl_get)"
        T_CODE=(10); T_NAME=("Brightness  (backlight)"); T_KIND=(range)
        T_CUR=("$cur"); T_MAX=("$max")
        return
    fi

    load_caps "$DISPLAY_NUM" || true

    local supported="${CAPS_CODES[$DISPLAY_NUM]:-}"

    # Build working list: known features first, then raw VCP codes if --raw.
    local entries=() f
    for f in "${FEATURES[@]}"; do entries+=("$f"); done

    if (( SHOW_RAW )) && [[ -n $supported ]]; then
        local code
        while IFS= read -r code; do
            [[ -z $code ]] && continue
            local found=0 x
            for x in "${FEATURES[@]}"; do IFS='|' read -r a _ _ <<<"$x"; [[ ${a^^} == "$code" ]] && found=1; done
            (( found )) || entries+=("$code|$(feature_name "$code")|range")
        done <<<"$supported"
    fi

    for f in "${entries[@]}"; do
        IFS='|' read -r code name kind <<<"$f"
        code=${code^^}

        # Skip if monitor's caps say it doesn't support this code
        if [[ -n $supported ]] && ! grep -qx "$code" <<<"$supported"; then continue; fi

        if [[ $kind == action ]]; then
            T_CODE+=("$code"); T_NAME+=("$name"); T_KIND+=(action)
            T_CUR+=(0); T_MAX+=(0)
            continue
        fi

        local res; res=$(ddc_get "$code") || continue
        local cur max; read -r cur max <<<"$res"
        T_CODE+=("$code"); T_NAME+=("$name"); T_KIND+=("$kind")
        T_CUR+=("$cur"); T_MAX+=("${max:-0}")
    done
}

draw() {
    printf '\e[H\e[2J'

    # Header
    local backend_label
    if [[ $BACKEND == ddc ]]; then
        local idx=0 i
        for i in "${!DISP_NUMS[@]}"; do [[ ${DISP_NUMS[$i]} == "$DISPLAY_NUM" ]] && idx=$i; done
        backend_label="DDC/CI  display $DISPLAY_NUM / ${#DISP_NUMS[@]}"
        local mon_name="${DISP_NAMES[$idx]:-unknown}"
        printf '  %s%sMonitor OSD%s  %s%s%s\n' "$C_BOLD" "$C_CYN" "$C0" "$C_DIM" "$backend_label" "$C0"
        printf '  %s%s%s\n' "$C_DIM" "$(printf '─%.0s' {1..64})" "$C0"
        printf '  Monitor : %s%s%s' "$C_YEL" "$mon_name" "$C0"
        if (( ${#DISP_NUMS[@]} > 1 )); then
            printf '   %s[Tab] switch display%s' "$C_DIM" "$C0"
        fi
        printf '\n\n'
    else
        backend_label="sysfs backlight"
        printf '  %s%sMonitor OSD%s  %s%s%s\n' "$C_BOLD" "$C_CYN" "$C0" "$C_DIM" "$backend_label" "$C0"
        printf '  %s%s%s\n' "$C_DIM" "$(printf '─%.0s' {1..64})" "$C0"
        printf '  Panel   : %s%s%s\n\n' "$C_YEL" "$(basename "$BL_PATH")" "$C0"
    fi

    if (( ${#T_CODE[@]} == 0 )); then
        printf '  %sNo features responded. Check DDC/CI is enabled in the monitor OSD.%s\n' "$C_RED" "$C0"
        printf '  %sRun: ddcutil detect    or press r to retry.%s\n' "$C_DIM" "$C0"
    fi

    local i bar val line fill
    if (( ${#T_CODE[@]} > 0 )); then
        for i in "${!T_CODE[@]}"; do
            case "${T_KIND[$i]}" in
                action)   val="[Enter]" ;;
                discrete) val=$(discrete_label "${T_CODE[$i]}" "${T_CUR[$i]}") ;;
                *)        val="${T_CUR[$i]}" ;;
            esac
            bar=""
            if [[ ${T_KIND[$i]} == range ]] && (( ${T_MAX[$i]} > 0 )); then
                fill=$(( 20 * T_CUR[i] / T_MAX[i] ))
                bar="[$(printf '#%.0s' $(seq 1 $fill 2>/dev/null))$(printf '.%.0s' $(seq 1 $(( 20 - fill )) 2>/dev/null))]"
            fi
            line=$(printf '  %s %-26s %-16s %s' \
                "$( [[ $i -eq $SEL ]] && echo '>' || echo ' ')" \
                "${T_NAME[$i]}" "$val" "$bar")
            if   [[ $i -eq $SEL ]];               then printf '%s%s%s\n' "$C_SEL" "$line" "$C0"
            elif [[ ${T_KIND[$i]} == action ]];    then printf '%s%s%s\n' "$C_MAG" "$line" "$C0"
            else printf '%s\n' "$line"; fi
        done
    fi

    printf '\n  %s%s%s\n' "$C_DIM" "$(printf '─%.0s' {1..64})" "$C0"
    printf '  %s↑/↓ select   ←/→ adjust   PgUp/PgDn ±10   Home/End min/max%s\n' "$C_DIM" "$C0"
    printf '  %sEnter cycle/apply   Tab display   r refresh   ? help   q quit%s\n\n' "$C_DIM" "$C0"
    printf '  %s\n' "$STATUS"
}

apply_change() {
    local step=$1
    (( ${#T_CODE[@]} == 0 )) && return
    local i=$SEL
    local code=${T_CODE[$i]} kind=${T_KIND[$i]} cur=${T_CUR[$i]} max=${T_MAX[$i]}

    # Destructive features need a second Enter to confirm
    if needs_confirm "$code" && [[ $step == enter ]]; then
        if [[ $ARMED != "$code" ]]; then
            ARMED=$code
            STATUS="${C_YEL}⚠  ${T_NAME[$i]} is destructive. Press Enter again to confirm.${C0}"
            return
        fi
        ARMED=""
        # fall through to execute
    fi

    case $kind in
    action)
        [[ $step == enter ]] || { STATUS="Press Enter to run '${T_NAME[$i]}'."; return; }
        if set_val "$code" 1; then
            STATUS="${C_GRN}✓ ${T_NAME[$i]} sent.${C0}"
            sleep 0.5; load_features
        else
            STATUS="${C_RED}✗ ${T_NAME[$i]} failed.${C0}"
        fi
        ;;
    discrete)
        local vals=(); mapfile -t vals < <(discrete_values_for "$code")
        if (( ${#vals[@]} == 0 )); then STATUS="No known values for ${T_NAME[$i]}."; return; fi
        local idx=0 k
        for k in "${!vals[@]}"; do [[ ${vals[$k]} -eq $cur ]] && idx=$k && break; done
        local delta
        case $step in
            enter) delta=1 ;;
            min)   delta=$(( -idx )) ;;
            max)   delta=$(( ${#vals[@]} - 1 - idx )) ;;
            *)     delta=$(( step > 0 ? 1 : -1 )) ;;
        esac
        local n=$(( (idx + delta) % ${#vals[@]} ))
        (( n < 0 )) && n=$(( n + ${#vals[@]} ))
        local new=${vals[$n]}
        if set_val "$code" "$new"; then
            T_CUR[$i]=$new
            STATUS="${C_GRN}✓ ${T_NAME[$i]} = $(discrete_label "$code" "$new")${C0}"
        else
            STATUS="${C_RED}✗ Failed to set ${T_NAME[$i]}.${C0}"
        fi
        ;;
    *)  # range
        (( max <= 0 )) && max=100
        local new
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
        elif set_val "$code" "$new"; then
            T_CUR[$i]=$new
            local pct=""
            (( max > 0 )) && pct="  $(( new * 100 / max ))%"
            STATUS="${C_GRN}✓ ${T_NAME[$i]} = $new / $max$pct${C0}"
        else
            STATUS="${C_RED}✗ Failed to set ${T_NAME[$i]}.${C0}"
        fi
        ;;
    esac
}

next_display() {
    [[ $BACKEND == ddc ]] || { STATUS="Only one panel (backlight backend)."; return; }
    (( ${#DISP_NUMS[@]} < 2 )) && { STATUS="Only one display detected."; return; }
    local idx=0 k
    for k in "${!DISP_NUMS[@]}"; do [[ ${DISP_NUMS[$k]} == "$DISPLAY_NUM" ]] && idx=$k && break; done
    DISPLAY_NUM=${DISP_NUMS[$(( (idx + 1) % ${#DISP_NUMS[@]} ))]}
    SEL=0; ARMED=""
    STATUS="Loading display $DISPLAY_NUM..."; draw
    load_caps "$DISPLAY_NUM" || true
    load_features
    STATUS="Switched to display $DISPLAY_NUM: ${DISP_NAMES[$(( (idx + 1) % ${#DISP_NUMS[@]} ))]:-}."
}

tui() {
    [[ -t 0 ]] || die "Interactive mode needs a terminal."
    local restore_tty; restore_tty=$(stty -g 2>/dev/null)
    _cleanup() { stty "$restore_tty" 2>/dev/null; printf '\e[?25h'; printf '\n'; }
    trap _cleanup EXIT INT TERM HUP
    printf '\e[?25l'

    STATUS="Loading monitor data..."; draw
    load_features
    STATUS="Ready.  ${C_DIM}(? for help)${C0}"

    local key seq
    while :; do
        draw
        IFS= read -rsn1 key || break

        # Escape sequences (arrow keys, page, home/end)
        if [[ $key == $'\e' ]]; then
            IFS= read -rsn2 -t 0.08 seq || seq=""
            key+="$seq"
            if [[ $key =~ $'\e'\[[156] || $key == $'\e[1' || $key == $'\e[4' ]]; then
                IFS= read -rsn1 -t 0.08 seq || seq=""
                key+="$seq"
            fi
        fi

        case "$key" in
            # Navigation (also cancels pending confirm)
            $'\e[A'|$'\eOA')
                (( ${#T_CODE[@]} )) && SEL=$(( (SEL - 1 + ${#T_CODE[@]}) % ${#T_CODE[@]} ))
                ARMED="" ;;
            $'\e[B'|$'\eOB')
                (( ${#T_CODE[@]} )) && SEL=$(( (SEL + 1) % ${#T_CODE[@]} ))
                ARMED="" ;;
            # Adjust
            $'\e[D'|$'\eOD')  apply_change -1 ;;
            $'\e[C'|$'\eOC')  apply_change 1 ;;
            $'\e[5~')         apply_change 10 ;;
            $'\e[6~')         apply_change -10 ;;
            $'\e[H'|$'\e[1~'|$'\eOH') apply_change min ;;
            $'\e[F'|$'\e[4~'|$'\eOF') apply_change max ;;
            # Apply / confirm (ARMED state is preserved across iterations)
            ''|$'\r'|$'\n')   apply_change enter ;;
            # Other
            $'\t')    ARMED=""; next_display ;;
            r|R)      ARMED=""; STATUS="Refreshing..."; draw; load_features
                      STATUS="Refreshed from hardware." ;;
            q|Q|$'\e') break ;;
            '?')      ARMED=""
                      STATUS="${C_DIM}Changes go to the monitor hardware and persist. Restore* entries reset settings.${C0}" ;;
        esac
    done

    _cleanup; trap - EXIT INT TERM HUP
    printf 'Bye.\n'
}

# ----------------------------------------------------------------------- main
ACTION=tui
ARG1="" ARG2=""
while (( $# )); do
    case "$1" in
        --list|-l)    ACTION=list ;;
        --caps|-c)    ACTION=caps ;;
        --get|-g)     ACTION=get;  ARG1=${2:-}; shift ;;
        --set|-s)     ACTION=set;  ARG1=${2:-}; ARG2=${3:-}; shift 2 ;;
        --setup)      ACTION=setup ;;
        --raw)        SHOW_RAW=1 ;;
        --display|-d) DISPLAY_NUM=${2:-}; shift ;;
        --sleep)      DDC_SLEEP=${2:-0.5}; shift ;;
        --help|-h)    sed -n '2,55p' "$0" | sed 's/^#[[:space:]]\?//'; exit 0 ;;
        *) die "Unknown argument '$1'  (try --help)" ;;
    esac
    shift
done

[[ $ACTION == setup ]] && { cmd_setup; exit 0; }

select_backend

case $ACTION in
    list)  cmd_list ;;
    caps)  cmd_caps ;;
    get)   [[ -n $ARG1 ]] || die "--get requires a feature name or hex code (e.g. brightness, 0x10)"
           cmd_get "$ARG1" ;;
    set)   [[ -n $ARG1 && -n $ARG2 ]] || die "--set requires a feature and a value (e.g. --set brightness 40)"
           cmd_set "$ARG1" "$ARG2" ;;
    tui)   tui ;;
esac
