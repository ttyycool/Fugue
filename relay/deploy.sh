#!/usr/bin/env bash
# One-command installer / manager for Fugue Web Terminal Relay.
#
# Examples:
#   # 1) From your Mac directly to a remote server over SSH (recommended; no git/curl needed on server):
#   bash relay/deploy.sh --remote user@your-server --port 8765
#
#   # 2) Locally from a cloned repo:
#   bash relay/deploy.sh --port 8765
#
#   # 3) On the server from a configured repo URL (or private repo via git archive):
#   FUGUE_RELAY_RAW_BASE=https://your-git-host/org/Fugue/raw \
#     bash deploy.sh --port 8765
#   FUGUE_RELAY_GIT_URL=git@your-git-host:org/Fugue.git \
#     bash deploy.sh --port 8765
#
#   # Manage an installed instance:
#   bash relay/deploy.sh status|logs|stop|uninstall

set -euo pipefail

DEFAULT_PORT="${FUGUE_RELAY_PORT:-8765}"
DEFAULT_PREVIEW_PORT="${FUGUE_RELAY_PREVIEW_PORT:-}"
DEFAULT_HOST="${FUGUE_RELAY_HOST:-0.0.0.0}"
DEFAULT_MAX_TUNNELS="${FUGUE_RELAY_MAX_TUNNELS:-32}"
DEFAULT_MAX_STREAMS="${FUGUE_RELAY_MAX_STREAMS:-32}"
DEFAULT_MAX_CONNECTIONS="${FUGUE_RELAY_MAX_CONNECTIONS:-256}"
DEFAULT_AUTH_TOKEN="${FUGUE_RELAY_AUTH_TOKEN:-}"
DEFAULT_AUTH_TOKEN_FILE="${FUGUE_RELAY_AUTH_TOKEN_FILE:-}"
DEFAULT_SSL_CERT="${FUGUE_RELAY_TLS_CERT:-${FUGUE_RELAY_SSL_CERT:-}}"
DEFAULT_SSL_KEY="${FUGUE_RELAY_TLS_KEY:-${FUGUE_RELAY_SSL_KEY:-}}"
DEFAULT_GIT_URL="${FUGUE_RELAY_GIT_URL:-}"
DEFAULT_RAW_BASE="${FUGUE_RELAY_RAW_BASE:-}"
DEFAULT_REF="${FUGUE_RELAY_REF:-main}"

ACTION="deploy"
HOST="$DEFAULT_HOST"
PORT="$DEFAULT_PORT"
PREVIEW_PORT="$DEFAULT_PREVIEW_PORT"
MAX_TUNNELS="$DEFAULT_MAX_TUNNELS"
MAX_STREAMS="$DEFAULT_MAX_STREAMS"
MAX_CONNECTIONS="$DEFAULT_MAX_CONNECTIONS"
AUTH_TOKEN="$DEFAULT_AUTH_TOKEN"
AUTH_TOKEN_FILE="$DEFAULT_AUTH_TOKEN_FILE"
SSL_CERT="$DEFAULT_SSL_CERT"
SSL_KEY="$DEFAULT_SSL_KEY"
GIT_URL="$DEFAULT_GIT_URL"
RAW_BASE="$DEFAULT_RAW_BASE"
REF="$DEFAULT_REF"
SOURCE_FILE=""
REMOTE_TARGET=""
USE_SYSTEMD="auto"
INSTALL_DIR=""

