#!/usr/bin/env bash
# Serviceized installer & manager for `fugue-server` on Linux (systemd user/system service
# with supervised background daemon fallback for containers/Devboxes without systemd).
#
# Examples:
#   # Install & start locally with Relay + LAN direct access:
#   bash scripts/install-linux-service.sh install --relay 192.0.2.22:8765 --port 17777
#
#   # Deploy & install to a remote Linux server over SSH from your Mac:
#   bash scripts/install-linux-service.sh install --remote devbox.qa@192.0.2.22 --relay 192.0.2.22:8765
#
#   # Manage service:
#   bash scripts/install-linux-service.sh status|start|stop|restart|logs|uninstall [--remote user@host]

set -euo pipefail

ACTION="install"
case "${1:-}" in
    install|uninstall|start|stop|restart|status|logs)
        ACTION="$1"
        shift
        ;;
    -h|--help)
        ACTION="help"
        ;;
esac

RELAY_URL="${FUGUE_RELAY_URL:-}"
PORT="${FUGUE_HTTP_PORT:-17777}"
ALLOW_LAN="${FUGUE_ALLOW_LAN:-1}"
TOKEN="${FUGUE_AUTH_TOKEN:-}"
RELAY_TOKEN="${FUGUE_RELAY_AUTH_TOKEN:-}"
NODE_NAME="${FUGUE_NODE_NAME:-}"
TUNNEL_ID="${FUGUE_TUNNEL_ID:-}"
LOCAL_BIN=""
REMOTE_TARGET=""
USE_SYSTEMD="auto"

usage() {
    cat <<'EOF'
Usage: install-linux-service.sh [install|uninstall|start|stop|restart|status|logs] [options]

Options:
  --relay <host[:port]|url>  Connect outbound to a Fugue Relay server (e.g. 192.0.2.22:8765)
  --port <PORT>              HTTP/WebSocket listen port (default: 17777)
  --local-only               Bind 127.0.0.1 instead of 0.0.0.0 (access via Relay or SSH only)
  --token <TOKEN>            Auth token (default: reuse existing or auto-generate)
  --relay-token <TOKEN>      The relay's --auth-token (default: reuse existing)
  --node-name <NAME>         Friendly name shown in Relay Hub (default: hostname)
  --tunnel-id <ID>           Optional custom tunnel ID on Relay
  --bin <PATH>               Local path to prebuilt Linux fugue-server binary
  --remote <user@host>       Run this command on a remote Linux host over SSH
  --systemd                  Force systemd service installation
  --no-systemd               Force supervised background daemon mode
  -h, --help                 Show this help
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --relay) RELAY_URL="${2:?missing --relay}"; shift 2 ;;
        --port) PORT="${2:?missing --port}"; shift 2 ;;
        --local-only) ALLOW_LAN="0"; shift ;;
        --token) TOKEN="${2:?missing --token}"; shift 2 ;;
        --relay-token) RELAY_TOKEN="${2:?missing --relay-token}"; shift 2 ;;
        --node-name) NODE_NAME="${2:?missing --node-name}"; shift 2 ;;
        --tunnel-id) TUNNEL_ID="${2:?missing --tunnel-id}"; shift 2 ;;
        --bin) LOCAL_BIN="${2:?missing --bin}"; shift 2 ;;
        --remote) REMOTE_TARGET="${2:?missing --remote}"; shift 2 ;;
        --systemd) USE_SYSTEMD="yes"; shift ;;
        --no-systemd) USE_SYSTEMD="no"; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
done

if [[ "$ACTION" == "help" ]]; then
    usage
    exit 0
fi

