# httpserver (x86-64 assembly / FASM)

A small HTTP/1.1 server written in x86-64 assembly with the flat assembler.
It serves:

- **Static files** from the document root (default `/var/www/html/`)
- **PHP** (`.php` files and a directory's `index.php`) through PHP-FPM (FastCGI)
- **Compiled programs** — any file with the execute bit is run and its stdout/stderr
  becomes the response body (Rust, C, shell scripts, ...)
- **Shared libraries** (`.so`) — run through `/lib64/ld-linux-x86-64.so.2`

Tested on Arch Linux and Ubuntu 20.04. Listens on `0.0.0.0:8080` by default.

## Requirements

- flat assembler: <https://flatassembler.net/download.php>
- PHP-FPM (8.4 tested) for `.php` files

## Build

```bash
../fasm2/fasm2 httpserver.asm http
```

If `http` is currently running, Linux refuses to overwrite the running executable
and fasm prints `Error: failed to write the output file` (ETXTBSY). Either stop
the server first, or build to a temporary name and replace it atomically:

```bash
../fasm2/fasm2 httpserver.asm http.new && mv -f http.new http
```

Restart the server afterwards to run the new binary.

## Tests

Integration tests live in `tests/`:

- `tests/test_httpserver.py` — Python 3 stdlib `unittest` suite (no pip packages needed)
- `tests/run_tests.sh` — wrapper that runs the suite with verbose output

### Requirements

- `python3` (3.8+)
- `fasm2` — looked up at `../fasm2/fasm2`, `~/fasm2/fasm2`, or `PATH`;
  override with `FASM=/path/to/fasm2`
- PHP-FPM for the PHP tests. If no FPM is reachable on
  `/run/php/php-fpm.sock`, `/run/php/php8.4-fpm.sock`, or `/tmp/php-fpm.sock`,
  the suite starts a temporary `/usr/sbin/php-fpm8.4` (or `php-fpm`) on
  `/tmp/php-fpm.sock` and stops it afterwards. An already-running FPM is left
  alone.
- Optional: `gcc`/`cc` for the shared-library (`.so`) test; that test is
  skipped if no compiler is available.

### Running

```bash
# build from source and run all tests
./tests/run_tests.sh

# same via python directly
python3 tests/test_httpserver.py -v

# run one test
python3 tests/test_httpserver.py -v HttpServerTests.test_09_malformed_request_lines_400

# run a group (unittest -k substring matching)
python3 tests/test_httpserver.py -v -k php
python3 tests/test_httpserver.py -v -k exec

# use a specific compiler
FASM=/home/ahmad/fasm2/fasm2 ./tests/run_tests.sh
```

The full suite takes about 20–25 seconds (two tests intentionally wait out
the 10-second timeouts). Exit code is `0` when all tests pass, non-zero on
failure; the summary prints `OK` or `FAILED (...)`.

### How the tests isolate themselves

- Compiles the real `httpserver.asm` from the repository into a temporary
  directory (no writes to the repo binary or `http`).
- Creates a temporary document root with fixtures (static files, PHP scripts,
  executable scripts, deep directory path).
- Picks free TCP ports and writes a temporary `server.conf` with
  `port=`, `docroot=`, and small limits
  (`max_php_response_size=2048`, `max_static_file_size=64`,
  `max_exec_output_size=8`) to exercise limits quickly.
- Runs the test server from that temporary working directory; each server
  instance logs to its own file and is stopped by the suite. It does not touch
  `/var/www/html` or port `8080`, so it can run while your own server is up.
- The 502/FPM-unreachable test builds a temporary copy of the source with the
  three FPM socket paths replaced by nonexistent paths, so it does not stop a
  real running PHP-FPM.
- The fake-FPM timeout test uses `fpm_socket=` and `fpm_timeout=` in its own
  temporary `server.conf`.
- Temp directories and processes are cleaned up at the end.

### Test coverage

| Test(s) | What is verified |
|---|---|
| `test_01`–`test_06` | Static file serving: status/headers, `Content-Length` matches body, single header, MIME types (CSS/JS/JSON/TXT/PNG/unknown), directory `index.html` with and without trailing slash, root `index.php`, missing index/404 messages, static file over `max_static_file_size` → `503` (no partial file), query string stripped for file lookup |
| `test_07`–`test_10` | Rejects `..`/invalid URL paths with `400 Bad Request` + `Content-Type: text/plain`; URL length boundary (900 accepted → 404, 901 → 400); malformed request lines and oversized request survival; `HEAD` on static files returns headers with no body; unsupported methods (including static `POST`/`PUT`/`PATCH`/`DELETE` and `OPTIONS`) → `405 Method Not Allowed` with the full `Allow` header |
| `test_11`–`test_12` | Early disconnect/empty read and RST/EPIPE (SIGPIPE ignored, server survives); second server on the same port logs `bind() failed` to stderr, exits non-zero, and leaves the running server healthy |
| `test_13`–`test_15` | A slow idle client does not block other requests (forked children); 6 concurrent requests succeed; idle client connection is closed by the 10-second read timeout |
| `test_16`–`test_20` | PHP/FastCGI: `REQUEST_METHOD`, `SERVER_PORT`, `REQUEST_URI`, `QUERY_STRING`, `$_GET`, `REMOTE_ADDR`, `SERVER_PROTOCOL`, `GATEWAY_INTERFACE`, `CONTENT_LENGTH`; request headers forwarded as `HTTP_USER_AGENT` / `HTTP_X_CUSTOM_HEADER`; directory `index.php` with query string; deep >255-byte static and PHP paths with long query string; `max_php_response_size` → `503`; unreachable FPM → `502 Bad Gateway` exact body, root `index.html` fallback, and log entries |
| `test_21`–`test_23` | Executable serving (`Content-Type: text/plain`), output limit truncation and fast child termination, silent hung child killed after ~10s with empty body and server still alive, `.so` executed through `/lib64/ld-linux-x86-64.so.2` |
| `test_24`–`test_26` | Access log to stderr format `127.0.0.1 "GET /path HTTP/1.1" <status>`; graceful `SIGTERM` and `SIGINT` exit code `0` and listener released; configured non-default port and temporary docroot are actually used |
| `test_27`–`test_28` | Finished connection children are reaped while idle (no zombies); fake FPM that stalls → `504 Gateway Timeout` after `fpm_timeout`, and a FPM that closes without replying → `502 Bad Gateway` |
| `test_29`–`test_31` | PHP `Status` and custom headers are forwarded with an accurate `Content-Length` and `Connection: close`; shutdown waits for an in-flight connection child; the connection cap returns `503` and recovers when slots free up |
| `test_32`–`test_33` | A request split into tiny fragments is reassembled, and a 2000-byte request header is read and forwarded to PHP; configured `exec_timeout` kills a silent executable after the configured time |
| `test_34`–`test_35` | Strict parser rejects duplicate `Host`/`Content-Length`, missing or invalid `Host`, `Transfer-Encoding` with `Content-Length`, unsupported/duplicate `Transfer-Encoding`, obs-fold, malformed header names/values and malformed request lines with `400`; valid IPv4/hostname/port/IPv6 `Host` values work; HTTP/1.0 defaults to close and supports explicit `Connection: keep-alive` |
| `test_36`–`test_37` | Percent-decoding and path normalization (`%66`, `%20`, `.` and `//` collapse), rejection of traversal, invalid percent escapes, NUL/control bytes and backslashes (`400`), rejection of dotfile segments (`403`), and rejection of symlinked files/directories/broken symlinks (`403`) |
| `test_38`–`test_39` | `POST`/`PUT`/`PATCH`/`DELETE` reach PHP with `REQUEST_METHOD`, `CONTENT_LENGTH`, `CONTENT_TYPE` and body bytes (including chunked bodies with extensions/trailers); `HEAD` static/PHP headers match `GET` with no body; request body over `max_request_body_size` → `413` for both `Content-Length` and chunked |
| `test_40`–`test_41` | HTTP/1.1 keep-alive sequential requests, pipelined `POST` body then `GET`, explicit `Connection: close`; idle keep-alive connection closed after configured `client_timeout` |
| `test_42` | Security headers on static/PHP/404/403 responses and `max_request_header_size` enforcement with recovery |

### Notes and troubleshooting

- Timing assertions allow a small margin around the 10-second default
  timeouts; on a very slow machine allow the suite more wall time.
- If `fasm2` is not found, set `FASM=/full/path/to/fasm2`.
- If PHP tests fail, make sure `php-fpm` exists and the chosen socket is
  writable/connectable (`listen.mode = 0666` for the fallback
  `/tmp/php-fpm.sock`).
- The oversized-request test tolerates a TCP reset when the server closes with
  unread bytes; it still requires the server to remain healthy and to answer
  `400` when a response is readable.
- The `/empty/` directory test expects the generic `404 Not Found` message.

## Run

Recommended (especially on WSL / without systemd):

```bash
./run.sh
```

`run.sh` checks the known PHP-FPM sockets; if none is reachable by the current
user, it starts a user-owned PHP-FPM on `/tmp/php-fpm.sock` (mode `0666`) and
then runs `./http`. This avoids `502 Bad Gateway` when FPM is not running yet
or when the system FPM socket is only accessible to `www-data`.

Other ways to run:

```bash
sudo ./http        # drops privileges to www-data (uid 33); can use system FPM socket
./http             # without root; PHP needs a reachable FPM socket (e.g. /tmp/php-fpm.sock)
```

Then open <http://127.0.0.1:8080/>. Files are served from the configured
`docroot` (default `/var/www/html/`).

### Auto-start when WSL starts

The server is registered as a WSL boot hook so it starts together with PHP-FPM
whenever the distro starts:

- `/etc/wsl.conf` contains:
  ```ini
  [boot]
  command=/usr/local/sbin/http-assembly-boot
  ```
- `/usr/local/sbin/http-assembly-boot` is a root-owned copy of `wsl-boot.sh`.
  WSL runs it as root; it drops privileges to the repository owner (`hadi`),
  does nothing if a live `http` server is already running, and launches
  `./run.sh` detached. Output/access log goes to `/var/log/http-assembly.log`.
- `run.sh` starts the user-owned PHP-FPM on `/tmp/php-fpm.sock` if no FPM socket
  is reachable, so PHP works immediately after boot.
- The original `/etc/wsl.conf` was backed up to
  `/etc/wsl.conf.before-http-boot`.

To install or update the hook after editing `wsl-boot.sh`:

```bash
sudo install -o root -g root -m 755 wsl-boot.sh /usr/local/sbin/http-assembly-boot
```

Then restart WSL to apply it: `wsl --terminate Ubuntu-20.04-E` (from Windows
PowerShell/cmd) or `wsl --shutdown`. The next WSL start launches the server.
WSL itself starts when you open a WSL shell or run a `wsl` command; after a
Windows reboot, open WSL (or add a Windows logon task) to bring the server up.

Useful commands:

```bash
pkill -TERM -x http                       # stop the server until next WSL restart
tail -f /var/log/http-assembly.log        # server access log
```

If the repository is moved, update `DIR` in `wsl-boot.sh` and reinstall the hook.
`/var/log/http-assembly.log` is appended to and is not rotated.

## Configuration (`server.conf`)

The server reads `server.conf` **once at startup**, from the directory it is
started in (its working directory). If the file is missing, the built-in
defaults below are used. Edit the file and restart the server to apply changes.
A template containing every supported key is provided as `server.conf.example`.

```ini
port=8080                        # listening TCP port (1-65535)
docroot=/var/www/html/           # document root (must start with '/')
# response size limits in bytes; 0 = unlimited
max_php_response_size=1048576    # max PHP/FastCGI response body
max_static_file_size=8388608     # max static file served
max_exec_output_size=1048576     # max output streamed by an executable/.so
# request size limits in bytes (0 is not allowed; values are capped below)
max_request_body_size=1048576    # max decoded request body; over -> 413
max_request_header_size=8191     # max request line + headers; over -> 400
# timeouts (positive integers; defaults shown)
client_timeout=10                # seconds a client may take to send/idle
fpm_timeout=30                   # seconds to wait for PHP-FPM
exec_timeout=10000               # milliseconds a silent executable may run
# optional PHP-FPM unix socket, tried before the built-in sockets
#fpm_socket=/tmp/php-fpm.sock
```

Example with stricter limits:

```ini
max_php_response_size=262144
max_static_file_size=1048576
max_exec_output_size=524288
max_request_body_size=65536
max_request_header_size=4096
```

When a limit is exceeded:

| Category | Setting | Result |
|---|---|---|
| PHP | `max_php_response_size` | HTTP `503` + `503: response exceeds configured size limit.` |
| Static file | `max_static_file_size` | HTTP `503` + `503: response exceeds configured size limit.` (no partial file) |
| Executable / `.so` | `max_exec_output_size` | output is truncated and the program is stopped |
| Request body | `max_request_body_size` | HTTP `413 Payload Too Large` |
| Request headers | `max_request_header_size` | HTTP `400 Bad Request` |

Notes:

- `0` disables the response size limit for that category. Request body/header
  limits are hard caps backed by fixed buffers: `max_request_body_size` is at
  most `1048576` and `max_request_header_size` at most `8191`.
- Timeout values must be positive (`client_timeout` and `fpm_timeout` are
  seconds; `exec_timeout` is milliseconds). `client_timeout` also applies to an
  idle keep-alive connection.
- `fpm_socket` must be an absolute Unix-socket path of at most 107 characters.
  When set it replaces the first built-in socket in the fallback order.
- PHP output also has a hard buffer cap of **2 MiB**, regardless of
  `max_php_response_size`.
- Unknown keys are ignored; lines starting with `#` are comments.

## HTTP behavior

- **Methods:** `GET`, `HEAD`, `POST`, `PUT`, `PATCH`, and `DELETE` are
  recognized. Static files and executables accept only `GET`/`HEAD`; other
  methods return `405 Method Not Allowed` with `Allow: GET, HEAD, POST, PUT,
  PATCH, DELETE`. PHP resources accept all recognized methods. `HEAD` returns
  the same headers/`Content-Length` as `GET` without sending a body.
- **Request bodies:** `Content-Length` bodies and `Transfer-Encoding: chunked`
  bodies are decoded (chunk extensions and trailers are accepted) and passed to
  PHP as FastCGI `STDIN`; PHP also receives dynamic `REQUEST_METHOD`,
  `CONTENT_LENGTH` (decoded length), and `CONTENT_TYPE`.
- **Strict parsing:** request lines must be `METHOD SP target SP HTTP/1.0|1.1`
  with uppercase methods, and headers must use valid names/values without
  obs-fold. HTTP/1.1 requires exactly one valid `Host`. Duplicate
  `Content-Length`, `Transfer-Encoding` together with `Content-Length`,
  unsupported/duplicate `Transfer-Encoding`, malformed numeric lengths, and
  malformed syntax return `400 Bad Request`.
- **Paths and security:** the query string is stripped for file lookup and
  percent-encoding is decoded. Repeated slashes and `.` segments are normalized;
  `..` traversal, backslashes, NUL/control bytes, and invalid escapes return
  `400`. Dotfile/dot-directory path segments and symlinked path components
  return `403 Forbidden`. URLs longer than 900 bytes return `400`.
- **Keep-alive:** HTTP/1.1 connections stay open by default unless the client
  sends `Connection: close`; HTTP/1.0 closes unless it sends `Connection:
  keep-alive`. Pipelined requests and request bodies are supported. Error
  responses, unframed responses, and executable responses close the connection;
  successful static/PHP responses are framed by `Content-Length`.
- **Security headers:** responses include `X-Content-Type-Options: nosniff`,
  `X-Frame-Options: DENY`, `Referrer-Policy: no-referrer`, and
  `Content-Security-Policy: default-src 'self'`.

## Run a Rust program in the browser

Executable:

```bash
rustc hello.rs -o /var/www/html/hello
chmod +x /var/www/html/hello
# http://127.0.0.1:8080/hello
```

Shared library:

```bash
rustc --crate-type=cdylib hello.rs -o /var/www/html/hello.so
chmod +x /var/www/html/hello.so
# http://127.0.0.1:8080/hello.so
```

The program's stdout and stderr become the response body, subject to
`max_exec_output_size`.

## PHP-FPM

The server tries these sockets in order and uses the first reachable one:

1. `fpm_socket=` from `server.conf`, if configured
2. `/run/php/php-fpm.sock`
3. `/run/php/php8.4-fpm.sock`
4. `/tmp/php-fpm.sock`

Recommended (root + systemd):

```bash
sudo systemctl start php8.4-fpm
```

Without systemd (for example WSL), run FPM as your user on the fallback socket.
Create `/tmp/php-fpm.conf`:

```ini
[global]
pid = /tmp/php-fpm.pid
error_log = /tmp/php-fpm-error.log
daemonize = no
[www]
listen = /tmp/php-fpm.sock
listen.mode = 0666
pm = dynamic
pm.max_children = 5
pm.start_servers = 2
pm.min_spare_servers = 1
pm.max_spare_servers = 3
```

and start it:

```bash
/usr/sbin/php-fpm8.4 -y /tmp/php-fpm.conf -F
```

If FPM is unreachable, a directory request (for example `/`) falls back to
`index.html`, while a direct `.php` request returns
`502 Bad Gateway: PHP-FPM is not reachable.`

Why this happens on WSL:

- WSL has no systemd, so `php8.4-fpm` is not started automatically after a WSL
  restart.
- The packaged system socket `/run/php/php8.4-fpm.sock` is usually
  `srw-rw---- www-data www-data` (mode `0660`). A non-root `./http` running as
  your user cannot connect to it.

Fixes:

1. Use `./run.sh` — it starts a user-owned FPM on `/tmp/php-fpm.sock` when no
   socket is reachable.
2. Or start FPM manually with the `/tmp/php-fpm.conf` config above.
3. Or run `sudo ./http` so the server drops to `www-data` and can use the
   system socket (if system FPM is running).
4. Or add your user to `www-data` (`sudo usermod -aG www-data "$USER"`, then
   open a new WSL shell) so the system socket is accessible.

PHP receives the real `REQUEST_METHOD`, `REQUEST_URI`, `QUERY_STRING`,
`REMOTE_ADDR`, `SERVER_PORT`, `CONTENT_LENGTH`, `CONTENT_TYPE` (when sent), the
request body on stdin, and the request headers as `HTTP_*` parameters.

PHP's `Status:` header and other response headers are forwarded. The server
replaces `Content-Length` with the actual body length, sets `Connection:
keep-alive` or `close` to match the request (framed responses), and adds
`Content-Type: text/html` only when PHP did not send one. If FPM accepts the
request but stalls beyond `fpm_timeout`, the client receives `504 Gateway
Timeout`; an invalid or prematurely closed FastCGI response receives `502 Bad
Gateway`.

## Notes

- Each accepted connection is handled in a forked child, so a slow client does
  not block other requests. Finished children are reaped by the accept loop
  (a `SIGCHLD` handler wakes `accept`), and at most 64 connection children run
  at once; extra connections receive `503 Service Unavailable`.
- `SIGINT`/`SIGTERM` stop the server cleanly: the listener is closed and the
  server waits for in-flight connection children to finish.
- Default timeouts are configurable in `server.conf`: client request read/idle
  10 s, FPM response/send 30 s, executable with no output 10 s (the child is
  killed).
- Fatal startup errors (`socket`, `bind`, `listen`, privilege drop) are written
  to **stderr** and exit with code `69`.
- One access log line per response is written to **stderr** with a single write:
  `<ip> "<request line>" <status>`.
- Static responses include `Content-Type` (from the file extension) and
  `Content-Length`. Unknown extensions use `application/octet-stream`. A static
  file larger than `max_static_file_size` returns `503` instead of a partial
  body.
- HTTP/1.1 keep-alive is enabled by default and can be disabled with
  `Connection: close`; HTTP/1.0 closes unless the client requests keep-alive.
  Errors and executable responses close the connection.
- Request headers are read across multiple `read` calls until `\r\n\r\n` (up to
  `max_request_header_size`, default 8191 bytes), so fragmented requests and
  headers larger than 1023 bytes work.
- FastCGI writes are checked; a broken FPM connection falls back to the
  existing `502`/`index.html` path.
- TLS/HTTPS is not built in; terminate TLS in a reverse proxy in front of the
  server when HTTPS is needed.
