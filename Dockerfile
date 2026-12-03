# syntax=docker/dockerfile:1.7
# cf-blender render image: headless Blender (Cycles on OptiX/CUDA, EEVEE) for render jobs on Vast.
# Generic and public: no service code, no secrets. Two ways in (see README.md):
#   - VMW: Vast's boot runs PROVISIONING_SCRIPT, which delivers VMW's agent; the agent calls
#     handler(job) (/opt/cfb/handler/handler.py, importable as "handler" from /venv/main).
#   - by hand: docker run IMAGE --blend scene.blend --spec job.json (cfb-render).
#
# Layer order, heaviest and most stable first:
#   1. BASE_IMAGE           (Vast's CUDA mini base, pinned by date; often cached on Vast hosts)
#   2. apt runtime libs     (only those the base lacks: X11/GL/EGL libs Blender loads, ffmpeg)
#   3. Blender tarball      (~500 MB compressed, changes only when BLENDER_VERSION changes)
#   4. Python libs          (into the base's /venv/main, Python 3.11 on this base: the handler's)
#   5. cfb scripts, gpu.py, handler (tiny, change often, rebuild in seconds)
#   6. build identity ENV   (IMAGE_TAG, BUILD_COMMIT, BUILD_UTC: metadata only, no layer)
#
# Pin the base by its dated tag, never -auto: Vast rebuilds these every few weeks and a rebuild
# shares no layers with the previous one, so a moving tag would re-download the base everywhere.

ARG BASE_IMAGE=vastai/base-image:cuda-12.9-mini-py311-2026-11-20

