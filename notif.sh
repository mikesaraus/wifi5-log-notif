#!/bin/sh
# Wifi5Soft Log Notification @Telegram
# https://github.com/mikesaraus/wifi5-log-notif
# Install/update: sh update.sh  (see update.sh --help). Settings: .env next to this file.
# Usage: notif.sh --list                    show the alert types and which are on
#        notif.sh --enable TYPE... | all     turn alert types on  (--disable: off)
#        notif.sh --action sendinfo          send the device report once (cron)
#        notif.sh                            follow the voucher log (daemon, /etc/init.d/notif)
# Default: only the device report is on; customer alerts are off until enabled.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ENV_FILE="${ENV_FILE:-$SCRIPT_DIR/.env}"
[ -f "$ENV_FILE" ] && . "$ENV_FILE"
CHAT_ID="${CHAT_ID:-}"
BOT_TOKEN="${BOT_TOKEN:-}"
DEBUG=${DEBUG:-0}
DRY_RUN=0

WIFI5="/mnt/wifi5"
LOG_DIR="${LOG_DIR:-$WIFI5/mainlogs}"
SALES_FILE="$WIFI5/sales/list"
VENDO_CONFIG="$WIFI5/config/vendo.json"
NOTIF_LOG="/var/log/notif.log"
FIFO="${FIFO:-/tmp/wifi5_logfifo}"
INACTIVITY=2
MAX_BUFFER_AGE=30

# Alert switches (1 = on, 0 = off), saved in notif.conf next to this script
NOTIF_CONF="${NOTIF_CONF:-$SCRIPT_DIR/notif.conf}"
NOTIF_SERVICE="${NOTIF_SERVICE:-/etc/init.d/notif}"
TYPES="report sale expired points trial"
NOTIF_REPORT=1; NOTIF_SALE=0; NOTIF_EXPIRED=0; NOTIF_POINTS=0; NOTIF_TRIAL=0
[ -f "$NOTIF_CONF" ] && . "$NOTIF_CONF"

. /usr/share/libubox/jshn.sh

system_log() {
    if [ "$DRY_RUN" -eq 1 ]; then echo "log: $1" >&2
    else echo "$(date '+%Y-%m-%d %H:%M:%S') - $1" >> "$NOTIF_LOG"; fi
}
debug_log() { [ "$DEBUG" -eq 1 ] && system_log "$1"; }

# /var/log is in RAM: keep the log under ~200 KB
trim_log() {
    [ -f "$NOTIF_LOG" ] || return 0
    [ "$(wc -c < "$NOTIF_LOG")" -gt 204800 ] || return 0
    tail -n 500 "$NOTIF_LOG" > "$NOTIF_LOG.tmp" && mv "$NOTIF_LOG.tmp" "$NOTIF_LOG"
}

type_var() { echo "NOTIF_$(echo "$1" | tr 'a-z' 'A-Z')"; }
is_on() { eval "[ \"\${$(type_var "$1"):-0}\" = 1 ]"; }
events_on() { for t in sale expired points trial; do is_on "$t" && return 0; done; return 1; }
type_desc() {
    case "$1" in
        report)  echo "Device report by cron, 4x a day (uptime, temp, CPU, RAM, sales today, ngrok)" ;;
        sale)    echo "Customer inserts coins / logs in / extends time (with sales today)" ;;
        expired) echo "Customer session expired" ;;
        points)  echo "Customer redeemed points" ;;
        trial)   echo "Customer trial login" ;;
    esac
}
list_types() {
    echo "Telegram alerts (settings: $NOTIF_CONF)"
    for t in $TYPES; do
        if is_on "$t"; then st="ON "; else st="off"; fi
        printf "  %-8s %s  %s\n" "$t" "$st" "$(type_desc "$t")"
    done
    echo "Change: $0 --enable TYPE... | --disable TYPE...   (TYPE: $TYPES, or all)"
}
save_conf() {
    {
        echo "# notif.sh alert switches: 1 = on, 0 = off. Change with notif.sh --enable/--disable TYPE"
        for t in $TYPES; do v=$(type_var "$t"); eval "echo \"$v=\${$v:-0}\""; done
    } > "$NOTIF_CONF.tmp" && mv "$NOTIF_CONF.tmp" "$NOTIF_CONF"
}
# set_types 1|0 TYPE...  (saves, and restarts the service if a customer alert changed)
set_types() {
    local val=$1 list="" t ev=0
    shift
    [ $# -gt 0 ] || { echo "Name at least one type: $TYPES, or all"; exit 2; }
    for t in "$@"; do [ "$t" = "all" ] && list="$list $TYPES" || list="$list $t"; done
    for t in $list; do
        case " $TYPES " in *" $t "*) ;; *) echo "Unknown type: $t (types: $TYPES, or all)"; exit 2 ;; esac
        eval "$(type_var "$t")=$val"
        [ "$t" != "report" ] && ev=1
    done
    save_conf
    list_types
    if [ "$ev" = 1 ] && [ -x "$NOTIF_SERVICE" ]; then
        "$NOTIF_SERVICE" restart >/dev/null 2>&1 && echo "Service restarted to apply the change"
    fi
}

