#!/bin/bash
# Shared helpers for the cfb-* scripts. Sourced, never executed.

CFB_VENV="${CFB_VENV:-/venv/main}"

cfb_log() { printf '[cfb %s] %s\n' "$(date -u +%H:%M:%S)" "$*" >&2; }

# cfb_minimal_services 1|0: with 1, take Vast's UI/sync services out of supervisor before
# supervisord starts (their conf.d files are renamed *.cfb-off, so they never run at all) and
# return 0; with 0, put back any that an earlier boot took out and return 1. Vast's boot
# scripts are not edited. Kept: cron, and everything outside supervisor (SSH,
# PROVISIONING_SCRIPT, which delivers VMW's agent; CONTAINER_ID / CONTAINER_API_KEY).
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
