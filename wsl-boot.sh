#!/bin/bash
# Start the HTTP server (and its PHP-FPM via run.sh) in the background when
# WSL starts.
#
# Installed as /usr/local/sbin/http-assembly-boot and referenced from
# /etc/wsl.conf:
#
#   [boot]
#   command=/usr/local/sbin/http-assembly-boot
#
# WSL runs the boot command as root, so this script drops to the repository
# owner and launches run.sh detached. It can also be run as a normal user
# (useful for testing).
set -u

DIR="${HTTP_DIR:-/home/ahmad/assembly}"
cd "$DIR" || exit 1

if [ "$(id -u)" -eq 0 ]; then
    RUN_USER="${HTTP_RUN_USER:-$(stat -c %U "$DIR")}"
    RUN=(/usr/sbin/runuser -u "$RUN_USER" --)
else
    RUN_USER="$(id -un)"
    RUN=()
fi

# Already running (for example started manually): do nothing.
# Ignore zombies, which keep the process name "http" until reaped.
if ps -C http -o stat= 2>/dev/null | grep -Eq '^[[:space:]]*[^Z[:space:]]'; then
    exit 0
fi

LOG="${HTTP_LOG:-/var/log/http-assembly.log}"
if [ "$(id -u)" -eq 0 ]; then
    touch "$LOG" 2>/dev/null || true
    chown "$RUN_USER": "$LOG" 2>/dev/null || true
elif [ ! -w "$(dirname "$LOG")" ] 2>/dev/null; then
    LOG="/tmp/http-assembly.log"
fi

if command -v setsid >/dev/null 2>&1; then
    setsid "${RUN[@]}" "$DIR/run.sh" >>"$LOG" 2>&1 < /dev/null &
else
    nohup "${RUN[@]}" "$DIR/run.sh" >>"$LOG" 2>&1 < /dev/null &
fi
exit 0