usage() {
    cat <<'EOF'
Usage: deploy.sh [deploy|status|logs|stop|uninstall] [options]

Options:
  --port <PORT>            Listen port (default: 8765)
  --preview-port <PORT>    Also listen on PORT for the Web Shell side panel's previews of pages
                           and files on the Fugue machine (same TLS certificate; default: off, or
                           $FUGUE_RELAY_PREVIEW_PORT). Open it in the firewall too. Cookies are not
                           separated by port: see the README's preview section
  --host <HOST>            Bind address (default: 0.0.0.0)
  --max-tunnels <N>        Max concurrent Fugue desktop tunnels (default: 32)
  --max-streams <N>        Max concurrent browser streams per tunnel (default: 32)
  --max-connections <N>    Max total concurrent TCP connections (default: 256)
  --auth-token <TOKEN>     Shared bearer token Fugue must present to register a tunnel. Visible in
                           this machine's process list; prefer $FUGUE_RELAY_AUTH_TOKEN or
                           --auth-token-file. Without any of them the token of the previous deploy
                           is kept, or a random one is generated; it is printed when deploy ends
  --auth-token-file <FILE> Read the bearer token from FILE (or $FUGUE_RELAY_AUTH_TOKEN_FILE)
  --tls-cert <FILE>        Serve HTTPS/WSS with this certificate chain PEM file (requires
                           --tls-key; --ssl-cert is accepted too). Paths are on the server (~ is
                           the server user's home) and must be readable by the user the relay
                           runs as. Without TLS here or
                           in a reverse proxy, everything the relay carries crosses the network
                           in cleartext
  --tls-key <FILE>         TLS private key PEM file (requires --tls-cert; --ssl-key also works)
  --dir <PATH>             Install directory (default: ~/.fugue-relay, or /opt/fugue-relay as root).
                           With --remote it is a path on the server, and ~ is the server user's
                           home
  --ref <BRANCH>           Git branch/tag when fetching from repo (default: main)
  --raw-base <URL>         Raw file base URL (or $FUGUE_RELAY_RAW_BASE)
  --git-url <URL>          Git SSH/HTTPS URL fallback (or $FUGUE_RELAY_GIT_URL)
  --source <FILE>          Explicit local path to fugue_relay.py
  --remote <user@host>     Deploy to a remote server over SSH from this machine
  --systemd                Force installing a systemd service (requires root)
  --no-systemd             Force background nohup mode instead of systemd
  -h, --help               Show this help
EOF
}

require_arg() {
    if [ "$#" -lt 2 ]; then
        echo "Error: option $1 requires a value." >&2
        usage >&2
        exit 2
    fi
}

while [ $# -gt 0 ]; do
    case "$1" in
        deploy|start|restart|status|logs|stop|uninstall)
            ACTION="$1"
            shift
            ;;
        --port)            require_arg "$@"; PORT="$2"; shift 2 ;;
        --preview-port)    require_arg "$@"; PREVIEW_PORT="$2"; shift 2 ;;
        --host)            require_arg "$@"; HOST="$2"; shift 2 ;;
        --max-tunnels)     require_arg "$@"; MAX_TUNNELS="$2"; shift 2 ;;
        --max-streams)     require_arg "$@"; MAX_STREAMS="$2"; shift 2 ;;
        --max-connections) require_arg "$@"; MAX_CONNECTIONS="$2"; shift 2 ;;
        --auth-token)      require_arg "$@"; AUTH_TOKEN="$2"; shift 2 ;;
        --auth-token-file) require_arg "$@"; AUTH_TOKEN_FILE="$2"; shift 2 ;;
        --tls-cert|--ssl-cert) require_arg "$@"; SSL_CERT="$2"; shift 2 ;;
        --tls-key|--ssl-key)   require_arg "$@"; SSL_KEY="$2"; shift 2 ;;
        --dir)             require_arg "$@"; INSTALL_DIR="$2"; shift 2 ;;
        --ref)             require_arg "$@"; REF="$2"; shift 2 ;;
        --raw-base)        require_arg "$@"; RAW_BASE="$2"; shift 2 ;;
        --git-url)         require_arg "$@"; GIT_URL="$2"; shift 2 ;;
        --source)          require_arg "$@"; SOURCE_FILE="$2"; shift 2 ;;
        --remote)          require_arg "$@"; REMOTE_TARGET="$2"; shift 2 ;;
        --systemd)         USE_SYSTEMD="yes"; shift ;;
        --no-systemd)      USE_SYSTEMD="no"; shift ;;
        -h|--help)         usage; exit 0 ;;
        *)
            echo "Unknown option: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

SCRIPT_PATH="${BASH_SOURCE[0]:-}"
SCRIPT_DIR=""
if [ -n "$SCRIPT_PATH" ] && [ -f "$SCRIPT_PATH" ]; then
    SCRIPT_DIR="$(cd "$(dirname "$SCRIPT_PATH")" && pwd)"
