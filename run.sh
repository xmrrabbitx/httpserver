#!/bin/bash
# Start the HTTP server, ensuring a reachable PHP-FPM is running.
#
# On WSL (no systemd) PHP-FPM may not be running, and the system FPM socket
# (/run/php/php8.4-fpm.sock) is usually owned by www-data with mode 0660, so a
# non-root server cannot connect to it. If no FPM socket is reachable by the
# current user, this script starts a user-owned PHP-FPM on /tmp/php-fpm.sock
# with mode 0666 (one of the server's fallback sockets).
set -e

DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$DIR"

FPM_SOCK="/tmp/php-fpm.sock"
FPM_CONF="/tmp/php-fpm-httpserver.conf"
FPM_PID="/tmp/php-fpm-httpserver.pid"
FPM_ERR="/tmp/php-fpm-httpserver-error.log"
FPM_OUT="/tmp/php-fpm-httpserver.out"

can_connect() {
    [ -S "$1" ] || return 1
    if command -v python3 >/dev/null 2>&1; then
        python3 - "$1" <<'PY' >/dev/null 2>&1
import socket, sys
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
try:
    s.settimeout(0.5)
    s.connect(sys.argv[1])
except OSError:
    sys.exit(1)
finally:
    s.close()
PY
        return $?
    fi
    # Fallback if python3 is unavailable: assume a readable/writable socket works
    [ -r "$1" ] && [ -w "$1" ]
}

fpm_ready() {
    local s
    for s in /run/php/php-fpm.sock /run/php/php8.4-fpm.sock "$FPM_SOCK"; do
        if can_connect "$s"; then
            return 0
        fi
    done
    return 1
}

find_fpm() {
    if [ -n "${PHP_FPM_BIN:-}" ] && [ -x "$PHP_FPM_BIN" ]; then
        echo "$PHP_FPM_BIN"
        return 0
    fi
    local b
    for b in /usr/sbin/php-fpm8.4 /usr/sbin/php-fpm; do
        if [ -x "$b" ]; then
            echo "$b"
            return 0
        fi
    done
    for b in php-fpm8.4 php-fpm; do
        if command -v "$b" >/dev/null 2>&1; then
            command -v "$b"
            return 0
        fi
    done
    return 1
}

if ! fpm_ready; then
    FPM_BIN="$(find_fpm || true)"
    if [ -z "$FPM_BIN" ]; then
        echo "run.sh: php-fpm not found; PHP requests would return 502" >&2
        echo "run.sh: install PHP-FPM or set PHP_FPM_BIN=/path/to/php-fpm" >&2
        exit 1
    fi

    # Remove a stale socket only if it belongs to us (or is not a socket)
    if [ -e "$FPM_SOCK" ] && [ ! -S "$FPM_SOCK" ]; then
        rm -f "$FPM_SOCK"
    elif [ -S "$FPM_SOCK" ] && [ ! -O "$FPM_SOCK" ]; then
        echo "run.sh: $FPM_SOCK exists but is not accessible and not owned by you" >&2
        exit 1
    else
        rm -f "$FPM_SOCK"
    fi
    rm -f "$FPM_PID"

    cat > "$FPM_CONF" <<CONF
[global]
pid = $FPM_PID
error_log = $FPM_ERR
daemonize = no
[www]
listen = $FPM_SOCK
listen.mode = 0666
pm = dynamic
pm.max_children = 5
pm.start_servers = 2
pm.min_spare_servers = 1
pm.max_spare_servers = 3
catch_workers_output = yes
CONF

    echo "run.sh: starting PHP-FPM on $FPM_SOCK"
    if command -v setsid >/dev/null 2>&1; then
        setsid "$FPM_BIN" -y "$FPM_CONF" -F >"$FPM_OUT" 2>&1 < /dev/null &
    else
        nohup "$FPM_BIN" -y "$FPM_CONF" -F >"$FPM_OUT" 2>&1 < /dev/null &
    fi

    for _ in $(seq 1 50); do
        if can_connect "$FPM_SOCK"; then
            break
        fi
        sleep 0.1
    done
    if ! can_connect "$FPM_SOCK"; then
        echo "run.sh: PHP-FPM failed to start; see $FPM_ERR / $FPM_OUT" >&2
        tail -n 20 "$FPM_ERR" "$FPM_OUT" >&2 2>/dev/null || true
        exit 1
    fi
fi

if [ ! -x "$DIR/http" ]; then
    echo "run.sh: $DIR/http not found; build it first:" >&2
    echo "  cd $DIR && ../fasm2/fasm2 httpserver.asm http" >&2
    exit 1
fi

exec "$DIR/http" "$@"
