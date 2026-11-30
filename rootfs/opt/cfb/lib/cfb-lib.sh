#!/bin/bash
# Shared helpers for the cfb-* scripts. Sourced, never executed.
# Secrets rule: nothing here may print, trace or write CODE_TOKEN.

CFB_STATE_DIR="${CFB_STATE_DIR:-/var/lib/cfb}"
CFB_STATUS_FILE="${CFB_STATUS_FILE:-${CFB_STATE_DIR}/status.json}"
CFB_VENV="${CFB_VENV:-/venv/main}"
CFB_CODE_DIR="${CFB_CODE_DIR:-/opt/service}"

# Code source/ref/commit (never secrets), saved by cfb-prepare so later steps report them too.
cfb_save_code_info() {
    printf 'CFB_STATUS_SOURCE=%q\nCFB_STATUS_REF=%q\nCFB_STATUS_COMMIT=%q\n' \
        "${CFB_STATUS_SOURCE:-}" "${CFB_STATUS_REF:-}" "${CFB_STATUS_COMMIT:-}" >"${CFB_STATE_DIR}/code_info"
}
# shellcheck disable=SC1091
[[ -f "${CFB_STATE_DIR}/code_info" ]] && source "${CFB_STATE_DIR}/code_info"

cfb_redact_url() {  # drop user:pass@ and ?query / #fragment (presigned URLs carry secrets there)
    local u=$1 scheme rest host
    [[ "$u" == *://* ]] || { printf '%s' "${u%%[?#]*}"; return; }
    scheme=${u%%://*}; rest=${u#*://}; host=${rest%%/*}
    [[ "$rest" == */* ]] && rest="/${rest#*/}" || rest=""
    printf '%s://%s%s' "$scheme" "${host##*@}" "${rest%%[?#]*}"
}

cfb_forget_code_info() {  # a fresh prepare must not report the previous run's ref/commit
    rm -f "${CFB_STATE_DIR}/code_info" "${CFB_STATE_DIR}/prepared"
    unset CFB_STATUS_SOURCE CFB_STATUS_REF CFB_STATUS_COMMIT
}

# cfb_minimal_services 1|0: with 1, take Vast's UI/sync services out of supervisor before
# supervisord starts (their conf.d files are renamed *.cfb-off, so they never run at all) and
# return 0; with 0, put back any that an earlier boot took out and return 1. Vast's boot
# scripts are not edited. Kept: cron, cfb-service, and everything outside supervisor (SSH,
# PROVISIONING_SCRIPT, CONTAINER_ID / CONTAINER_API_KEY).
CFB_OPTIONAL_SERVICES="caddy instance_portal jupyter syncthing tensorboard tunnel_manager pyworker"
cfb_minimal_services() {
    local d=/etc/supervisor/conf.d s
    if [[ "$1" == 1 ]]; then
        for s in $CFB_OPTIONAL_SERVICES; do
            [[ -f "$d/$s.conf" ]] && mv -f "$d/$s.conf" "$d/$s.conf.cfb-off"
        done
        cfb_log "minimal services: not starting $CFB_OPTIONAL_SERVICES"
        return 0
    fi
    for s in $CFB_OPTIONAL_SERVICES; do
        [[ -f "$d/$s.conf.cfb-off" ]] && mv -f "$d/$s.conf.cfb-off" "$d/$s.conf"
    done
    return 1
}

cfb_log() { printf '[cfb %s] %s\n' "$(date -u +%H:%M:%S)" "$*" >&2; }

_cfb_json_str() {  # JSON-escape $1 (backslash, quote; every control character becomes a space)
    local s=${1//\\/\\\\}
    s=${s//\"/\\\"}
    s=${s//[[:cntrl:]]/ }
    printf '"%s"' "$s"
}

# cfb_status <state> [message]
#   state: starting|fetching|installing|installed|running|restarting|exited|failed
# Writes the status file atomically. Extra fields come from CFB_STATUS_* shell variables.
cfb_status() {
    local state=$1 msg=${2:-} tmp
    mkdir -p "$(dirname "$CFB_STATUS_FILE")"
    tmp="${CFB_STATUS_FILE}.tmp.$$"
    {
        printf '{"state":%s' "$(_cfb_json_str "$state")"
        printf ',"message":%s' "$(_cfb_json_str "$msg")"
        printf ',"time":%s' "$(_cfb_json_str "$(date -u +%Y-%m-%dT%H:%M:%SZ)")"
        printf ',"code_source":%s' "$(_cfb_json_str "${CFB_STATUS_SOURCE:-}")"
        printf ',"code_ref":%s' "$(_cfb_json_str "${CFB_STATUS_REF:-}")"
        printf ',"code_commit":%s' "$(_cfb_json_str "${CFB_STATUS_COMMIT:-}")"
        printf ',"service_port":%s' "$(_cfb_json_str "${SERVICE_PORT:-}")"
        printf ',"service_pid":%s' "$(_cfb_json_str "${CFB_STATUS_PID:-}")"
        printf ',"restarts":%s' "${CFB_STATUS_RESTARTS:-0}"
        printf ',"exit_code":%s' "$(_cfb_json_str "${CFB_STATUS_EXIT:-}")"
        printf ',"blender_version":%s}\n' "$(_cfb_json_str "${BLENDER_VERSION:-}")"
    } >"$tmp"
    mv -f "$tmp" "$CFB_STATUS_FILE"
}

cfb_status_state() {  # prints the current state, or nothing
    [[ -f "$CFB_STATUS_FILE" ]] || return 0
    sed -n 's/^{"state":"\([a-z]*\)".*/\1/p' "$CFB_STATUS_FILE"
}

cfb_fail() {  # cfb_fail <message> : status=failed, loud message, exit 1
    cfb_status failed "$1"
    printf '\n[cfb] FAILED: %s\n\n' "$1" >&2
    exit 1
}