fi

# A leading ~ that reached the script unexpanded (quoted here, or forwarded by --remote) means
# the home of the machine the script runs on.
expand_home() {
    case "$1" in
        "~") printf '%s\n' "$HOME" ;;
        "~/"*) printf '%s\n' "$HOME/${1#"~/"}" ;;
        *) printf '%s\n' "$1" ;;
    esac
}

# --remote passes the paths the user gave on to the server unexpanded, and never the default
# install dir filled in below from this machine's home.
REQUESTED_INSTALL_DIR="$INSTALL_DIR"
REQUESTED_SSL_CERT="$SSL_CERT"
REQUESTED_SSL_KEY="$SSL_KEY"
INSTALL_DIR="$(expand_home "$INSTALL_DIR")"
SSL_CERT="$(expand_home "$SSL_CERT")"
SSL_KEY="$(expand_home "$SSL_KEY")"

if [ -z "$INSTALL_DIR" ]; then
    if [ "$(id -u)" -eq 0 ]; then
        INSTALL_DIR="/opt/fugue-relay"
    else
        INSTALL_DIR="$HOME/.fugue-relay"
    fi
fi

RELAY_BIN="$INSTALL_DIR/fugue_relay.py"
PID_FILE="$INSTALL_DIR/relay.pid"
LOG_FILE="$INSTALL_DIR/relay.log"
PORT_FILE="$INSTALL_DIR/relay.port"
ENV_FILE="$INSTALL_DIR/relay.env"
TOKEN_FILE="$INSTALL_DIR/relay.token"
# Tunnel ownership lives in its own directory because the relay replaces the file atomically
# and so needs write access to the directory, which the service user lacks on $INSTALL_DIR.
STATE_DIR="$INSTALL_DIR/state"
STATE_FILE="$STATE_DIR/tunnels.json"
SERVICE_NAME="fugue-relay"
SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service"

# Loads a token supplied with --auth-token-file into AUTH_TOKEN and rejects values that cannot
# travel in an HTTP Authorization header. The token only ever passes through shell builtins and
# stdin, never through another command's arguments, which any local user can list.
load_supplied_auth_token() {
    if [ -n "$AUTH_TOKEN_FILE" ]; then
        if [ ! -r "$AUTH_TOKEN_FILE" ]; then
            echo "Error: cannot read --auth-token-file $AUTH_TOKEN_FILE." >&2
            exit 2
        fi
        AUTH_TOKEN="$(tr -d '\r\n' < "$AUTH_TOKEN_FILE")"
        if [ -z "$AUTH_TOKEN" ]; then
            echo "Error: --auth-token-file $AUTH_TOKEN_FILE is empty." >&2
            exit 2
        fi
    fi
    if [ -n "$AUTH_TOKEN" ] && printf '%s' "$AUTH_TOKEN" | LC_ALL=C grep -q '[^!-~]'; then
        echo "Error: the auth token may only contain printable ASCII characters without spaces." >&2
        exit 2
    fi
}

