#!/usr/bin/env bash
# sysinfo.sh — консольный системный монитор.
# Только чтение: /proc, /sys, /etc/os-release, df, ps, ip. Ничего не изменяет.
# Управление: q или Esc — выход, r — обновить сейчас.
# Переменная SYSINFO_REFRESH задаёт период автообновления в секундах (по умолчанию 2).

set -u

REFRESH="${SYSINFO_REFRESH:-2}"
if [[ ! $REFRESH =~ ^[0-9]+$ ]] || (( REFRESH < 1 )); then
    REFRESH=2
fi

IS_TTY=0
if [[ -t 1 ]]; then
    IS_TTY=1
fi

# ---------------------------------------------------------------------------
# Оформление
# ---------------------------------------------------------------------------

C_RESET= C_BOLD= C_DIM= C_RED= C_GREEN= C_YELLOW= C_BLUE= C_MAGENTA= C_CYAN=
if (( IS_TTY )) && [[ ${TERM:-dumb} != dumb && -z ${NO_COLOR:-} ]]; then
    C_RESET=$'\033[0m'
    C_BOLD=$'\033[1m'
    C_DIM=$'\033[2m'
    C_RED=$'\033[31m'
    C_GREEN=$'\033[32m'
    C_YELLOW=$'\033[33m'
    C_BLUE=$'\033[34m'
    C_MAGENTA=$'\033[35m'
    C_CYAN=$'\033[36m'
fi

UTF8=0
if (( IS_TTY )) && [[ $(locale charmap 2>/dev/null) == UTF-8* ]]; then
    UTF8=1
fi

if (( UTF8 )); then
    BAR_FULL='█'
    BAR_EMPTY='░'
    RULE_CHAR='─'
    RULE2='──'
    DOT='·'
    DASH='—'
    DEG='°C'
    ARROW_DOWN='↓'
    ARROW_UP='↑'
else
    BAR_FULL='#'
    BAR_EMPTY='.'
    RULE_CHAR='-'
    RULE2='--'
    DOT='|'
    DASH='-'
    DEG='C'
    ARROW_DOWN='RX'
    ARROW_UP='TX'
fi

W=80
H=24
get_size() {
    if (( IS_TTY )); then
        local sz rows=0 cols=0
        sz=$(stty size 2>/dev/null) || sz=
        if [[ $sz =~ ^([0-9]+)[[:space:]]+([0-9]+)$ ]]; then
            rows=${BASH_REMATCH[1]}
            cols=${BASH_REMATCH[2]}
        fi
        if (( rows < 10 || cols < 40 )); then
            cols=$(tput cols 2>/dev/null) || cols=0
            rows=$(tput lines 2>/dev/null) || rows=0
            [[ $cols =~ ^[0-9]+$ ]] || cols=0
            [[ $rows =~ ^[0-9]+$ ]] || rows=0
            (( cols >= 40 )) || cols=80
            (( rows >= 10 )) || rows=24
        fi
        H=$rows
        W=$cols
        (( W < 40 )) && W=40
        (( W > 300 )) && W=300
        (( H < 10 )) && H=10
    else
        W=100
        H=200
    fi
}

cleanup() {
    if (( IS_TTY )); then
        printf '%s\033[?25h\033[?1049l' "$C_RESET"
    fi
}
trap cleanup EXIT
trap 'exit 0' INT TERM HUP

# ---------------------------------------------------------------------------
# Вспомогательные функции
# ---------------------------------------------------------------------------

repeat_char() {
    local ch=$1 n=$2 out=
    [[ $n =~ ^[0-9]+$ ]] || n=0
    while (( n > 0 )); do
        out+=$ch
        (( n-- ))
    done
    printf '%s' "$out"
}