# Remote SSH delegation mode
if [[ -n "$REMOTE_TARGET" ]]; then
    SCRIPT_SELF="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
    REMOTE_BIN_ARG=""
    if [[ -n "$LOCAL_BIN" ]]; then
        if [[ ! -f "$LOCAL_BIN" ]]; then
            echo "Local binary not found: $LOCAL_BIN" >&2
            exit 1
        fi
        echo "==> Uploading $(basename "$LOCAL_BIN") to $REMOTE_TARGET:~/.local/bin/fugue-server"
        ssh -o BatchMode=yes "$REMOTE_TARGET" "mkdir -p ~/.local/bin"
        scp -q "$LOCAL_BIN" "$REMOTE_TARGET:~/.local/bin/fugue-server.new"
        ssh -o BatchMode=yes "$REMOTE_TARGET" "chmod +x ~/.local/bin/fugue-server.new && mv -f ~/.local/bin/fugue-server.new ~/.local/bin/fugue-server"
        REMOTE_BIN_ARG="--bin \$HOME/.local/bin/fugue-server"
    fi
    REMOTE_ARGS=("$ACTION" "--port" "$PORT")
    [[ "$ALLOW_LAN" == "0" ]] && REMOTE_ARGS+=("--local-only")
    [[ -n "$RELAY_URL" ]] && REMOTE_ARGS+=("--relay" "$RELAY_URL")
    [[ -n "$TOKEN" ]] && REMOTE_ARGS+=("--token" "$TOKEN")
    [[ -n "$RELAY_TOKEN" ]] && REMOTE_ARGS+=("--relay-token" "$RELAY_TOKEN")
    [[ -n "$NODE_NAME" ]] && REMOTE_ARGS+=("--node-name" "$NODE_NAME")
    [[ -n "$TUNNEL_ID" ]] && REMOTE_ARGS+=("--tunnel-id" "$TUNNEL_ID")
    [[ "$USE_SYSTEMD" == "yes" ]] && REMOTE_ARGS+=("--systemd")
    [[ "$USE_SYSTEMD" == "no" ]] && REMOTE_ARGS+=("--no-systemd")

    # Forward script over stdin with properly quoted arguments
    QUOTED_ARGS=""
    for a in "${REMOTE_ARGS[@]}"; do
        QUOTED_ARGS+=" $(printf '%q' "$a")"
    done
    exec ssh -o BatchMode=yes "$REMOTE_TARGET" "bash -s --$QUOTED_ARGS" < "$SCRIPT_SELF"
fi

IS_ROOT=0
if [[ "$(id -u)" -eq 0 ]]; then
    IS_ROOT=1
fi

if [[ "$IS_ROOT" -eq 1 ]]; then
    BIN_DIR="/usr/local/bin"
    STATE_DIR="/var/lib/fugue"
    SERVICE_MODE_DEFAULT="system"
else
    BIN_DIR="${HOME}/.local/bin"
    STATE_DIR="${HOME}/.local/state/fugue"
    SERVICE_MODE_DEFAULT="user"
fi

BIN_PATH="${BIN_DIR}/fugue-server"
CONFIG_FILE="${STATE_DIR}/server-config.json"
TOKEN_FILE="${STATE_DIR}/server.token"
PID_FILE="${STATE_DIR}/server.pid"
SUP_PID_FILE="${STATE_DIR}/supervisor.pid"
INFO_FILE="${STATE_DIR}/server-info.json"
LOG_FILE="${STATE_DIR}/server.log"

has_systemd() {
    if [[ "$USE_SYSTEMD" == "no" ]]; then
        return 1
    fi
    command -v systemctl >/dev/null 2>&1 || return 1
    if [[ "$IS_ROOT" -eq 1 ]]; then
        [[ -d /run/systemd/system ]]
    else
        systemctl --user show-environment >/dev/null 2>&1
    fi
}

svc_systemctl() {
    if [[ "$IS_ROOT" -eq 1 ]]; then
        systemctl "$@"
    else
        systemctl --user "$@"
    fi
}

stop_daemon_fallback() {
    if [[ -f "$SUP_PID_FILE" ]]; then
        local spid
        spid="$(cat "$SUP_PID_FILE" 2>/dev/null || true)"
        if [[ -n "$spid" ]] && kill -0 "$spid" 2>/dev/null; then
            kill "$spid" 2>/dev/null || true
        fi
        rm -f "$SUP_PID_FILE"
    fi
    if [[ -f "$PID_FILE" ]]; then
        local pid
        pid="$(cat "$PID_FILE" 2>/dev/null || true)"
        if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
            kill "$pid" 2>/dev/null || true
            for _ in $(seq 1 25); do
                kill -0 "$pid" 2>/dev/null || break
                sleep 0.1
            done
            kill -9 "$pid" 2>/dev/null || true
        fi
        rm -f "$PID_FILE" "$INFO_FILE"
    fi
}

