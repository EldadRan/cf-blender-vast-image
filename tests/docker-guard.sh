#!/usr/bin/env bash
# tests/docker-guard.sh: sourced by the local test scripts before they touch Docker.
# Refuses to run when Docker's disk file is not where it should be, or space is short, so a test
# run can never fill the system drive again.
#   CFB_DOCKER_DISK      path of Docker Desktop's Docker.raw (or put it in tests/.docker-disk,
#                        which git ignores: the path is machine-specific and stays out of the repo)
#   CFB_MIN_FREE_SYS_GB  free space the system drive keeps (default 20)
#   CFB_MIN_FREE_DOCKER_GB free space needed on the drive holding Docker's disk (default 40)
# On CI (CI=true) there is no Docker Desktop: only the free-space check of / applies.
docker_guard() {
    local disk=${CFB_DOCKER_DISK:-}
    [[ -n "$disk" || ! -f tests/.docker-disk ]] || disk=$(head -1 tests/.docker-disk)
    local min_sys=${CFB_MIN_FREE_SYS_GB:-20} min_docker=${CFB_MIN_FREE_DOCKER_GB:-40} free
    docker info >/dev/null 2>&1 || { echo "docker-guard: Docker is not running" >&2; return 1; }
    if [[ "${CI:-}" != true ]]; then
        [[ -n "$disk" ]] || { echo "docker-guard: set CFB_DOCKER_DISK or write the path of Docker.raw to tests/.docker-disk" >&2; return 1; }
        [[ -f "$disk" ]] || { echo "docker-guard: Docker's disk file is not at $disk (Docker Desktop > Settings > Resources > Advanced > Disk image location)" >&2; return 1; }
        local old="$HOME/Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw"
        [[ ! -f "$old" ]] || { echo "docker-guard: a Docker disk file is still on the system drive: $old" >&2; return 1; }
        free=$(df -Pk "$(dirname "$disk")" | awk 'NR==2 {print int($4/1048576)}')
        (( free >= min_docker )) || { echo "docker-guard: only ${free} GB free next to Docker's disk (need $min_docker)" >&2; return 1; }
    fi
    free=$(df -Pk / | awk 'NR==2 {print int($4/1048576)}')
    (( free >= min_sys )) || { echo "docker-guard: only ${free} GB free on the system drive (keep $min_sys)" >&2; return 1; }
    return 0
}