pad_right() {
    local s=$1 w=$2 n
    n=$(( w - ${#s} ))
    (( n < 0 )) && n=0
    printf '%s%s' "$s" "$(repeat_char ' ' "$n")"
}

# Обрезает строку до max видимых символов, не разрывая ANSI-последовательности.
fit_line() {
    local s=$1 max=$2
    local out= vis=0 i=0 n=${#s} ch
    while (( i < n && vis < max )); do
        ch=${s:i:1}
        if [[ $ch == $'\033' ]]; then
            out+=$ch
            i=$(( i + 1 ))
            while (( i < n )); do
                ch=${s:i:1}
                out+=$ch
                i=$(( i + 1 ))
                [[ $ch == m ]] && break
            done
        else
            out+=$ch
            i=$(( i + 1 ))
            vis=$(( vis + 1 ))
        fi
    done
    out+=$C_RESET
    printf '%s' "$out"
}

bar_color() {
    local p=$1
    if (( p >= 85 )); then
        printf '%s' "$C_RED"
    elif (( p >= 60 )); then
        printf '%s' "$C_YELLOW"
    else
        printf '%s' "$C_GREEN"
    fi
}

make_bar() {
    local p=$1 w=$2 fill
    [[ $p =~ ^-?[0-9]+$ ]] || p=0
    (( p < 0 )) && p=0
    (( p > 100 )) && p=100
    fill=$(( (p * w + 50) / 100 ))
    (( fill > w )) && fill=$w
    printf '%s%s%s%s%s' \
        "$(bar_color "$p")" "$(repeat_char "$BAR_FULL" "$fill")" \
        "$C_DIM" "$(repeat_char "$BAR_EMPTY" "$((w - fill))")" "$C_RESET"
}

calc_pct() {
    local used=$1 total=$2
    awk -v u="$used" -v t="$total" 'BEGIN {
        if (t <= 0) { print 0; exit }
        p = u * 100 / t
        if (p < 0) p = 0
        if (p > 100) p = 100
        printf "%d", p + 0.5
    }'
}

human_kb() {
    awk -v v="${1:-0}" 'BEGIN {
        split("KiB MiB GiB TiB PiB", u, " ")
        i = 1
        while (v >= 1024 && i < 5) { v /= 1024; i++ }
        if (i == 1) printf "%.0f %s", v, u[i]
        else printf "%.1f %s", v, u[i]
    }'
}

human_pair_kb() {
    awk -v u="${1:-0}" -v t="${2:-0}" 'BEGIN {
        split("KiB MiB GiB TiB PiB", n, " ")
        i = 1
        while (t >= 1024 && i < 5) { u /= 1024; t /= 1024; i++ }
        if (i == 1) printf "%.0f/%.0f %s", u, t, n[i]
        else printf "%.1f/%.1f %s", u, t, n[i]
    }'
}

human_bytes() {
    awk -v v="${1:-0}" 'BEGIN {
        split("B KiB MiB GiB TiB PiB", u, " ")
        i = 1
        while (v >= 1024 && i < 6) { v /= 1024; i++ }
        if (i == 1) printf "%.0f %s", v, u[i]
        else printf "%.1f %s", v, u[i]
    }'
}

fmt_uptime() {
    local raw=${1:-0} up d h m
    up=${raw%%.*}
    [[ $up =~ ^[0-9]+$ ]] || up=0
    d=$(( up / 86400 ))
    h=$(( (up % 86400) / 3600 ))
    m=$(( (up % 3600) / 60 ))
    if (( d > 0 )); then
        printf '%d д %d ч %d мин' "$d" "$h" "$m"
    elif (( h > 0 )); then
        printf '%d ч %d мин' "$h" "$m"
    else
        printf '%d мин' "$m"
    fi
}

status_ru() {
    case $1 in
        Charging) printf 'заряжается' ;;
        Discharging) printf 'разряжается' ;;
        Full) printf 'заряжена' ;;
        "Not charging") printf 'не заряжается' ;;
        Unknown|"") printf 'неизвестно' ;;
        *) printf '%s' "$1" ;;
    esac
}

# ---------------------------------------------------------------------------
# CPU
# ---------------------------------------------------------------------------

cpu_names=()
cpu_totals=()
cpu_idles=()
cpu_pct=()
prev_totals=()
prev_idles=()