get_logfile() {
    echo "$LOG_DIR/voucher-$(date +%d-%m-%Y).txt"
}

# Sets VENDO_NAME (main vendo name, default PISOWIFI) and SUB_COUNT (sub-vendos)
load_vendo_config() {
    VENDO_NAME=""; SUB_COUNT=0
    if [ -r "$VENDO_CONFIG" ] && json_load "$(cat "$VENDO_CONFIG")" 2>/dev/null \
        && json_select sub 2>/dev/null && json_get_keys subkeys; then
        for k in $subkeys; do
            if [ "$k" = "main" ]; then
                json_select main 2>/dev/null && { json_get_var VENDO_NAME name; json_select ..; }
            else
                SUB_COUNT=$((SUB_COUNT + 1))
            fi
        done
    fi
    VENDO_NAME=$(printf "%s" "$VENDO_NAME" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | tr -d '\r\n')
    [ -n "$VENDO_NAME" ] || VENDO_NAME="PISOWIFI"
}

# Sets MAIN_SALES, OTHER_SALES, TOTAL_SALES for today, formatted 0.00
load_sales() {
    local today v amt m=0 o=0
    today=$(date +%d-%m-%Y)
    if [ -r "$SALES_FILE" ] && json_load "$(cat "$SALES_FILE")" 2>/dev/null && json_get_keys vendos; then
        for v in $vendos; do
            json_select "$v" 2>/dev/null || continue
            amt=; json_get_var amt "$today" 2>/dev/null
            json_select ..
            case "$amt" in ''|*[!0-9.]*) amt=0 ;; esac
            if [ "$v" = "main" ]; then m=$amt
            else o=$(awk -v a="$o" -v b="$amt" 'BEGIN{print a+b}'); fi
        done
    fi
    MAIN_SALES=$(awk -v x="$m" 'BEGIN{printf "%.2f", x}')
    OTHER_SALES=$(awk -v x="$o" 'BEGIN{printf "%.2f", x}')
    TOTAL_SALES=$(awk -v a="$m" -v b="$o" 'BEGIN{printf "%.2f", a+b}')
}

# Sets NGROK_HTTP and NGROK_TCP (first public URL of each kind, or N/A)
load_ngrok() {
    NGROK_HTTP="N/A"; NGROK_TCP="N/A"
    for port in 4040 4041; do
        for u in $(wget -T 2 -qO- "http://127.0.0.1:$port/api/tunnels" 2>/dev/null \
                   | grep -o '"public_url":"[^"]*"' | cut -d'"' -f4); do
            case "$u" in
                http*) [ "$NGROK_HTTP" = "N/A" ] && NGROK_HTTP="$u" ;;
                tcp*) [ "$NGROK_TCP" = "N/A" ] && NGROK_TCP="$u" ;;
            esac
        done
    done
}

get_device_model() {
    model=$(sed -n '1p' /var/sysinfo/model 2>/dev/null | tr -d '\r\n')
    printf "%s" "${model:-Unknown}"
}

get_uptime() {
    s=$(cut -d. -f1 /proc/uptime 2>/dev/null); s=${s:-0}
    printf "%dd %02d:%02d:%02d" $((s / 86400)) $((s % 86400 / 3600)) $((s % 3600 / 60)) $((s % 60))
}