# Remote SSH push mode: ships both fugue_relay.py and deploy.sh in one SSH call.
if [ -n "$REMOTE_TARGET" ]; then
    LOCAL_RELAY="${SOURCE_FILE:-${SCRIPT_DIR}/fugue_relay.py}"
    LOCAL_DEPLOY="${SCRIPT_DIR}/deploy.sh"
    if [ ! -f "$LOCAL_RELAY" ] || [ ! -f "$LOCAL_DEPLOY" ]; then
        echo "Error: --remote must be run from the repository (missing $LOCAL_RELAY or $LOCAL_DEPLOY)." >&2
        exit 1
    fi
    REMOTE_ARGS=(
        "$ACTION"
        --host "$HOST"
        --port "$PORT"
        --max-tunnels "$MAX_TUNNELS"
        --max-streams "$MAX_STREAMS"
        --max-connections "$MAX_CONNECTIONS"
    )
    if [ -n "$PREVIEW_PORT" ]; then REMOTE_ARGS+=(--preview-port "$PREVIEW_PORT"); fi
    # Adds a path option for the server. An unquoted `~/x` was expanded to this machine's home
    # before the script saw it, and that path means nothing on the server: send it as the
    # server's ~ instead.
    add_server_path() {
        local option="$1" path="$2" mapped="$2"
        [ -n "$path" ] || return 0
        case "$path" in
            "$HOME") mapped="~" ;;
            "$HOME/"*) mapped="~/${path#"$HOME/"}" ;;
        esac
        if [ "$mapped" != "$path" ]; then
            echo "Note: $option $path is under this machine's home; using $mapped on $REMOTE_TARGET."
        fi
        REMOTE_ARGS+=("$option" "$mapped")
    }
    add_server_path --tls-cert "$REQUESTED_SSL_CERT"
    add_server_path --tls-key "$REQUESTED_SSL_KEY"
    add_server_path --dir "$REQUESTED_INSTALL_DIR"
    if [ "$USE_SYSTEMD" = "yes" ]; then REMOTE_ARGS+=(--systemd); fi
    if [ "$USE_SYSTEMD" = "no" ]; then REMOTE_ARGS+=(--no-systemd); fi

    QUOTED_ARGS=""
    for arg in "${REMOTE_ARGS[@]}"; do
        QUOTED_ARGS+=" $(printf '%q' "$arg")"
    done

    # A supplied token travels inside the tar stream on ssh's stdin and lands in the remote
    # 0700 temp directory. It must not appear in the ssh or remote bash command line, where
    # other users of either host could read it from the process list.
    TOKEN_TAR_ARGS=()
    REMOTE_TOKEN_ARG=""
    case "$ACTION" in
        deploy|start|restart) load_supplied_auth_token ;;
        *) AUTH_TOKEN="" ;;
    esac
    if [ -n "$AUTH_TOKEN" ]; then
        TOKEN_STAGE_DIR="$(mktemp -d)"
        trap 'rm -rf "$TOKEN_STAGE_DIR"' EXIT
        ( umask 077; printf '%s\n' "$AUTH_TOKEN" > "$TOKEN_STAGE_DIR/relay-auth-token" )
        TOKEN_TAR_ARGS=(-C "$TOKEN_STAGE_DIR" relay-auth-token)
        REMOTE_TOKEN_ARG=" --auth-token-file \"\$tmp/relay-auth-token\""
    fi

    echo "Deploying Fugue Relay to $REMOTE_TARGET (port $PORT)..."
    tar -C "$(dirname "$LOCAL_RELAY")" -cf - "$(basename "$LOCAL_RELAY")" "$(basename "$LOCAL_DEPLOY")" \
        ${TOKEN_TAR_ARGS[@]+"${TOKEN_TAR_ARGS[@]}"} \
        | ssh "$REMOTE_TARGET" "tmp=\$(mktemp -d) && trap 'rm -rf \"\$tmp\"' EXIT && tar -C \"\$tmp\" -xf - && bash \"\$tmp/deploy.sh\" --source \"\$tmp/fugue_relay.py\"${REMOTE_TOKEN_ARG}$QUOTED_ARGS"
    exit $?
fi

systemd_available() {
    [ "$USE_SYSTEMD" != "no" ] \
        && [ "$(id -u)" -eq 0 ] \
        && command -v systemctl >/dev/null 2>&1 \
        && [ -d /run/systemd/system ]
}

PYTHON_BIN="python3"

check_python() {
    local candidate
    for candidate in "${FUGUE_RELAY_PYTHON:-}" python3 python3.12 python3.11 python3.10 python3.9 python3.8 python3.7; do
        [ -n "$candidate" ] || continue
        if command -v "$candidate" >/dev/null 2>&1; then
            if "$candidate" -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 7) else 1)' 2>/dev/null; then
                PYTHON_BIN="$(command -v "$candidate")"
                return 0
            fi
        fi
    done
    echo "Error: Python 3.7+ is required (found: $(python3 --version 2>&1 || echo none))." >&2
    exit 1
}

is_valid_relay_script() {
    [ -s "$1" ] && head -n 1 "$1" | grep -q "python3" && grep -q "FugueRelayServer" "$1"
}