read_cpu_stats() {
    local line total idle j
    local -a fields
    cpu_names=()
    cpu_totals=()
    cpu_idles=()
    while IFS= read -r line; do
        [[ $line == cpu[0-9]* ]] || continue
        read -r -a fields <<< "$line"
        total=0
        for j in 1 2 3 4 5 6 7 8; do
            total=$(( total + ${fields[j]:-0} ))
        done
        idle=$(( ${fields[4]:-0} + ${fields[5]:-0} ))
        cpu_names+=("${fields[0]}")
        cpu_totals+=("$total")
        cpu_idles+=("$idle")
    done < /proc/stat
}

calc_cpu() {
    local i t d pt pi
    cpu_pct=()
    for i in "${!cpu_totals[@]}"; do
        pt=${prev_totals[i]:-${cpu_totals[i]}}
        pi=${prev_idles[i]:-${cpu_idles[i]}}
        t=$(( cpu_totals[i] - pt ))
        d=$(( cpu_idles[i] - pi ))
        if (( t > 0 )); then
            cpu_pct[i]=$(( (t - d) * 100 / t ))
            (( cpu_pct[i] < 0 )) && cpu_pct[i]=0
            (( cpu_pct[i] > 100 )) && cpu_pct[i]=100
        else
            cpu_pct[i]=0
        fi
    done
}

remember_cpu() {
    prev_totals=("${cpu_totals[@]}")
    prev_idles=("${cpu_idles[@]}")
}

cpu_total_pct() {
    local i t d pt pi tsum=0 dsum=0
    for i in "${!cpu_totals[@]}"; do
        pt=${prev_totals[i]:-${cpu_totals[i]}}
        pi=${prev_idles[i]:-${cpu_idles[i]}}
        t=$(( cpu_totals[i] - pt ))
        d=$(( cpu_idles[i] - pi ))
        if (( t > 0 )); then
            tsum=$(( tsum + t ))
            dsum=$(( dsum + d ))
        fi
    done
    if (( tsum > 0 )); then
        printf '%d' "$(( (tsum - dsum) * 100 / tsum ))"
    else
        printf '0'
    fi
}

get_freq_mhz() {
    local f v max=0
    for f in /sys/devices/system/cpu/cpu[0-9]*/cpufreq/scaling_cur_freq; do
        [[ -r $f ]] || continue
        v=$(cat "$f" 2>/dev/null) || continue
        [[ $v =~ ^[0-9]+$ ]] || continue
        v=$(( v / 1000 ))
        (( v > max )) && max=$v
    done
    printf '%d' "$max"
}

# ---------------------------------------------------------------------------
# Температуры
# ---------------------------------------------------------------------------

tname=()
tvals=()
tmax=()