get_temperature() {
    t=$(cat /sys/class/thermal/thermal_zone0/temp 2>/dev/null)
    case "$t" in
        '') printf "N/A" ;;
        ????*) awk -v t="$t" 'BEGIN{printf "%.1f°C", t/1000}' ;;
        *) printf "%s°C" "$t" ;;
    esac
}

# CPU busy % since the previous report (6 h with the cron); the first report
# after boot samples 1 second instead of showing 0.00%
cpu_now() {
    set -- $(head -n 1 /proc/stat)
    CT=$(( $2 + $3 + $4 + $5 + $6 + $7 + $8 + ${9:-0} )); CI=$(( $5 + $6 ))
}
get_cpu_usage() {
    local prev=/tmp/.cpu_prev pt pi
    [ "$DRY_RUN" -eq 1 ] && prev=/tmp/.cpu_prev.dry
    cpu_now
    if [ -r "$prev" ] && read pt pi < "$prev" && [ "$CT" -gt "${pt:-0}" ] 2>/dev/null; then :
    else pt=$CT; pi=$CI; sleep 1; cpu_now; fi
    echo "$CT $CI" > "$prev"
    awk -v dt=$((CT - pt)) -v di=$((CI - pi)) 'BEGIN{printf "%.2f%%", (dt > 0 ? (1 - di/dt) * 100 : 0)}'
}

get_ram_info() {
    awk '/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2}
         END{printf "%d MB / %d MB", (t-a)/1024 + 0.5, t/1024 + 0.5}' /proc/meminfo
}