fetch_relay_script() {
    local dest="$1"
    local tmp="${dest}.tmp.$$"
    trap 'rm -f "$tmp"' RETURN

    # 1) Explicit --source
    if [ -n "$SOURCE_FILE" ]; then
        if ! is_valid_relay_script "$SOURCE_FILE"; then
            echo "Error: invalid relay script at $SOURCE_FILE" >&2
            exit 1
        fi
        cp "$SOURCE_FILE" "$tmp"
        chmod 755 "$tmp"
        mv -f "$tmp" "$dest"
        return 0
    fi

    # 2) Sibling fugue_relay.py when run from a local checkout
    if [ -n "$SCRIPT_DIR" ] && [ -f "$SCRIPT_DIR/fugue_relay.py" ] && is_valid_relay_script "$SCRIPT_DIR/fugue_relay.py"; then
        cp "$SCRIPT_DIR/fugue_relay.py" "$tmp"
        chmod 755 "$tmp"
        mv -f "$tmp" "$dest"
        return 0
    fi

    # 3) Fetch via configured HTTPS raw URL (e.g. GitHub / GitLab)
    if [ -n "$RAW_BASE" ] && command -v curl >/dev/null 2>&1; then
        local raw_url="${RAW_BASE%/}/${REF}/relay/fugue_relay.py"
        if curl -fsSL --connect-timeout 8 --max-time 25 "$raw_url" -o "$tmp" 2>/dev/null && is_valid_relay_script "$tmp"; then
            chmod 755 "$tmp"
            mv -f "$tmp" "$dest"
            echo "Fetched fugue_relay.py from $raw_url"
            return 0
        fi
    fi

    # 4) Fallback via configured git archive (works on private repos with SSH keys)
    if [ -n "$GIT_URL" ] && command -v git >/dev/null 2>&1; then
        if git archive --remote="$GIT_URL" "$REF" relay/fugue_relay.py 2>/dev/null | tar -xO > "$tmp" && is_valid_relay_script "$tmp"; then
            chmod 755 "$tmp"
            mv -f "$tmp" "$dest"
            echo "Fetched fugue_relay.py via git archive ($GIT_URL @ $REF)"
            return 0
        fi
    fi

    # 5) Keep already installed script if present during restart
    if is_valid_relay_script "$dest"; then
        echo "Using existing $dest"
        return 0
    fi

    echo "Error: could not locate or fetch fugue_relay.py." >&2
    echo "Provide --source <file>, --raw-base <url> (FUGUE_RELAY_RAW_BASE), --git-url <url> (FUGUE_RELAY_GIT_URL), or deploy from a clone with --remote user@server." >&2
    exit 1
}

is_relay_pid() {
    local pid="$1"
    [[ "$pid" =~ ^[0-9]+$ ]] || return 1
    if [ -r "/proc/${pid}/cmdline" ]; then
        tr '\0' ' ' < "/proc/${pid}/cmdline" 2>/dev/null | grep -Fq "fugue_relay.py"
        return $?
    fi
    if command -v ps >/dev/null 2>&1; then
        ps -p "$pid" -o args= 2>/dev/null | grep -Fq "fugue_relay.py"
        return $?
    fi
    return 1
}

systemd_quote_arg() {
    local val="$1"
    if [[ "$val" == *$'\n'* || "$val" == *$'\r'* ]]; then
        echo "Error: newline characters are not permitted in systemd unit arguments." >&2
        exit 2
    fi
    val="${val//\\/\\\\}"
    val="${val//\"/\\\"}"
    val="${val//%/%%}"
    val="${val//\$/\$\$}"
    printf '"%s"' "$val"
}

# Reads the token an earlier version of this script stored for systemd in relay.env.
legacy_env_file_token() {
    [ -r "$ENV_FILE" ] || return 0
    "$PYTHON_BIN" - "$ENV_FILE" <<'PY' 2>/dev/null || true
import re, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    for line in fh:
        match = re.match(r'FUGUE_RELAY_AUTH_TOKEN="(.*)"\s*$', line)
        if match:
            print(re.sub(r"\\(.)", r"\1", match.group(1)))
            break
PY
}

