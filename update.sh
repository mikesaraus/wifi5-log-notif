#!/bin/sh
# notif.sh installer / updater (OpenWrt / WiFi5-Soft)
#   - downloads notif.sh, checks it, keeps the old one as notif.sh.bak
#   - procd service /etc/init.d/notif (restarts notif.sh if it dies)
#   - cron: device report 4x a day (only added if no sendinfo line exists yet)
# Works from any directory: notif.sh and .env live next to this file.

SCRIPT_DIR="$(dirname "$(readlink -f "$0" 2>/dev/null || echo "$0")")"
NOTIF="$SCRIPT_DIR/notif.sh"
SERVICE_FILE="/etc/init.d/notif"
NOTIF_URL="${NOTIF_URL:-https://raw.githubusercontent.com/mikesaraus/wifi5-log-notif/refs/heads/main/notif.sh}"
SENDINFO_CRON="59 23,5,11,17 * * * $NOTIF --action sendinfo >/dev/null 2>&1"
OLD_RESTART_CRON="$SERVICE_FILE restart"   # older versions restarted daily; no longer needed

usage() {
    echo "Usage: $0 [OPTIONS]"
    echo "  --new-service  Recreate the service file (use once to move to the procd service)"
    echo "  --clean        Stop and remove the service and cron jobs"
    echo "  --no-cron      Don't add the report cron, and remove existing ones"
    echo "  -h, --help     Show this help"
    echo "Env: NOTIF_URL=<raw url> to install from another branch"
}

# Finish even if the SSH session drops: a half-run update would leave the service stopped
trap '' HUP PIPE

FORCE_NEW_SERVICE=0; CLEAN_SERVICE=0; NO_CRON=0
for arg in "$@"; do
    case "$arg" in
        --new-service) FORCE_NEW_SERVICE=1 ;;
        --clean) CLEAN_SERVICE=1 ;;
        --no-cron) NO_CRON=1 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $arg"; usage; exit 2 ;;
    esac
done

# The crontab is only rewritten after it was read: "crontab -l | ... | crontab -" with a failed read
# would install an empty crontab and silently drop every other job (vendo-keep, netwatch, ...).
CRONTAB_FILE=/etc/crontabs/root
cron_current() {
    [ -e "$CRONTAB_FILE" ] || return 0        # no crontab yet: empty is correct
    crontab -l 2>/dev/null && return 0
    echo "Can't read the crontab; cron left unchanged" >&2
    return 1
}
cron_remove() {  # cron_remove <text>...: drop the lines containing any of the texts, keep the rest
    C=$(cron_current) || return 1
    for t in "$@"; do C=$(printf '%s\n' "$C" | grep -vF "$t"); done
    printf '%s\n' "$C" | sed '/^$/d' | crontab -
}
cron_has() { cron_current | grep -qF "$1"; }

remove_cron_jobs() {
    cron_remove "$NOTIF --action sendinfo" "$OLD_RESTART_CRON" && echo "Report cron removed"
}

setup_cron_jobs() {
    if cron_has "$OLD_RESTART_CRON"; then
        cron_remove "$OLD_RESTART_CRON" && echo "Removed the old daily restart cron (not needed any more)"
    fi
    if cron_has "$NOTIF --action sendinfo"; then
        echo "Report cron already exists, kept as is"
    else
        C=$(cron_current) || return 1
        printf '%s\n%s\n' "$C" "$SENDINFO_CRON" | sed '/^$/d' | crontab -
        echo "Added report cron: 23:59, 05:59, 11:59, 17:59"
    fi
}

# Stop the service (old or new style) and anything it left behind
stop_daemon() {
    [ -x "$SERVICE_FILE" ] && "$SERVICE_FILE" stop >/dev/null 2>&1
    sleep 1
    for pid in $(pgrep -f "^/bin/sh $NOTIF\$"); do kill "$pid" 2>/dev/null && echo "Stopped leftover PID $pid"; done
    for pid in $(pgrep -f "^tail -n0 -F /mnt/wifi5/mainlogs/voucher-"); do kill "$pid" 2>/dev/null; done
    rm -f /var/run/notif.pid
}

create_service() {
    cat > "$SERVICE_FILE" <<EOF
#!/bin/sh /etc/rc.common
# notif.sh daemon (procd: restarted automatically if it exits). Created by update.sh
USE_PROCD=1
START=99
STOP=10

start_service() {
	procd_open_instance
	procd_set_param command /bin/sh $NOTIF
	procd_set_param respawn 3600 10 0
	procd_close_instance
}
EOF
    chmod 755 "$SERVICE_FILE"
    "$SERVICE_FILE" enable
    echo "Service created: $SERVICE_FILE (procd, auto-restart)"
}

if [ "$CLEAN_SERVICE" -eq 1 ]; then
    echo "=== Removing notif service ==="
    stop_daemon
    [ -f "$SERVICE_FILE" ] && { "$SERVICE_FILE" disable 2>/dev/null; rm -f "$SERVICE_FILE"; echo "Removed $SERVICE_FILE"; }
    remove_cron_jobs
    echo "Cleanup completed"
    exit 0
fi

# 1) Download and check before touching anything
echo "Downloading notif.sh..."
TMP="$NOTIF.tmp"
rm -f "$TMP"
if wget -T 30 -qO "$TMP" "$NOTIF_URL" && [ -s "$TMP" ] \
    && head -n 1 "$TMP" | grep -q '^#!/bin/sh' && sh -n "$TMP" 2>/dev/null; then
    NEW_OK=1
    echo "Download OK and checked"
else
    NEW_OK=0
    rm -f "$TMP"
    echo "Download failed or the file is not a valid script; keeping the current notif.sh"
fi

# 2) Settings file
ENV_FILE="$SCRIPT_DIR/.env"
if [ -f "$ENV_FILE" ]; then
    chmod 600 "$ENV_FILE"
    ( . "$ENV_FILE"; [ -n "$BOT_TOKEN" ] && [ -n "$CHAT_ID" ] ) \
        || echo "WARNING: BOT_TOKEN or CHAT_ID missing in $ENV_FILE; nothing will be sent"
else
    echo "WARNING: $ENV_FILE not found. Create it with:"
    echo "  CHAT_ID=<telegram chat id>"
    echo "  BOT_TOKEN=<telegram bot token>"
fi

# 3) Cron
if [ "$NO_CRON" -eq 1 ]; then remove_cron_jobs; else setup_cron_jobs; fi

# 4) Swap with the service stopped (a few seconds without alerts)
stop_daemon
if [ "$FORCE_NEW_SERVICE" -eq 1 ] || [ ! -f "$SERVICE_FILE" ]; then create_service; fi
if [ "$NEW_OK" -eq 1 ]; then
    [ -f "$NOTIF" ] && cp -p "$NOTIF" "$NOTIF.bak"
    mv "$TMP" "$NOTIF"
    chmod 755 "$NOTIF"
    echo "Installed new notif.sh (previous one: $NOTIF.bak)"
fi
"$SERVICE_FILE" start
sleep 2

# 5) Report
echo "Service: $("$SERVICE_FILE" status 2>/dev/null)"
sh "$NOTIF" --list
echo "notif.sh sha256: $(sha256sum "$NOTIF" | cut -d' ' -f1)"
echo "Update completed"