# "HH:MM:SS" "pm:" -> seconds since midnight
time_to_sec() {
    local h m s ampm
    ampm=$(printf "%s" "$2" | tr -d ':' | tr 'A-Z' 'a-z')
    IFS=: read h m s <<EOF
$1
EOF
    h=${h#0}; m=${m#0}; s=${s#0}
    h=${h:-0}; m=${m:-0}; s=${s:-0}
    [ "$ampm" = "pm" ] && [ "$h" -lt 12 ] && h=$((h + 12))
    [ "$ampm" = "am" ] && [ "$h" -eq 12 ] && h=0
    echo $((h * 3600 + m * 60 + s))
}

# send_telegram "text with \n escapes"
send_telegram() {
    [ -n "$1" ] || return 1
    if [ "$DRY_RUN" -eq 1 ]; then printf "%b\n------ (dry run, not sent)\n" "$1"; return 0; fi
    [ -n "$BOT_TOKEN" ] && [ -n "$CHAT_ID" ] || { system_log "No BOT_TOKEN/CHAT_ID"; return 1; }
    json_init
    json_add_string chat_id "$CHAT_ID"
    json_add_string text "$(printf "%b" "$1")"
    body=$(json_dump)
    for try in 1 2; do
        if wget -T 15 -qO /dev/null --header="Content-Type: application/json" --post-data="$body" \
            "https://api.telegram.org/bot${BOT_TOKEN}/sendMessage" 2>/dev/null; then
            system_log "Message sent ($(printf "%s" "$1" | head -c 40)...)"
            return 0
        fi
        [ "$try" = 1 ] && sleep 5
    done
    system_log "Failed to send message"
    return 1
}

send_device_info() {
    if ! is_on report; then
        echo "The report alert is off (turn on: $0 --enable report)"
        system_log "Report skipped (off)"
        return 0
    fi
    load_vendo_config
    load_sales
    load_ngrok

    msg="🛜 Vendo Update 🛜\\n"
    msg="${msg}------------------\\n"
    msg="${msg}$(date +"%A %b %d, %Y %I:%M:%S %p")\\n"
    msg="${msg}Name: ${VENDO_NAME}\\n"
    msg="${msg}Total Subvendo: ${SUB_COUNT}\\n"
    msg="${msg}Device: $(get_device_model)\\n"
    msg="${msg}Uptime: $(get_uptime)\\n"
    msg="${msg}Temperature: $(get_temperature)\\n"
    msg="${msg}CPU Usage: $(get_cpu_usage)\\n"
    msg="${msg}RAM: $(get_ram_info)\\n"
    msg="${msg}------------------\\n"
    msg="${msg}💰 Sales Today:\\nMain: ₱ ${MAIN_SALES}\\nSub Vendos: ₱ ${OTHER_SALES}\\nTotal: ₱ ${TOTAL_SALES}\\n"
    msg="${msg}------------------\\n"
    msg="${msg}🚀 NGROK Info:\\n🔗 HTTP: ${NGROK_HTTP}\\n💻 TCP: ${NGROK_TCP}\\n"

    send_telegram "${msg}"
}

# Send the buffered log lines of one customer ID
flush_buffer() {
    [ -z "$buffer" ] && return
    system_log "Flushing buffer for ID: $current_id"

    local new_lines="" latest_ts=0
    while IFS= read -r l; do
        [ -z "$l" ] && continue
        if [ "${l:2:1}" = ":" ]; then
            time_part="${l%% *}"
            ampm_part="${l#* }"; ampm_part="${ampm_part%% *}"
            sec=$(time_to_sec "$time_part" "$ampm_part")
            if [ "$last_sent_time_sec" -eq 0 ] || [ "$sec" -ge "$last_sent_time_sec" ]; then
                new_lines="${new_lines}${l}\\n"
                latest_ts=$sec
            else
                debug_log "FILTERING OUT older line: $l"
            fi
        else
            new_lines="${new_lines}${l}\\n"
        fi
    done <<EOF
$(printf "%b" "$buffer")
EOF

    if [ -n "$new_lines" ]; then
        local user_info name profile vendo_name title sales_info ngrok_info trimmed kind=sale
        if printf "%s" "$new_lines" | grep -qi 'expired'; then kind=expired
        elif printf "%s" "$new_lines" | grep -qi 'Deducted Point'; then kind=points
        elif printf "%s" "$new_lines" | grep -qi 'Trial Login'; then kind=trial; fi
        if ! is_on "$kind"; then
            debug_log "Skipped $kind alert (off)"
            buffer=""
            return
        fi
        local basefile="$WIFI5/base-id/$current_id"
        if [ -r "$basefile" ]; then
            name=$(sed -n 's/.*"name":"\([^"]*\)".*/\1/p;q' "$basefile")
            [ -n "$name" ] && user_info="$name (U-$current_id)"
        else
            system_log "Basefile not found: $basefile"
        fi
        [ -z "$user_info" ] && [ -n "$current_id" ] && user_info="U-$current_id"
        user_info="👤 Client: ${user_info}"

        # Vendo name from the log's "Profile:", else the config
        profile=$(printf "%s" "$new_lines" | grep -i -m1 'Profile:' 2>/dev/null \
            | sed -E 's/.*[Pp]rofile:[[:space:]]*//; s/^"//; s/"$//; s/[[:space:]]*$//' \
            | sed 's/\\n//g' | tr -d '\r' | head -n 1)
        if [ -n "$profile" ]; then vendo_name="$profile"
        else load_vendo_config; vendo_name="$VENDO_NAME"; fi

        case "$kind" in
            expired) title="📴 ${vendo_name} - Session Expired" ;;
            points)  title="🎁 ${vendo_name} - Points Redeemed" ;;
            trial)   title="⌛ ${vendo_name} - Trial Login" ;;
            *)       title="🛜 ${vendo_name} - Vendo Update"
                     load_sales
                     sales_info="\\n💰 Sales Today\\nMain: ₱ ${MAIN_SALES}\\nSub Vendos: ₱ ${OTHER_SALES}" ;;
        esac

        load_ngrok
        ngrok_info="\\n🚀 NGROK Info:\\n🔗 HTTP: ${NGROK_HTTP}\\n💻 TCP: ${NGROK_TCP}\\n"
        trimmed=$(printf "%s" "$new_lines" | sed 's/\\n$//')

        if send_telegram "${title}\\n${user_info}\\n------------------\\n${trimmed}${sales_info}${ngrok_info}"; then
            [ "$latest_ts" -gt 0 ] && last_sent_time_sec=$latest_ts
            system_log "Buffer flushed successfully"
        else
            system_log "Buffer flush FAILED"
        fi
    else
        system_log "No new lines to send"
    fi
    buffer=""
    trim_log
}