# Settles AUTH_TOKEN for this deploy: a supplied token wins, otherwise the installed one is
# kept so redeploys do not disconnect Fugue, otherwise a random one is generated.
resolve_auth_token() {
    load_supplied_auth_token
    if [ -n "$AUTH_TOKEN" ]; then
        TOKEN_ORIGIN="supplied"
        return 0
    fi
    if [ -s "$TOKEN_FILE" ]; then
        AUTH_TOKEN="$(tr -d '\r\n' < "$TOKEN_FILE")"
        TOKEN_ORIGIN="kept from the previous deploy"
    fi
    if [ -z "$AUTH_TOKEN" ]; then
        AUTH_TOKEN="$(legacy_env_file_token)"
        TOKEN_ORIGIN="kept from the previous deploy"
    fi
    if [ -z "$AUTH_TOKEN" ]; then
        AUTH_TOKEN="$("$PYTHON_BIN" -c 'import secrets; print(secrets.token_urlsafe(32))')"
        TOKEN_ORIGIN="newly generated"
    fi
    if [ -z "$AUTH_TOKEN" ]; then
        echo "Error: could not generate an auth token." >&2
        exit 1
    fi
}

write_token_file() {
    local tmp="${TOKEN_FILE}.tmp.$$"
    ( umask 077; printf '%s\n' "$AUTH_TOKEN" > "$tmp" )
    chmod 600 "$tmp"
    mv -f "$tmp" "$TOKEN_FILE"
    rm -f "$ENV_FILE"
}

stop_existing() {
    if [ -f "$SERVICE_FILE" ] && command -v systemctl >/dev/null 2>&1 && [ "$(id -u)" -eq 0 ]; then
        systemctl stop "$SERVICE_NAME" 2>/dev/null || true
    fi
    if [ -f "$PID_FILE" ]; then
        local old_pid
        old_pid="$(cat "$PID_FILE" 2>/dev/null || true)"
        if [ -n "$old_pid" ] && kill -0 "$old_pid" 2>/dev/null; then
            if is_relay_pid "$old_pid"; then
                kill "$old_pid" 2>/dev/null || true
                for _ in $(seq 1 25); do
                    kill -0 "$old_pid" 2>/dev/null || break
                    sleep 0.1
                done
                if kill -0 "$old_pid" 2>/dev/null && is_relay_pid "$old_pid"; then
                    kill -9 "$old_pid" 2>/dev/null || true
                fi
            else
                echo "Warning: ignoring stale PID file ($old_pid does not match fugue_relay.py)." >&2
            fi
        fi
        rm -f "$PID_FILE"
    fi
}

check_health() {
    local check_port="$1"
    local scheme="http"
    if [ -n "$SSL_CERT" ]; then
        scheme="https"
    fi
    "$PYTHON_BIN" - "$check_port" "$scheme" <<'PY'
import json, ssl, sys, urllib.request
port, scheme = sys.argv[1], sys.argv[2]
ctx = None
if scheme == "https":
    ctx = ssl.create_default_context()
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
try:
    with urllib.request.urlopen("%s://127.0.0.1:%s/healthz" % (scheme, port), timeout=1.5, context=ctx) as resp:
        data = json.loads(resp.read().decode("utf-8"))
        if data.get("ok"):
            print(json.dumps(data))
            raise SystemExit(0)
except Exception:
    pass
raise SystemExit(1)
PY
}

detect_ip_hint() {
    "$PYTHON_BIN" - <<'PY' 2>/dev/null || true
import socket
try:
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.connect(("8.8.8.8", 80))
    ip = s.getsockname()[0]
    s.close()
    print(ip)
except Exception:
    pass
PY
}

ensure_service_user() {
    if id -u fugue-relay >/dev/null 2>&1; then
        echo "fugue-relay"
        return 0
    fi
    if command -v useradd >/dev/null 2>&1; then
        useradd --system --no-create-home --shell /usr/sbin/nologin fugue-relay 2>/dev/null || \
        useradd -r -M -s /sbin/nologin fugue-relay 2>/dev/null || true
        if id -u fugue-relay >/dev/null 2>&1; then
            echo "fugue-relay"
            return 0
        fi
    fi
    echo "nobody"
}