# ---------------------------------------------------------------- blender download stage
FROM --platform=linux/amd64 ubuntu:24.04 AS blender
ARG BLENDER_VERSION=5.2.5
ARG BLENDER_SHA256=6a93f1316ea794dec3027129fbc05f48b368184be25a8f993dd0301a6020a204
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl xz-utils \
 && rm -rf /var/lib/apt/lists/*
RUN set -eu; \
    series="${BLENDER_VERSION%.*}"; \
    file="blender-${BLENDER_VERSION}-linux-x64.tar.xz"; \
    ok=0; \
    for base in https://download.blender.org/release https://mirrors.ocf.berkeley.edu/blender/release \
                https://mirror.clarkson.edu/blender/release https://ftp.nluug.nl/pub/graphics/blender/release; do \
        if curl -fsSL --proto '=https' --retry 3 --retry-all-errors --retry-delay 5 -o "/tmp/${file}" \
                "${base}/Blender${series}/${file}" \
           && echo "${BLENDER_SHA256}  /tmp/${file}" | sha256sum -c -; then \
            ok=1; echo "blender from ${base}"; break; \
        fi; \
        echo "download from ${base} failed; trying the next official mirror" >&2; rm -f "/tmp/${file}"; \
    done; \
    [ "$ok" = 1 ] || { echo "Blender download failed on every mirror" >&2; exit 1; }; \
    mkdir -p /opt/blender; \
    tar -xJf "/tmp/${file}" -C /opt/blender --strip-components=1; \
    rm "/tmp/${file}"

# ---------------------------------------------------------------- render image
FROM --platform=linux/amd64 ${BASE_IMAGE} AS render
ARG BLENDER_VERSION=5.2.5
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
ENV DEBIAN_FRONTEND=noninteractive

# 2. Runtime packages. Installs only the ones the base lacks (none of the tools on Vast's base).
#    Blender libs: the X11/GL/EGL client libs that "blender -b" and a background render load.
#    The list was checked on the pinned base: add a library only when a missing-.so error names it.
ARG APT_PACKAGES="ca-certificates curl jq xz-utils python3 python3-venv ffmpeg \
    libx11-6 libxi6 libxxf86vm1 libxfixes3 libxrender1 libxkbcommon0 libsm6 libgl1 libegl1 libvulkan1"
RUN missing=$(for p in ${APT_PACKAGES}; do dpkg -s "$p" >/dev/null 2>&1 || echo "$p"; done); \
    echo "apt: installing: ${missing:-nothing}"; \
    if [ -n "$missing" ]; then \
        apt-get update && apt-get install -y --no-install-recommends $missing \
        && rm -rf /var/lib/apt/lists/*; \
    fi

# 3. Blender (one layer, copied from the verified download stage).
COPY --from=blender /opt/blender /opt/blender
RUN ln -sf /opt/blender/blender /usr/local/bin/blender

# 4. Python venv for the handler (requests, boto3, zstandard, ...). Vast base images ship
#    /venv/main (3.11 on the pinned base: the Python VMW's agent runs; Blender carries its own
#    3.13). Other bases get one made.
ARG VENV_PYTHON=3.11
ENV CFB_VENV=/venv/main
COPY requirements-base.txt requirements-base.lock /opt/cfb/
RUN if [ ! -x "${CFB_VENV}/bin/python" ]; then python3 -m venv "${CFB_VENV}"; fi \
 && "${CFB_VENV}/bin/python" -c 'import sys; want = tuple(map(int, sys.argv[1].split("."))); assert sys.version_info[:2] == want, sys.version' "${VENV_PYTHON}" \
 && "${CFB_VENV}/bin/python" -m pip install --no-cache-dir --upgrade pip \
 && "${CFB_VENV}/bin/python" -m pip install --no-cache-dir -r /opt/cfb/requirements-base.txt -c /opt/cfb/requirements-base.lock

# NVIDIA: "graphics" is needed for OptiX (libnvoptix, librtcore) and for EEVEE's EGL/Vulkan driver.
ENV NVIDIA_VISIBLE_DEVICES=all \
    NVIDIA_DRIVER_CAPABILITIES=compute,utility,graphics \
    CFB_HOME=/opt/cfb \
    PATH=/opt/cfb/bin:/venv/main/bin:${PATH}

# 5. cfb scripts, /opt/blender-setup/gpu.py and the VMW handler (small; late so edits rebuild
#    fast). A .pth file makes "import handler" work in /venv/main and in Vast's provisioner venv:
#    Vast's boot runs PROVISIONING_SCRIPT (VMW's agent, "python3") with that venv first on PATH.
#    The handler then finds its libraries in /venv/main (same Python 3.11).
ARG PROVISIONER_VENV=/opt/instance-tools/provisioner/venv
COPY rootfs/ /
RUN chmod 0755 /opt/cfb/bin/* /opt/blender-setup/gpu.py \
 && for py in "${CFB_VENV}/bin/python" "${PROVISIONER_VENV}/bin/python"; do \
        [ -x "$py" ] || continue; \
        "$py" -c 'import site; open(site.getsitepackages()[0] + "/cfb-handler.pth", "w").write("/opt/cfb/handler\n")' \
        && "$py" -c 'import handler, requests, boto3, zstandard; assert callable(handler.handler)' || exit 1; \
    done

# 6. Build identity, last: changes every build, costs no layer.
ARG BLENDER_SHA256=6a93f1316ea794dec3027129fbc05f48b368184be25a8f993dd0301a6020a204
ARG IMAGE_TAG=dev
ARG BUILD_COMMIT=unknown
ARG BUILD_UTC=unknown
ENV BLENDER_VERSION=${BLENDER_VERSION} \
    BLENDER_SHA256=${BLENDER_SHA256} \
    IMAGE_TAG=${IMAGE_TAG} \
    BUILD_COMMIT=${BUILD_COMMIT} \
    BUILD_UTC=${BUILD_UTC}
LABEL org.opencontainers.image.title="cf-blender-render" \
      org.opencontainers.image.description="Headless Blender (Cycles OptiX/CUDA, EEVEE) render-job image for Vast: cfb-render and a VMW handler" \
      org.opencontainers.image.version="${IMAGE_TAG}" \
      org.opencontainers.image.revision="${BUILD_COMMIT}" \
      org.opencontainers.image.created="${BUILD_UTC}" \
      org.opencontainers.image.licenses="MIT"

ENTRYPOINT ["/opt/cfb/bin/cfb-entry"]
CMD []