# ---------------- CLI ----------------
ACTION=""
while [ $# -gt 0 ]; do
    case "$1" in
        --action|-a) ACTION="$2"; shift 2 ;;
        --dry-run) DRY_RUN=1; shift ;;
        --list|-l) list_types; exit 0 ;;
        --enable) shift; set_types 1 "$@"; exit 0 ;;
        --disable) shift; set_types 0 "$@"; exit 0 ;;
        --help|-h)
            echo "Usage: $0 [--list | --enable TYPE... | --disable TYPE... | --action sendinfo] [--dry-run]"
            echo "  --list            show the alert types and which are on"
            echo "  --enable/disable  turn alert types on/off (TYPE: $TYPES, or all)"
            echo "  sendinfo          send the device report now and exit (cron)"
            echo "  (no option)       follow today's voucher log for customer alerts (daemon)"
            echo "  --dry-run         print messages instead of sending them"
            exit 0 ;;
        sendinfo|device_info|send_device_info) ACTION="$1"; shift ;;
        *) shift ;;
    esac
done

system_log "Script started${ACTION:+ (action $ACTION)}"
trim_log

if [ -n "$ACTION" ]; then
    case "$ACTION" in
        sendinfo|device_info|send_device_info) send_device_info; exit $? ;;
        *) echo "Unknown action: $ACTION"; exit 2 ;;
    esac
fi

# ---------------- daemon: follow today's voucher log ----------------
if ! events_on; then
    # Nothing to watch: don't follow the log at all. --enable restarts the service.
    system_log "All customer alerts are off; not following the log (see notif.sh --list)"
    exec sleep 86400
fi
current_id=""
buffer=""
last_time=$(date +%s)
last_sent_time_sec=0
TAIL_PID=""
LOGFILE=""

[ -p "$FIFO" ] || { rm -f "$FIFO"; mkfifo "$FIFO"; } || { system_log "ERROR: mkfifo $FIFO failed"; exit 1; }
# Read+write keeps the FIFO open, so reads never block or hit EOF while tail is restarted
exec 3<>"$FIFO"

start_tail() {
    [ -n "$TAIL_PID" ] && kill "$TAIL_PID" 2>/dev/null
    LOGFILE="$(get_logfile)"
    tail -n0 -F "$LOGFILE" 2>/dev/null >&3 &
    TAIL_PID=$!
    system_log "Following $LOGFILE (tail PID $TAIL_PID)"
}

cleanup() {
    trap '' INT TERM EXIT
    system_log "Caught termination, flushing buffer..."
    flush_buffer
    [ -n "$TAIL_PID" ] && kill "$TAIL_PID" 2>/dev/null
    exec 3<&-
    rm -f "$FIFO" 2>/dev/null
    system_log "Cleanup complete, exiting"
    exit 0
}
trap cleanup INT TERM EXIT

# A tail left over from a killed instance would duplicate every line
for p in $(pgrep -f "^tail -n0 -F $LOG_DIR/voucher-"); do kill "$p" 2>/dev/null; done   # no pkill in BusyBox
start_tail
while true; do
    if read -t 1 -r line <&3; then
        id=$(echo "$line" | sed -n 's/.*ID: \([^ ]*\).*/\1/p')
        debug_log "New line: ${line:0:120}..., ID: $id"
        cleaned=$(echo "$line" | sed 's/^.* [0-9A-Za-z:]\{17\} //')
        if [ -n "$id" ]; then
            if [ -z "$current_id" ]; then
                current_id="$id"; buffer="$cleaned"
                system_log "New session started with ID: $current_id"
            elif [ "$id" = "$current_id" ]; then
                buffer="${buffer}\n${cleaned}"
            else
                system_log "ID changed from $current_id to $id, flushing buffer"
                flush_buffer
                current_id="$id"; buffer="$cleaned"
            fi
            last_time=$(date +%s)
        fi
    elif [ -n "$buffer" ]; then
        age=$(( $(date +%s) - last_time ))
        if [ "$age" -ge "$INACTIVITY" ] || [ "$age" -ge "$MAX_BUFFER_AGE" ]; then
            system_log "Inactivity flush triggered (age=${age})"
            flush_buffer
            current_id=""
            last_time=$(date +%s)
        fi
    fi

    # New day (or the boot-time clock jump): switch to the new file. Restart tail if it died.
    if [ "$(get_logfile)" != "$LOGFILE" ]; then
        flush_buffer; current_id=""; last_sent_time_sec=0
        start_tail
    elif ! kill -0 "$TAIL_PID" 2>/dev/null; then
        system_log "tail exited, restarting"
        start_tail
    fi
done