start_daemon_fallback() {
    mkdir -p "$STATE_DIR"
    stop_daemon_fallback
    # Lightweight auto-restarting supervisor loop (daemonized cleanly via setsid)
    local sup_script="${STATE_DIR}/run-supervised.sh"
    cat > "$sup_script" <<EOF
#!/usr/bin/env bash
set -u
echo \$\$ > "${SUP_PID_FILE}"
trap 'if [ -f "${PID_FILE}" ]; then kill "\$(cat "${PID_FILE}")" 2>/dev/null || true; fi; rm -f "${SUP_PID_FILE}"; exit 0' TERM INT
while true; do
    "${BIN_PATH}" --state-dir "${STATE_DIR}" >> "${LOG_FILE}" 2>&1
    rc=\$?
    echo "\$(date -Iseconds) [supervisor] fugue-server exited (code=\$rc), restarting in 2s..." >> "${LOG_FILE}"
    sleep 2
done
EOF
    chmod +x "$sup_script"
    if command -v setsid >/dev/null 2>&1; then
        setsid "$sup_script" </dev/null >>"$LOG_FILE" 2>&1 &
    else
        nohup "$sup_script" </dev/null >>"$LOG_FILE" 2>&1 &
    fi
    for _ in $(seq 1 30); do
        if [[ -f "$PID_FILE" ]] && kill -0 "$(cat "$PID_FILE" 2>/dev/null || echo 0)" 2>/dev/null; then
            sleep 0.4
            return 0
        fi
        sleep 0.1
    done
    echo "Warning: fugue-server started in supervisor mode; check ${LOG_FILE}" >&2
}

write_config() {
    mkdir -p "$STATE_DIR"
    python3 - "$CONFIG_FILE" "$TOKEN_FILE" "$PORT" "$ALLOW_LAN" "$TOKEN" "$RELAY_URL" "$NODE_NAME" "$TUNNEL_ID" "$RELAY_TOKEN" <<'PY'
import json, os, socket, sys, uuid

cfg_path, tok_path, port_s, allow_lan_s, token, relay_url, node_name, tunnel_id, relay_token = sys.argv[1:10]
existing = {}
if os.path.exists(cfg_path):
    try:
        with open(cfg_path, "r", encoding="utf-8") as fh:
            existing = json.load(fh)
    except Exception:
        existing = {}

final_token = token.strip() or str(existing.get("auth_token") or "").strip()
if not final_token and os.path.exists(tok_path):
    try:
        final_token = open(tok_path, "r", encoding="utf-8").read().strip()
    except Exception:
        pass
if not final_token:
    final_token = uuid.uuid4().hex

final_relay = relay_url.strip() or str(existing.get("relay_url") or "").strip()
final_node = node_name.strip() or str(existing.get("node_name") or "").strip() or socket.gethostname()
final_tid = tunnel_id.strip() or str(existing.get("tunnel_id") or "").strip()
final_relay_token = relay_token.strip() or str(existing.get("relay_auth_token") or "").strip()

# server-config.json is the server's one configuration; keep fields this script does not set.
cfg = dict(existing)
cfg.update({
    "http_port": int(port_s),
    "allow_lan": allow_lan_s != "0",
    "auth_token": final_token,
    "relay_enabled": bool(final_relay),
    "relay_url": final_relay,
    "relay_auth_token": final_relay_token,
    "tunnel_id": final_tid,
    "node_name": final_node,
})
fd = os.open(cfg_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, "w", encoding="utf-8") as fh:
    json.dump(cfg, fh, indent=2)
    fh.write("\n")
os.chmod(cfg_path, 0o600)
with open(tok_path, "w", encoding="utf-8") as fh:
    fh.write(final_token + "\n")
os.chmod(tok_path, 0o600)
PY
}

show_status() {
    local running_pid=""
    if [[ -f "$PID_FILE" ]]; then
        local p
        p="$(cat "$PID_FILE" 2>/dev/null || true)"
        if [[ -n "$p" ]] && kill -0 "$p" 2>/dev/null; then
            running_pid="$p"
        fi
    fi
    echo "============================================================"
    echo "  Fugue Server (Linux Service)"
    echo "============================================================"
    if [[ -n "$running_pid" ]]; then
        echo "  Status    : RUNNING (PID ${running_pid})"
    else
        echo "  Status    : STOPPED"
    fi
    if has_systemd; then
        echo "  Manager   : systemd (${SERVICE_MODE_DEFAULT})"
    else
        echo "  Manager   : supervised background daemon"
    fi
    python3 - "$CONFIG_FILE" "$INFO_FILE" <<'PY'
import json, os, socket, sys
cfg_p, info_p = sys.argv[1:3]
cfg = json.load(open(cfg_p)) if os.path.exists(cfg_p) else {}
info = json.load(open(info_p)) if os.path.exists(info_p) else {}
tok = cfg.get("auth_token", "")
suffix = f"/mobile?token={tok}" if tok else "/mobile"
if info:
    print(f"  Relay     : {info.get('relay_state', 'disconnected')} {info.get('relay_url') or ''}")
    print(f"  Sessions  : {info.get('session_count', 0)} (blocks: {info.get('block_count', 0)})")
if tok:
    print(f"  Token     : {tok}")
if info.get("relay_url"):
    print(f"  Relay URL : {info['relay_url']}{suffix}")
try:
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.connect(("8.8.8.8", 80))
    lan_ip = s.getsockname()[0]
    s.close()
except Exception:
    lan_ip = "127.0.0.1"
port = cfg.get("http_port", 17777)
if cfg.get("allow_lan", True):
    print(f"  Direct URL: http://{lan_ip}:{port}{suffix}")
else:
    print(f"  Local URL : http://127.0.0.1:{port}{suffix}")
PY
    echo "  Binary    : ${BIN_PATH}"
    echo "  Config    : ${CONFIG_FILE}"
    echo "  Log       : ${LOG_FILE}"
    echo "============================================================"
}