case "$ACTION" in
    stop)
        stop_existing
        echo "Fugue Relay stopped."
        exit 0
        ;;

    uninstall)
        stop_existing
        if [ -f "$SERVICE_FILE" ] && [ "$(id -u)" -eq 0 ]; then
            systemctl disable "$SERVICE_NAME" 2>/dev/null || true
            rm -f "$SERVICE_FILE"
            systemctl daemon-reload 2>/dev/null || true
        fi
        rm -rf "$INSTALL_DIR"
        echo "Fugue Relay uninstalled."
        exit 0
        ;;

    logs)
        if [ -f "$SERVICE_FILE" ] && command -v journalctl >/dev/null 2>&1 && systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
            exec journalctl -u "$SERVICE_NAME" -n 50 -f
        elif [ -f "$LOG_FILE" ]; then
            tail -n 50 "$LOG_FILE"
        else
            echo "No log file found at $LOG_FILE"
        fi
        exit 0
        ;;

    status)
        check_python
        ACTIVE_PORT="$PORT"
        if [ -f "$PORT_FILE" ]; then
            ACTIVE_PORT="$(cat "$PORT_FILE" 2>/dev/null || echo "$PORT")"
        fi
        if health="$(check_health "$ACTIVE_PORT")"; then
            pid_info=""
            if [ -f "$PID_FILE" ]; then
                pid_info=" (PID $(cat "$PID_FILE"))"
            fi
            echo "Fugue Relay is running on port ${ACTIVE_PORT}${pid_info}: $health"
            exit 0
        else
            echo "Fugue Relay is NOT running on port ${ACTIVE_PORT}."
            exit 1
        fi
        ;;

    deploy|start|restart)
        check_python
        if ! [[ "$PORT" =~ ^[0-9]+$ ]] || [ "$PORT" -lt 1 ] || [ "$PORT" -gt 65535 ]; then
            echo "Error: --port must be between 1 and 65535 (got: $PORT)." >&2
            exit 2
        fi
        if { [ -n "$SSL_CERT" ] && [ -z "$SSL_KEY" ]; } || { [ -z "$SSL_CERT" ] && [ -n "$SSL_KEY" ]; }; then
            echo "Error: --tls-cert and --tls-key must both be provided." >&2
            exit 2
        fi
        if [ -n "$PREVIEW_PORT" ]; then
            if ! [[ "$PREVIEW_PORT" =~ ^[0-9]+$ ]] || [ "$PREVIEW_PORT" -lt 1 ] || [ "$PREVIEW_PORT" -gt 65535 ] || [ "$PREVIEW_PORT" = "$PORT" ]; then
                echo "Error: --preview-port must be between 1 and 65535 and differ from --port (got: $PREVIEW_PORT)." >&2
                exit 2
            fi
        fi

        mkdir -p "$INSTALL_DIR"
        resolve_auth_token
        fetch_relay_script "$RELAY_BIN"
        stop_existing
        echo "$PORT" > "$PORT_FILE"
        write_token_file
        mkdir -p "$STATE_DIR"
        chmod 700 "$STATE_DIR"

        EXTRA_ARGS=(--auth-token-file "$TOKEN_FILE" --state-file "$STATE_FILE")
        if [ -n "$PREVIEW_PORT" ]; then
            EXTRA_ARGS+=(--preview-port "$PREVIEW_PORT")
        fi
        if [ -n "$SSL_CERT" ]; then
            EXTRA_ARGS+=(--tls-cert "$SSL_CERT" --tls-key "$SSL_KEY")
        fi

        if systemd_available || [ "$USE_SYSTEMD" = "yes" ]; then
            if [ "$(id -u)" -ne 0 ]; then
                echo "Error: --systemd requires root (run with sudo)." >&2
                exit 1
            fi
            SERVICE_USER="$(ensure_service_user)"
            chown "${SERVICE_USER}" "$TOKEN_FILE" 2>/dev/null || true
            chown -R "${SERVICE_USER}" "$STATE_DIR" 2>/dev/null || true

            EXEC_CMD_ARGS=(
                "$PYTHON_BIN" -u "$RELAY_BIN"
                --host "$HOST"
                --port "$PORT"
                --max-tunnels "$MAX_TUNNELS"
                --max-streams "$MAX_STREAMS"
                --max-connections "$MAX_CONNECTIONS"
            )
            if [ "${#EXTRA_ARGS[@]}" -gt 0 ]; then
                EXEC_CMD_ARGS+=("${EXTRA_ARGS[@]}")
            fi
            EXEC_START=""
            for arg in "${EXEC_CMD_ARGS[@]}"; do
                EXEC_START+="${EXEC_START:+ }$(systemd_quote_arg "$arg")"
            done
            CAP_LINE=""
            if [ "$PORT" -lt 1024 ] || { [ -n "$PREVIEW_PORT" ] && [ "$PREVIEW_PORT" -lt 1024 ]; }; then
                CAP_LINE="AmbientCapabilities=CAP_NET_BIND_SERVICE"
            fi

            cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=Fugue Web Terminal Relay