collect_temps() {
    tname=()
    tvals=()
    tmax=()
    local h i raw c name vals maxv count z type
    for h in /sys/class/hwmon/hwmon*; do
        [[ -r $h/name ]] || continue
        name=$(cat "$h/name" 2>/dev/null) || name=${h##*/}
        vals=()
        maxv=-999
        count=0
        for i in "$h"/temp*_input; do
            [[ -r $i ]] || continue
            raw=$(cat "$i" 2>/dev/null) || continue
            [[ $raw =~ ^-?[0-9]+$ ]] || continue
            (( raw < -100000 || raw > 200000 )) && continue
            c=$(( (raw + 500) / 1000 ))
            vals+=("$c")
            (( c > maxv )) && maxv=$c
            (( count >= 3 )) && break
            count=$(( count + 1 ))
        done
        (( count > 0 )) || continue
        tname+=("$name")
        tvals+=("${vals[*]}")
        tmax+=("$maxv")
    done
    for z in /sys/class/thermal/thermal_zone*; do
        [[ -r $z/temp ]] || continue
        type=$(cat "$z/type" 2>/dev/null) || type="zone"
        if (( ${#tname[@]} > 0 )) && [[ $type == acpitz ]]; then
            continue
        fi
        raw=$(cat "$z/temp" 2>/dev/null) || continue
        [[ $raw =~ ^-?[0-9]+$ ]] || continue
        (( raw < -100000 || raw > 200000 )) && continue
        c=$(( (raw + 500) / 1000 ))
        tname+=("$type")
        tvals+=("$c")
        tmax+=("$c")
    done
}

# ---------------------------------------------------------------------------
# Рендер
# ---------------------------------------------------------------------------

out=()
frame_lines=()
prev_lines=()
prev_w=0
prev_h=0

rule() {
    local label=$1 pad
    pad=$(( W - ${#label} - 5 ))
    (( pad < 1 )) && pad=1
    out+=("${C_DIM}${RULE2} ${C_RESET}${C_BOLD}${C_BLUE}${label}${C_RESET}${C_DIM} $(repeat_char "$RULE_CHAR" "$pad")${C_RESET}")
}

render_header() {
    local host os kernel up now
    host=$(cat /proc/sys/kernel/hostname 2>/dev/null)
    host=${host:-неизвестно}
    os=$(awk '/^PRETTY_NAME=/ { sub(/^PRETTY_NAME=/, ""); print; exit }' /etc/os-release 2>/dev/null)
    os=${os#\"}
    os=${os%\"}
    os=${os:-Linux}
    kernel=$(uname -r 2>/dev/null) || kernel="?"
    local up_raw
    read -r up_raw _ < /proc/uptime 2>/dev/null || true
    up=$(fmt_uptime "${up_raw:-0}")
    now=$(date '+%H:%M:%S' 2>/dev/null) || now="--:--:--"
    out+=(" ${C_BOLD}${C_CYAN}СИСТЕМНЫЙ МОНИТОР${C_RESET} ${C_DIM}${DOT} ${host} ${DOT} ${now}${C_RESET}")
    out+=(" ${C_DIM}${os} ${DOT} ядро ${kernel} ${DOT} uptime ${up}${C_RESET}")
}

render_cpu() {
    local model cores freq cp load1=0 load2=0 load3=0 rest line i shown=0 extra=0
    local maxmodel label
    rule "CPU"
    model=$(awk -F: '/^(model name|Hardware|Processor)[[:space:]]*:/ {sub(/^[ \t]+/, "", $2); sub(/[ \t]+$/, "", $2); print $2; exit}' /proc/cpuinfo 2>/dev/null)
    model=${model:-неизвестный процессор}
    cores=${#cpu_names[@]}
    (( cores > 0 )) || cores=$(nproc 2>/dev/null || printf '0')
    freq=$(get_freq_mhz)
    maxmodel=$(( W - 32 ))
    (( maxmodel < 12 )) && maxmodel=12
    if (( ${#model} > maxmodel )); then
        model="${model:0:maxmodel-3}..."
    fi
    out+=(" ${C_BOLD}${model}${C_RESET}${C_DIM} ${DOT} ${cores} ядер ${DOT} ${freq} МГц${C_RESET}")

    read -r load1 load2 load3 rest < /proc/loadavg 2>/dev/null || true
    load1=${load1:-0}
    load2=${load2:-0}
    load3=${load3:-0}
    cp=$(cpu_total_pct)
    out+=(" CPU [$(make_bar "$cp" 20)] ${cp}%   ${C_DIM}load: ${load1} ${load2} ${load3}${C_RESET}")

    line=" ${C_DIM}ядра:${C_RESET} "
    for i in "${!cpu_pct[@]}"; do
        if (( shown >= 8 )); then
            extra=$(( ${#cpu_pct[@]} - shown ))
            break
        fi
        label=${cpu_names[i]#cpu}
        (( shown > 0 )) && line+="  "
        line+="${label}:${cpu_pct[i]}%"
        shown=$(( shown + 1 ))
    done
    if (( shown == 0 )); then
        line+="нет данных"
    elif (( extra > 0 )); then
        line+="  +${extra}"
    fi
    out+=("$line")
}

render_memory() {
    local vals mem_total mem_avail swap_total swap_free
    local mem_used mem_pct swap_used swap_pct bw1=14 bw2=8 line
    (( W >= 90 )) && { bw1=20; bw2=12; }
    vals=$(awk '
        /^MemTotal:/     { mt = $2 }
        /^MemAvailable:/ { ma = $2 }
        /^MemFree:/      { mf = $2 }
        /^SwapTotal:/    { st = $2 }
        /^SwapFree:/     { sf = $2 }
        END {
            if (ma == "") ma = mf
            print mt + 0, ma + 0, st + 0, sf + 0
        }
    ' /proc/meminfo 2>/dev/null) || vals="0 0 0 0"
    read -r mem_total mem_avail swap_total swap_free <<< "${vals:-0 0 0 0}"
    mem_used=$(( mem_total - mem_avail ))
    (( mem_used < 0 )) && mem_used=0
    mem_pct=$(calc_pct "$mem_used" "$mem_total")
    line=" RAM [$(make_bar "$mem_pct" "$bw1")] ${mem_pct}% $(human_pair_kb "$mem_used" "$mem_total")"
    if (( swap_total > 0 )); then
        swap_used=$(( swap_total - swap_free ))
        (( swap_used < 0 )) && swap_used=0
        swap_pct=$(calc_pct "$swap_used" "$swap_total")
        line+="   Swap [$(make_bar "$swap_pct" "$bw2")] ${swap_pct}% $(human_pair_kb "$swap_used" "$swap_total")"
    else
        line+="   ${C_DIM}Swap: нет${C_RESET}"
    fi
    out+=("$line")
}

render_temps() {
    local n i j tmp line g vv nm shown=0 extra=0
    collect_temps
    n=${#tname[@]}
    if (( n == 0 )); then
        out+=(" ${C_DIM}Температуры: датчики не найдены${C_RESET}")
        return
    fi
    for (( i = 0; i < n - 1; i++ )); do
        for (( j = i + 1; j < n; j++ )); do
            if (( tmax[j] > tmax[i] )); then
                tmp=${tmax[i]}; tmax[i]=${tmax[j]}; tmax[j]=$tmp
                tmp=${tname[i]}; tname[i]=${tname[j]}; tname[j]=$tmp
                tmp=${tvals[i]}; tvals[i]=${tvals[j]}; tvals[j]=$tmp
            fi
        done
    done
    line=" Температуры: "
    for (( i = 0; i < n; i++ )); do
        nm=${tname[i]}
        if (( ${#nm} > 14 )); then
            nm="${nm:0:11}..."
        fi
        vv=${tvals[i]// /\/}
        g="${nm}: ${vv}${DEG}"
        if (( ${#line} + ${#g} + 3 > W )); then
            extra=$(( n - i ))
            break
        fi
        (( shown > 0 )) && line+=" ${DOT} "
        line+="$g"
        shown=$(( shown + 1 ))
    done
    if (( shown == 0 )); then
        nm=${tname[0]}
        vv=${tvals[0]// /\/}
        line+="${nm}: ${vv}${DEG}"
        if (( ${#line} > W )); then
            line="${line:0:W-4}..."
        fi
    elif (( extra > 0 )); then
        line+=" +${extra}"
    fi
    out+=("$line")
}

render_disks() {
    rule "ДИСКИ"
    local max_disks=3 rows mnt dev used pct size mnt_show dev_show color line
    (( H >= 30 )) && max_disks=6
    (( H < 20 )) && max_disks=1
    if ! command -v df >/dev/null 2>&1; then
        out+=(" ${C_DIM}df недоступен${C_RESET}")
        return
    fi
    rows=$(df -P -k -x tmpfs -x devtmpfs -x squashfs -x iso9660 -x efivarfs 2>/dev/null |
        awk 'NR > 1 {
            pct = $5
            sub(/%/, "", pct)
            printf "%s|%s|%s|%s|%s\n", $6, $1, $3, pct, $2
        }' | sort -t'|' -k4,4nr | head -n "$max_disks")
    if [[ -z $rows ]]; then
        out+=(" ${C_DIM}нет доступных файловых систем${C_RESET}")
        return
    fi
    while IFS='|' read -r mnt dev used pct size; do
        [[ -n $mnt ]] || continue
        [[ $pct =~ ^[0-9]+$ ]] || pct=0
        [[ $used =~ ^[0-9]+$ ]] || used=0
        [[ $size =~ ^[0-9]+$ ]] || size=0
        mnt_show=$mnt
        (( ${#mnt_show} > 14 )) && mnt_show="${mnt_show:0:11}..."
        dev_show=$dev
        (( ${#dev_show} > 15 )) && dev_show="${dev_show:0:12}..."
        color=$C_GREEN
        (( pct >= 85 )) && color=$C_RED
        (( pct >= 60 && pct < 85 )) && color=$C_YELLOW
        line=$(printf ' %-14s %-15s [%s] %s%3s%%%s %s / %s' \
            "$mnt_show" "$dev_show" "$(make_bar "$pct" 12)" "$color" "$pct" "$C_RESET" \
            "$(human_kb "$used")" "$(human_kb "$size")")
        out+=("$line")
    done <<< "$rows"
}

get_gateway() {
    local hex
    hex=$(awk '$2 == "00000000" { print $3; exit }' /proc/net/route 2>/dev/null)
    [[ $hex =~ ^[0-9A-Fa-f]{8}$ ]] || return 0
    printf '%d.%d.%d.%d' \
        "$(( 16#${hex:6:2} ))" "$(( 16#${hex:4:2} ))" \
        "$(( 16#${hex:2:2} ))" "$(( 16#${hex:0:2} ))"
}

render_network() {
    local gw label max_ifaces=2 line name data state speed ipaddr rx tx count=0
    local -a f
    gw=$(get_gateway)
    if [[ -n $gw ]]; then
        label="СЕТЬ ${DOT} шлюз ${gw}"
    else
        label="СЕТЬ"
    fi
    rule "$label"
    (( H >= 30 )) && max_ifaces=3
    (( H < 20 )) && max_ifaces=1
    while IFS= read -r line; do
        (( count >= max_ifaces )) && break
        [[ $line == *:* ]] || continue
        name=${line%%:*}
        name=${name//[[:space:]]/}
        [[ -z $name || $name == lo ]] && continue
        data=${line#*:}
        read -r -a f <<< "$data"
        rx=${f[0]:-0}
        tx=${f[8]:-0}
        [[ $rx =~ ^[0-9]+$ ]] || rx=0
        [[ $tx =~ ^[0-9]+$ ]] || tx=0
        state=$(cat "/sys/class/net/${name}/operstate" 2>/dev/null) || state="?"
        speed=$(cat "/sys/class/net/${name}/speed" 2>/dev/null) || speed=""
        [[ $speed =~ ^[0-9]+$ ]] || speed=""
        (( ${speed:-0} > 0 )) || speed=""
        ipaddr=""
        if command -v ip >/dev/null 2>&1; then
            ipaddr=$(ip -o -4 addr show dev "$name" 2>/dev/null |
                awk 'NR == 1 { sub(/\/.*/, "", $4); print $4 }')
        fi
        local seg=" ${C_BOLD}${name}${C_RESET} ${state}"
        [[ -n $speed ]] && seg+=" ${DOT} ${speed} Мбит/с"
        [[ -n $ipaddr ]] && seg+=" ${DOT} ${ipaddr}"
        seg+=" ${DOT} ${ARROW_DOWN} $(human_bytes "$rx") ${ARROW_UP} $(human_bytes "$tx")"
        out+=("$seg")
        count=$(( count + 1 ))
    done < /proc/net/dev
    if (( count == 0 )); then
        out+=(" ${C_DIM}сетевые интерфейсы не найдены${C_RESET}")
    fi
}

render_battery() {
    local b cap status line
    for b in /sys/class/power_supply/BAT*; do
        [[ -r $b/capacity ]] || continue
        cap=$(cat "$b/capacity" 2>/dev/null) || continue
        [[ $cap =~ ^[0-9]+$ ]] || continue
        status=$(cat "$b/status" 2>/dev/null) || status="Unknown"
        line=" ${C_BOLD}Батарея ${b##*/}:${C_RESET} ${cap}% ${C_DIM}($(status_ru "$status"))${C_RESET}"
        out+=("$line")
    done
}

get_procs() {
    local sortkey=$1 n=$2 cw=$3
    ps -eo pid=,pcpu=,pmem=,comm= --sort="$sortkey" 2>/dev/null | head -n "$n" |
        awk -v cw="$cw" '{
            cmd = $4
            for (i = 5; i <= NF; i++) cmd = cmd " " $i
            w = cw - 18
            if (w < 4) w = 4
            if (length(cmd) > w) cmd = substr(cmd, 1, w)
            printf "%-7s%5s%5s %-*s\n", $1, $2, $3, w, cmd
        }'
}

render_processes() {
    local fixed=${#out[@]}
    local avail=$(( H - 1 - fixed ))
    (( avail > 22 )) && avail=22
    (( avail < 3 )) && return
    local rows=$(( avail - 2 ))
    (( rows < 1 )) && return
    local colw=$(( (W - 3) / 2 ))
    (( colw < 32 )) && colw=32
    rule "ПРОЦЕССЫ"
    local hdr="PID     CPU%  MEM%  КОМАНДА"
    hdr=$(pad_right "$hdr" "$colw")
    out+=(" ${C_DIM}${hdr} ${hdr}${C_RESET}")
    local -a pcpu=() pmem=()
    mapfile -t pcpu < <(get_procs -pcpu "$rows" "$colw")
    mapfile -t pmem < <(get_procs -pmem "$rows" "$colw")
    if (( ${#pcpu[@]} == 0 && ${#pmem[@]} == 0 )); then
        out+=(" ${C_DIM}ps недоступен или список процессов пуст${C_RESET}")
        return
    fi
    local i a b
    for (( i = 0; i < rows; i++ )); do
        a=${pcpu[i]:-}
        b=${pmem[i]:-}
        [[ -z $a && -z $b ]] && break
        a=$(pad_right "$a" "$colw")
        b=$(pad_right "$b" "$colw")
        out+=(" ${a} ${b}")
    done
}

render() {
    out=()
    render_header
    render_cpu
    render_memory
    render_temps
    render_disks
    render_network
    render_battery
    render_processes
    if (( ${#out[@]} > H - 1 )); then
        out=("${out[@]:0:H-1}")
    fi
    frame_lines=()
    local i
    for (( i = 0; i < ${#out[@]}; i++ )); do
        frame_lines+=("$(fit_line "${out[i]}" "$((W - 1))")")
    done
    if (( IS_TTY )); then
        frame_lines+=("$(fit_line " ${C_DIM}q/Esc ${DASH} выход ${DOT} r ${DASH} обновить ${DOT} автообновление ${REFRESH} с${C_RESET}" "$((W - 1))")")
    fi
}

# Полная отрисовка: очистить экран и напечатать все строки кадра.
print_full_frame() {
    printf '\033[H\033[2J'
    local i
    for (( i = 0; i < ${#frame_lines[@]}; i++ )); do
        printf '%s\n' "${frame_lines[i]}"
    done
}

# Частичное обновление: переписать только строки, изменившиеся с прошлого кадра.
update_frame() {
    local i
    for (( i = 0; i < ${#frame_lines[@]}; i++ )); do
        if [[ ${prev_lines[i]:-} != ${frame_lines[i]} ]]; then
            printf '\033[%d;1H%s\033[K' "$(( i + 1 ))" "${frame_lines[i]}"
        fi
    done
}

# ---------------------------------------------------------------------------
# Главный цикл
# ---------------------------------------------------------------------------

get_size

if [[ ! -d /proc || ! -r /proc/stat ]]; then
    printf 'Ошибка: /proc недоступен — скрипт рассчитан на Linux.\n'
    exit 1
fi

if (( IS_TTY )); then
    printf '\033[?1049h\033[?25l\033[2J\033[H'
fi

read_cpu_stats
remember_cpu
sleep 0.35

if (( IS_TTY )); then
    first=1
    while :; do
        get_size
        read_cpu_stats
        calc_cpu
        render
        if (( first )) || (( W != prev_w || H != prev_h )) || (( ${#frame_lines[@]} != ${#prev_lines[@]} )); then
            print_full_frame
        else
            update_frame
        fi
        first=0
        prev_w=$W
        prev_h=$H
        prev_lines=("${frame_lines[@]}")
        remember_cpu
        key=
        if IFS= read -r -s -n 1 -t "$REFRESH" key; then
            case $key in
                q|Q|$'\033'|$'\003'|$'\004') break ;;
                r|R) sleep 0.2 ;;
            esac
        fi
    done
else
    W=100
    H=200
    read_cpu_stats
    calc_cpu
    render
    for (( i = 0; i < ${#frame_lines[@]}; i++ )); do
        printf '%s\n' "${frame_lines[i]}"
    done
fi

exit 0