install_service() {
    mkdir -p "$BIN_DIR" "$STATE_DIR"
    if [[ -n "$LOCAL_BIN" ]] && [[ "$LOCAL_BIN" != "$BIN_PATH" ]]; then
        cp -f "$LOCAL_BIN" "${BIN_PATH}.new"
        chmod +x "${BIN_PATH}.new"
        mv -f "${BIN_PATH}.new" "$BIN_PATH"
        # The `fugue` CLI beside the server binary, where its terminals find it.
        if [[ -f "$(dirname "$LOCAL_BIN")/fugue" ]]; then
            cp -f "$(dirname "$LOCAL_BIN")/fugue" "${BIN_DIR}/fugue.new"
            chmod +x "${BIN_DIR}/fugue.new"
            mv -f "${BIN_DIR}/fugue.new" "${BIN_DIR}/fugue"
        fi
    fi
    if [[ ! -x "$BIN_PATH" ]]; then
        echo "Error: fugue-server binary not found at ${BIN_PATH}. Pass --bin <path>." >&2
        exit 1
    fi
    write_config

    if has_systemd; then
        local unit_dir unit_file
        if [[ "$IS_ROOT" -eq 1 ]]; then
            unit_dir="/etc/systemd/system"
        else
            unit_dir="${HOME}/.config/systemd/user"
        fi
        mkdir -p "$unit_dir"
        unit_file="${unit_dir}/fugue-server.service"
        cat > "$unit_file" <<EOF
[Unit]
Description=Fugue Terminal Server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=${BIN_PATH} --state-dir ${STATE_DIR}
Restart=always
RestartSec=3
StandardOutput=append:${LOG_FILE}
StandardError=append:${LOG_FILE}

[Install]
WantedBy=default.target
EOF
        svc_systemctl daemon-reload
        svc_systemctl enable fugue-server.service >/dev/null 2>&1 || true
        svc_systemctl restart fugue-server.service
        if [[ "$IS_ROOT" -eq 0 ]] && command -v loginctl >/dev/null 2>&1; then
            loginctl enable-linger "$(id -un)" >/dev/null 2>&1 || true
        fi
        sleep 0.6
    else
        start_daemon_fallback
    fi
    show_status
}

uninstall_service() {
    if has_systemd; then
        svc_systemctl stop fugue-server.service >/dev/null 2>&1 || true
        svc_systemctl disable fugue-server.service >/dev/null 2>&1 || true
        if [[ "$IS_ROOT" -eq 1 ]]; then
            rm -f /etc/systemd/system/fugue-server.service
        else
            rm -f "${HOME}/.config/systemd/user/fugue-server.service"
        fi
        svc_systemctl daemon-reload >/dev/null 2>&1 || true
    fi
    stop_daemon_fallback
    echo "[fugue-server] Service uninstalled (config preserved in ${STATE_DIR})"
}

case "$ACTION" in
    install) install_service ;;
    uninstall) uninstall_service ;;
    start)
        if has_systemd; then svc_systemctl start fugue-server.service; else start_daemon_fallback; fi
        show_status
        ;;
    stop)
        if has_systemd; then svc_systemctl stop fugue-server.service || true; fi
        stop_daemon_fallback
        echo "[fugue-server] Stopped"
        ;;
    restart)
        if has_systemd; then svc_systemctl restart fugue-server.service; else start_daemon_fallback; fi
        show_status
        ;;
    status) show_status ;;
    logs)
        if [[ -f "$LOG_FILE" ]]; then tail -n 80 "$LOG_FILE"; else echo "No log file at ${LOG_FILE}"; fi
        ;;
esac