After=network.target

[Service]
User=${SERVICE_USER}
NoNewPrivileges=yes
${CAP_LINE}
ExecStart=${EXEC_START}
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
            systemctl daemon-reload
            systemctl enable --now "$SERVICE_NAME"
            MODE_LABEL="systemd ($SERVICE_NAME, user=$SERVICE_USER)"
        else
            nohup "$PYTHON_BIN" -u "$RELAY_BIN" \
                --host "$HOST" \
                --port "$PORT" \
                --max-tunnels "$MAX_TUNNELS" \
                --max-streams "$MAX_STREAMS" \
                --max-connections "$MAX_CONNECTIONS" \
                ${EXTRA_ARGS[@]+"${EXTRA_ARGS[@]}"} \
                >> "$LOG_FILE" 2>&1 </dev/null &
            RELAY_PID=$!
            echo "$RELAY_PID" > "$PID_FILE"
            MODE_LABEL="background (PID $RELAY_PID)"
        fi

        HEALTH=""
        for _ in $(seq 1 30); do
            if HEALTH="$(check_health "$PORT")"; then
                break
            fi
            sleep 0.15
        done

        if [ -z "$HEALTH" ]; then
            echo "Error: Fugue Relay failed health check on port $PORT." >&2
            if [ -f "$LOG_FILE" ]; then
                echo "--- Recent log ($LOG_FILE) ---" >&2
                tail -n 20 "$LOG_FILE" >&2 || true
            fi
            exit 1
        fi

        IP_HINT="$(detect_ip_hint)"
        echo ""
        echo "Fugue Web Terminal Relay deployed successfully!"
        echo "  Mode:    $MODE_LABEL"
        echo "  Listen:  ${HOST}:${PORT}"
        if [ -n "$PREVIEW_PORT" ]; then
            echo "  Preview: ${HOST}:${PREVIEW_PORT} (side panel previews; open this port in the firewall too)"
        fi
        echo "  Health:  $HEALTH"
        if [ -n "$SSL_CERT" ]; then
            echo "  Fugue Settings -> Server address: https://<host name on the certificate>  Port: $PORT"
        elif [ -n "$IP_HINT" ]; then
            echo "  Fugue Settings -> Server address: $IP_HINT  Port: $PORT"
        else
            echo "  Fugue Settings -> Server address: <this-server-ip>  Port: $PORT"
        fi
        if [ -z "$SSL_CERT" ]; then
            echo "  Warning: no TLS. Unless an HTTPS reverse proxy fronts this port, access links, session"
            echo "           tokens and keystrokes cross the network in cleartext (see --tls-cert / README)."
        fi
        echo "  Auth token ($TOKEN_ORIGIN): $AUTH_TOKEN"
        echo "  Paste the auth token into Fugue: Settings -> Integrations -> Feishu -> Relay auth token, then click Apply."
        echo "  Install: $INSTALL_DIR"
        if [ "$MODE_LABEL" != "systemd ($SERVICE_NAME, user=${SERVICE_USER:-})" ]; then
            echo "  Log:     $LOG_FILE"
        fi
        ;;
esac
