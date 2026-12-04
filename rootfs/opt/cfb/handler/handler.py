"""VMW handler of the cf-blender render image: handler(job) -> result.

VMW's agent (cf-vast plan 5) runs it in-process in /venv/main ("handler:handler"):
    job = {"id": <request id>, "input": {...}}
input (fields read by name; anything else is ignored):
    blend    signed GET (https) of the packed .blend
    walk     optional: signed GET of a walk JSON (render_job.py, "Walk")
    spec     the render spec: an object, or a signed GET of one (render_job.py)
    output   {"endpoint": "https://<account>.r2.cloudflarestorage.com", "bucket": "...",
              "prefix": "cf/.../<request id>/", "access_key_id": "...", "secret_access_key": "...",
              "session_token": "..."}
             CF's write-only credential (PutObject + the multipart actions), scoped to the prefix.
             Region is always "auto" (a "region" field is accepted and ignored). Its expiry is not
             sent: outputs are uploaded as soon as each is written, not all at the end.
job["attempt"] (top level, set by Pilot: 1, 2, ...; else input.attempt) goes into the report only.
Keys are deterministic: <prefix><output path>, e.g. <prefix>frames/f_0001.png, depending only on
the job, so a rerun of the same request writes the same keys (CF's recovery relies on it).
Steps: download the .blend (and walk, spec), refuse a .blend saved by another Blender major.minor,
run cfb-render, upload each frame as soon as it is written (videos and render_result.json at the
end; multipart above CFB_MULTIPART_THRESHOLD bytes, default 64 MiB), return the files with sizes
and sha256, the render result and the timings.
Result "status": ok | refused (the input is wrong; another host would refuse it too) | error
(an expired credential is error with "credential expired" in the message).

The input holds a credential and signed links: it is never logged, printed or saved, and every
error text is scrubbed of those values before it is returned or printed.
"""
import hashlib
import json
import mimetypes
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from concurrent.futures import ThreadPoolExecutor

# VMW's agent may run under another Python 3.11 than /venv/main (Vast's boot runs
# PROVISIONING_SCRIPT in its provisioner venv): the handler's libraries live in /venv/main.
_VENV_SITE = "/venv/main/lib/python{}.{}/site-packages".format(*sys.version_info[:2])
if os.path.isdir(_VENV_SITE) and _VENV_SITE not in sys.path:
    sys.path.insert(0, _VENV_SITE)   # first: the pinned versions, not the provisioner's own

CFB_RENDER = "/opt/cfb/bin/cfb-render"
MIB = 1024 * 1024
CHUNK = 4 * MIB


class Refused(Exception):
    """The input is wrong: final."""


class Failed(Exception):
    """Anything else: another attempt (another host) may succeed."""


class CredentialExpired(Failed):
    """The scoped storage credential ran out before the outputs were stored."""


class Secrets:
    """Values that must never leave this process in a message."""

    def __init__(self):
        self.values = []

    def add(self, value):
        if isinstance(value, str) and len(value) >= 6:
            self.values.append(value)
            if "?" in value:
                self.values.append(value.split("?", 1)[1])

    def scrub(self, text):
        text = str(text)
        for v in sorted(self.values, key=len, reverse=True):
            text = text.replace(v, "[redacted]")
        # any URL's query string (signatures) and user:pass@, whatever produced the text
        text = re.sub(r"(https?://)[^/\s@]*@", r"\1", text)
        return re.sub(r"(https?://[^\s?#\"']+)\?[^\s\"']*", r"\1?[redacted]", text)


def _env_int(name, default):
    try:
        return int(os.environ.get(name, default))
    except ValueError:
        return default


def _allow_http():
    return os.environ.get("CFB_HANDLER_ALLOW_HTTP") == "1"   # local tests only


def _check_url(url, what):
    if not isinstance(url, str) or not url:
        raise Refused(f"input.{what} must be a signed URL")
    if not (url.startswith("https://") or (_allow_http() and url.startswith("http://"))):
        raise Refused(f"input.{what} must be an https URL")


def _progress(job, data):
    try:
        import runpod.serverless as rs   # VMW's agent puts its own progress_update here
        fn = getattr(rs, "progress_update", None)
        if fn:
            fn(job, data)
    except Exception:  # noqa: BLE001 - progress is a report, never a reason to fail
        pass


def _mb(n):
    return f"{n / 1e6:.1f} MB" if n < 1e9 else f"{n / 1e9:.2f} GB"


def _left(s):
    s = max(0, int(round(s)))
    if s < 90:
        return f"about {s} s left"
    if s < 7200:
        return f"about {round(s / 60)} min left"
    return f"about {s // 3600} h {round((s % 3600) / 60)} min left"


class Progress:
    """Self-explaining progress for VMW (runpod.serverless.progress_update): every update has
    "phase" (download | render | upload | done), a one-line "message" and numbers. At most one
    update every THROTTLE_S seconds, plus one at every phase change and every finished frame.
    Holds no links, keys or paths: only output names and numbers."""
    THROTTLE_S = 10.0

    def __init__(self, job, clock=time.monotonic):
        self.job, self.clock = job, clock
        self.t0 = clock()
        self.phase, self.last = None, None
        self.lock = threading.Lock()
        # download
        self.dl_done = self.dl_total = 0
        self.dl_unknown = False
        # render
        self.r_start = None
        self.frames_total = None
        self.video = False
        self.frames_done = 0
        self.frame = None
        self.sample = self.samples = None
        self.durations, self.frame_t0 = [], None
        # upload (during and after the render)
        self.files_done = self.files_total = 0
        self.up_bytes = 0

    def _send(self, data, force):
        now = self.clock()
        data.setdefault("elapsed_s", round(now - self.t0))   # since the job started, in every phase
        with self.lock:
            changed = data["phase"] != self.phase
            if not (force or changed or self.last is None or now - self.last >= self.THROTTLE_S):
                return
            self.phase, self.last = data["phase"], now
        _progress(self.job, data)

    # download -------------------------------------------------------------
    def download_add(self, total):
        if total is None:
            self.dl_unknown = True
        else:
            self.dl_total += total

    def download_bytes(self, n, force=False):
        self.dl_done += n
        d = {"phase": "download", "bytes_done": self.dl_done}
        if self.dl_total and not self.dl_unknown:
            pct = min(100, int(self.dl_done * 100 / self.dl_total))
            d.update(bytes_total=self.dl_total, percent=pct,
                     message=f"Downloading the scene: {_mb(self.dl_done)} of {_mb(self.dl_total)} ({pct}%)")
        elif self.dl_done == 0:
            d.update(percent=0, message="Downloading the scene")
        else:
            d["message"] = f"Downloading the scene: {_mb(self.dl_done)}"   # size unknown: no percent
        self._send(d, force)

    # render ---------------------------------------------------------------
    def render_start(self):
        self.r_start = self.frame_t0 = self.clock()
        self.render_update(force=True)

    def plan(self, frames_total, samples, video=False):
        self.frames_total, self.samples, self.video = frames_total, samples, video

    def render_frame(self, frame):
        """Blender started rendering `frame` (a "Fra:" line)."""
        if frame != self.frame:
            self.frame, self.sample = frame, None

    def render_sample(self, sample, samples):
        self.sample, self.samples = sample, samples
        self.render_update()

    def frame_finished(self, frame):
        now = self.clock()
        self.durations.append(now - self.frame_t0)
        self.frame_t0 = now
        self.frames_done += 1
        self.frame, self.sample = frame, None
        self.render_update(force=True)

    def render_update(self, force=False):
        now = self.clock()
        total, done = self.frames_total, self.frames_done
        frac = (self.sample / self.samples) if (self.sample and self.samples) else 0.0
        current = min(done + 1, total) if total else done + 1
        d = {"phase": "render", "frame": self.frame, "frames_done": done, "frames_total": total,
             "files_stored": self.files_done}
        if self.sample is not None:
            d.update(sample=self.sample, samples=self.samples)
        parts = [f"Rendering frame {current} of {total}" if total else f"Rendering frame {current}"]
        if total:
            pct = min(100, int((done + frac) * 100 / total))
            d["percent"] = pct
            parts[0] += f" ({pct}%)"
        if self.durations:
            spf = sum(self.durations) / len(self.durations)
            d["s_per_frame"] = round(spf, 1)
            parts.append(f"{spf:.0f} s per frame")
            if total:
                eta = max(0.0, (total - done - frac) * spf)
                d["eta_s"] = round(eta)
                parts.append(_left(eta))
        elif self.sample is not None and self.samples:
            parts.append(f"sample {self.sample} of {self.samples}")
        if done >= (total or 1) and done:
            parts = [f"Rendered {done} frame{'s' if done != 1 else ''}, finishing"]
        d["message"] = ", ".join(parts)
        self._send(d, force)

    # encode ---------------------------------------------------------------
    def encode_start(self, frames):
        self._send({"phase": "encode", "frames": frames, "files_stored": self.files_done,
                    "message": f"Encoding the video from {frames} frames"}, True)

    # upload ---------------------------------------------------------------
    def file_stored(self, size):
        with self.lock:
            self.files_done += 1
            self.up_bytes += size

    def upload_update(self, files_total, force=False):
        self.files_total = files_total
        d = {"phase": "upload", "files_done": self.files_done, "files_total": files_total,
             "bytes_done": self.up_bytes, "percent": min(100, int(self.files_done * 100 / files_total)) if files_total else 100,
             "message": f"Storing the results: {self.files_done} of {files_total} files ({_mb(self.up_bytes)})"}
        self._send(d, force)

    def done(self, files, frames):
        n = sum(f["bytes"] for f in files)
        vids = [f for f in files if "video_seconds" in f]
        extra = "".join(f", a {v['video_seconds']:g} s video" for v in vids)
        self._send({"phase": "done", "percent": 100, "files_done": len(files), "files_total": len(files), "bytes_done": n,
                    "frames_done": frames,
                    "message": f"Done: {frames} frame{'s' if frames != 1 else ''} rendered{extra}, {len(files)} files stored ({_mb(n)})"},
                   True)


def attempt_number(job, inp):
    """job["attempt"] (Pilot), else input.attempt; None when neither is a positive int. Report only."""
    for v in (job.get("attempt"), inp.get("attempt")):
        if isinstance(v, int) and not isinstance(v, bool) and v >= 1:
            return v
    return None


def download(url, dest, what, progress=None):
    """Stream `url` to `dest`; returns (bytes, sha256). A missing, expired or wrong link (400, 401,
    403, 404, 410): refused. Anything else (network, 408, 429, 5xx): retried, then failed."""
    import requests
    last = None
    for i in range(3):
        try:
            with requests.get(url, stream=True, timeout=(30, 300)) as r:
                if r.status_code in (400, 401, 403, 404, 410):
                    raise Refused(f"input.{what}: HTTP {r.status_code} (expired or wrong link?)")
                if r.status_code != 200:
                    raise Failed(f"input.{what}: HTTP {r.status_code}")
                h, n = hashlib.sha256(), 0
                if progress is not None:
                    cl = r.headers.get("Content-Length")
                    progress.download_add(int(cl) if cl and cl.isdigit() else None)
                with open(dest, "wb") as fh:
                    for chunk in r.iter_content(CHUNK):
                        fh.write(chunk)
                        h.update(chunk)
                        n += len(chunk)
                        if progress is not None:
                            progress.download_bytes(len(chunk))
                return n, h.hexdigest()
        except Refused:
            raise
        except Exception as exc:  # noqa: BLE001 - retried, then reported (scrubbed by the caller)
            last = exc
            time.sleep(2 * (i + 1))
    raise Failed(f"input.{what}: download failed: {type(last).__name__}: {last}")


_HEADER = re.compile(rb"BLENDER(?:[_-][vV](\d)(\d\d)|\d\d-\d\d[vV](\d\d)(\d\d))")


def blend_version(path):
    """(major, minor) from the .blend header; zstd- and gzip-compressed files too."""
    with open(path, "rb") as fh:
        head = fh.read(32)
        try:
            if head[:4] == b"\x28\xb5\x2f\xfd":
                import zstandard
                fh.seek(0)
                head = zstandard.ZstdDecompressor().stream_reader(fh).read(32)
            elif head[:2] == b"\x1f\x8b":
                import gzip
                fh.seek(0)
                head = gzip.GzipFile(fileobj=fh).read(32)
        except (ImportError, MemoryError):
            raise
        except Exception:  # noqa: BLE001 - zstd/gzip errors: a damaged file, final
            raise Refused("input.blend is compressed but cannot be read") from None
    m = _HEADER.match(head)
    if not m:
        raise Refused("input.blend is not a .blend file")
    if m.group(1):
        return int(m.group(1)), int(m.group(2))
    return int(m.group(3)), int(m.group(4))


def wanted_version():
    parts = os.environ.get("BLENDER_VERSION", "").split(".")
    if len(parts) < 2:
        raise Failed("BLENDER_VERSION is not set in the image")
    return int(parts[0]), int(parts[1])


def _child_env():
    """The render process gets no token, key or secret from this environment."""
    return {k: v for k, v in os.environ.items()
            if not re.search(r"TOKEN|KEY|SECRET|PASSWORD|CREDENTIAL", k, re.I)}


_PLAN = re.compile(r"\[cfb-render\] plan (\{.*\})\s*$")
_ENCODE = re.compile(r"\[cfb-render\] encode (\d+) frames")
_VIDEO = re.compile(r"\[cfb-render\] video -> (.+)$")
_SAMPLE = re.compile(r"\[cfb-render\] sample (-?\d+) (\d+)/(\d+)\s*$")   # render_job.watch_samples


def plan_is_video(progress):
    return progress.video


def render(job, blend, spec_path, out_dir, uploader, progress):
    """Run cfb-render; each frame goes to the uploader as soon as Blender has written it."""
    cmd = [CFB_RENDER, "--blend", blend, "--spec", spec_path, "--output-dir", out_dir]
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, bufsize=1,
                            errors="replace", env=_child_env(), start_new_session=True)
    _STATE["pgid"] = proc.pid   # its own process group: Blender and its ffmpeg end together
    tail, done = [], 0
    try:
        for line in proc.stdout:
            sys.stdout.write(line)
            tail = (tail + [line.rstrip()])[-30:]
            m = re.match(r"\[cfb-render\] frame (-?\d+) -> (.+)$", line.rstrip("\n"))
            if m:
                done += 1
                uploader.submit(m.group(2))
                progress.frame_finished(int(m.group(1)))
            elif (p := _PLAN.match(line)):
                try:
                    plan = json.loads(p.group(1))
                    progress.plan(plan.get("frames_total"), plan.get("samples"), bool(plan.get("video")))
                except ValueError:
                    pass
            elif (e := _ENCODE.match(line)):
                progress.encode_start(int(e.group(1)))
            elif (v := _VIDEO.match(line.rstrip("\n"))):
                uploader.submit(v.group(1))   # after the frames, before render_result.json
            elif (s := _SAMPLE.match(line)):
                fra = int(s.group(1))
                if progress.frame is not None and fra != progress.frame and plan_is_video(progress):
                    progress.frame_finished(progress.frame)   # a video: a frame ends when the next starts
                progress.render_frame(fra)
                progress.render_sample(int(s.group(2)), int(s.group(3)))
            if uploader.failed():   # e.g. the credential expired: rendering on is wasted GPU time
                break
        rc = proc.wait() if not uploader.failed() else None
    finally:
        # stopped early, failed or done: Blender and anything it started (an ffmpeg encode) end here
        if not _kill_group(proc.pid):
            _STATE["reuse_bad"] = _STATE["stuck"] = "a render process could not be killed"
        else:
            _STATE["pgid"] = None
        if proc.poll() is None:
            proc.wait(timeout=5)
    uploader.raise_failure()
    reason = next((ln.split(": ", 1)[1] for ln in reversed(tail)
                   if ln.startswith(("[cfb-render] REFUSED:", "[cfb-render] FAILED:"))), None)
    if rc == 3:
        raise Refused(reason or "cfb-render refused the job")
    try:
        with open(os.path.join(out_dir, "render_result.json"), encoding="utf-8") as fh:
            result = json.load(fh)
    except (OSError, ValueError):
        result = None
    if rc != 0 or result is None:
        text = (reason or "") + " " + " ".join(tail)
        if rc is not None and rc < 0:
            _STATE["reuse_bad"] = f"Blender was killed by signal {-rc} (out of memory?)"
        elif (g := _GPU_BAD.search(text)):
            _STATE["reuse_bad"] = f"GPU problem: {g.group(0)}"
        raise Failed(reason or f"cfb-render exited with code {rc}: " + " | ".join(tail[-5:]))
    return result


def s3_client(out):
    import boto3
    from botocore.config import Config
    endpoint = out["endpoint"]
    return boto3.client(
        "s3", endpoint_url=endpoint, region_name="auto",
        aws_access_key_id=out["access_key_id"], aws_secret_access_key=out["secret_access_key"],
        aws_session_token=out.get("session_token") or None,
        config=Config(signature_version="s3v4", retries={"max_attempts": 5, "mode": "standard"},
                      request_checksum_calculation="when_required", response_checksum_validation="when_required",
                      s3={"addressing_style": "path"}))


def _sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(CHUNK), b""):
            h.update(chunk)
    return h.hexdigest()


_EXPIRED = re.compile(r"expired|ExpiredToken|TokenRefreshRequired|RequestExpired", re.I)


def _upload_error(rel, exc):
    code = getattr(exc, "response", {}).get("Error", {}).get("Code", "") if hasattr(exc, "response") else ""
    text = f"{code} {exc}"
    if _EXPIRED.search(text):
        return CredentialExpired(f"credential expired while storing {rel} ({code or type(exc).__name__})")
    return Failed(f"upload of {rel} failed: {type(exc).__name__}: {exc}")


class Uploader:
    """Uploads files under out_dir to <key_prefix><relative path>, in the background, one at a time
    (multipart inside a file). The first failure stops further uploads."""

    def __init__(self, client, bucket, key_prefix, out_dir, job=None, progress=None):
        from boto3.s3.transfer import TransferConfig
        self.client, self.bucket, self.key_prefix, self.out_dir, self.job = client, bucket, key_prefix, out_dir, job
        self.progress = progress or Progress(job)
        self.in_upload_phase = False
        self.threshold = max(_env_int("CFB_MULTIPART_THRESHOLD", 64 * MIB), 5 * MIB)
        part = max(_env_int("CFB_MULTIPART_PART", 64 * MIB), 5 * MIB)
        self.tc = TransferConfig(multipart_threshold=self.threshold, multipart_chunksize=part, max_concurrency=4)
        self.pool = ThreadPoolExecutor(max_workers=1)
        self.lock = threading.Lock()
        self.files, self.submitted, self.error = {}, set(), None

    def failed(self):
        return self.error is not None

    def raise_failure(self):
        if self.error is not None:
            raise self.error

    def submit(self, path):
        path = os.path.realpath(path)
        if not path.startswith(os.path.realpath(self.out_dir) + os.sep) or path in self.submitted:
            return
        self.submitted.add(path)
        self.pool.submit(self._upload, path)

    def _upload(self, path):
        if self.error is not None:
            return
        rel = os.path.relpath(path, os.path.realpath(self.out_dir)).replace(os.sep, "/")
        key = self.key_prefix + rel
        try:
            size = os.path.getsize(path)
            ctype = mimetypes.guess_type(path)[0] or "application/octet-stream"
            self.client.upload_file(path, self.bucket, key, ExtraArgs={"ContentType": ctype}, Config=self.tc)
        except Exception as exc:  # noqa: BLE001 - scrubbed by the caller
            with self.lock:
                self.error = self.error or _upload_error(rel, exc)
            return
        with self.lock:
            self.files[rel] = {"name": rel, "key": key, "bytes": size, "sha256": _sha256(path),
                               "multipart": size >= self.threshold, "content_type": ctype}
            n = len(self.files)
        if self.job is not None:
            self.progress.file_stored(size)
            if self.in_upload_phase:
                self.progress.upload_update(len(self.submitted))

    def finish(self):
        """Upload whatever is left (videos, then render_result.json last); wait; return the files."""
        rest = []
        for root, _, names in os.walk(self.out_dir):
            rest += [os.path.join(root, n) for n in sorted(names)]
        rest.sort(key=lambda p: (os.path.basename(p) == "render_result.json", p))
        self.in_upload_phase = True
        pending = {os.path.realpath(p) for p in rest} | self.submitted
        self.progress.upload_update(len(pending), force=True)
        for p in rest:
            if os.path.basename(p) == "render_result.json":
                self.pool.shutdown(wait=True)          # the result file lands after every output
                self.pool = ThreadPoolExecutor(max_workers=1)
            self.submit(p)
        self.pool.shutdown(wait=True)
        self.raise_failure()
        return sorted(self.files.values(), key=lambda f: f["name"])

    def close(self):
        self.pool.shutdown(wait=True, cancel_futures=True)


def upload_dir(client, bucket, key_prefix, out_dir, job=None):
    """Every file under out_dir to <key_prefix><relative path>, render_result.json last."""
    return Uploader(client, bucket, key_prefix, out_dir, job).finish()


def _copy_output(out):
    """The output fields, by name, type-checked. Raises Refused. A "region" is ignored (always "auto")."""
    if not isinstance(out, dict):
        raise Refused("input.output must be an object")
    o = {}
    for k in ("endpoint", "bucket", "prefix", "access_key_id", "secret_access_key", "session_token"):
        v = out.get(k)
        if not isinstance(v, str) or not v:
            raise Refused(f"input.output.{k} is missing")
        o[k] = v
    if not (o["endpoint"].startswith("https://") or (_allow_http() and o["endpoint"].startswith("http://"))):
        raise Refused("input.output.endpoint must be an https URL")
    prefix = o["prefix"].strip("/")
    if not prefix or ".." in prefix.split("/"):
        raise Refused("input.output.prefix is empty or has '..'")
    o["prefix"] = prefix + "/"
    return o


def _stored(uploader):
    """What a failed job had already stored under its prefix (listed, so nothing is unaccounted for)."""
    if uploader is None:
        return []
    with uploader.lock:
        return sorted(uploader.files.values(), key=lambda f: f["name"])


# One process may run many jobs (Pilot reuses a machine for the next job of the same image).
# Nothing of a job outlives its call: each call starts with reset() and owns its work dir,
# Blender process group, storage client, progress and secrets.
_STATE = {"pgid": None, "jobs": 0, "stuck": None, "reuse_bad": None}
_WORK_PREFIXES = ("cfb-job-", "cfb-encode-")


def _kill_group(pgid, wait_s=5.0):
    """SIGKILL a process group and wait until it is gone. Returns True when nothing is left."""
    import signal
    try:
        os.killpg(pgid, signal.SIGKILL)
    except ProcessLookupError:
        return True
    except OSError:
        pass
    end = time.monotonic() + wait_s
    while time.monotonic() < end:
        if not _group_alive(pgid):
            return True
        time.sleep(0.05)
    return False


def _group_alive(pgid):
    """Any process of this group still running? Zombies (dead, waiting to be reaped) do not count."""
    try:
        pids = [p for p in os.listdir("/proc") if p.isdigit()]
    except OSError:   # no /proc: ask the kernel (counts zombies too)
        try:
            os.killpg(pgid, 0)
            return True
        except OSError:
            return False
    for p in pids:
        try:
            with open(f"/proc/{p}/stat", "rb") as fh:
                rest = fh.read().rsplit(b")", 1)[1].split()   # after "pid (comm)": state ppid pgrp ...
        except (OSError, IndexError):
            continue
        if len(rest) > 2 and int(rest[2]) == pgid and rest[0] != b"Z":
            return True
    return False


# what makes a machine unfit for another job (Pilot then destroys it instead of reusing it)
_GPU_BAD = re.compile(r"out of memory|CUDA error|OptiX error|illegal (memory )?address|cudaError|device (is )?lost"
                      r"|no OptiX or CUDA device found|\bXid\b|\bECC\b", re.I)


def reset():
    """Before every job: stop anything an earlier job left running and remove its work files.
    Returns {"ms", "killed", "removed"}."""
    t = time.perf_counter()
    killed = 0
    if _STATE["pgid"]:
        if not _kill_group(_STATE["pgid"]):
            _STATE["stuck"] = "a render process of an earlier job could not be killed"
        _STATE["pgid"], killed = None, 1
    removed = 0
    for root in {tempfile.gettempdir(), os.environ.get("CFB_WORK_DIR") or tempfile.gettempdir()}:
        try:
            names = os.listdir(root)
        except OSError:
            continue
        for n in names:
            if n.startswith(_WORK_PREFIXES):
                shutil.rmtree(os.path.join(root, n), ignore_errors=True)
                removed += 1
    return {"ms": round((time.perf_counter() - t) * 1000, 1), "killed": killed, "removed": removed}


def handler(job):
    t0 = time.perf_counter()
    rs = reset()
    _STATE["jobs"] += 1
    _STATE["reuse_bad"] = None
    secrets = Secrets()
    work = uploader = None
    timings = {}

    def common(status, output, files):
        """The fields every result has (Pilot's handler contract v1)."""
        bad = _STATE["reuse_bad"] or _STATE["stuck"]
        return {"status": status, "output": output, "files": files, "job_index": _STATE["jobs"],
                "reset_ms": rs["ms"], "reset": rs, "reuse": {"ok": True} if not bad else {"ok": False, "reason": bad}}

    try:
        if _STATE["stuck"]:
            raise Failed(f"not started: {_STATE['stuck']}")
        if not isinstance(job, dict) or not isinstance(job.get("input"), dict):
            raise Refused("job.input must be an object")
        inp = job["input"]
        blend_url, walk_url, spec_in = inp.get("blend"), inp.get("walk"), inp.get("spec")
        for v in (blend_url, walk_url, spec_in if isinstance(spec_in, str) else None):
            secrets.add(v)
        raw_out = inp.get("output")
        if isinstance(raw_out, dict):
            for k in ("access_key_id", "secret_access_key", "session_token"):
                secrets.add(raw_out.get(k))
        out = _copy_output(raw_out)
        _check_url(blend_url, "blend")
        if walk_url is not None:
            _check_url(walk_url, "walk")
        if isinstance(spec_in, str):
            _check_url(spec_in, "spec")
        elif not isinstance(spec_in, dict):
            raise Refused("input.spec must be an object or a signed URL")
        attempt = attempt_number(job, inp)
        key_prefix = out["prefix"]   # deterministic keys: no per-attempt folder

        work = tempfile.mkdtemp(prefix="cfb-job-", dir=os.environ.get("CFB_WORK_DIR") or None)
        blend_path, out_dir = os.path.join(work, "scene.blend"), os.path.join(work, "out")
        progress = Progress(job)
        progress.download_bytes(0, force=True)
        t = time.perf_counter()
        blend_bytes, blend_sha = download(blend_url, blend_path, "blend", progress)
        if isinstance(spec_in, str):
            download(spec_in, os.path.join(work, "spec.json"), "spec")
            try:
                with open(os.path.join(work, "spec.json"), encoding="utf-8") as fh:
                    spec = json.load(fh)
            except ValueError:
                raise Refused("input.spec is not JSON") from None
            if not isinstance(spec, dict):
                raise Refused("input.spec must be a JSON object")
        else:
            spec = dict(spec_in)
        if walk_url is not None:
            download(walk_url, os.path.join(work, "walk.json"), "walk")
            spec["walk"] = "walk.json"
        elif isinstance(spec.get("walk"), str):
            raise Refused("spec.walk: give the walk inline or as input.walk, not as a path")
        timings["download_s"] = round(time.perf_counter() - t, 3)

        want = wanted_version()
        have = blend_version(blend_path)
        if have != want:
            raise Refused(f"the .blend was saved by Blender {have[0]}.{have[1]}; this image runs {want[0]}.{want[1]}")
        spec["blender_version"] = f"{want[0]}.{want[1]}"
        spec_path = os.path.join(work, "job.json")
        with open(spec_path, "w", encoding="utf-8") as fh:
            json.dump(spec, fh)

        uploader = Uploader(s3_client(out), out["bucket"], key_prefix, out_dir, job, progress)
        progress.render_start()
        t = time.perf_counter()
        result = render(job, blend_path, spec_path, out_dir, uploader, progress)
        timings["render_s"] = round(time.perf_counter() - t, 3)
        t = time.perf_counter()
        files = uploader.finish()
        timings["upload_after_render_s"] = round(time.perf_counter() - t, 3)
        timings["total_s"] = round(time.perf_counter() - t0, 3)
        for fr in result.get("frames", []):
            fr["path"] = os.path.relpath(fr["path"], out_dir)
        if isinstance(result.get("video"), dict):
            vid = result["video"]
            vid["path"] = os.path.relpath(vid["path"], out_dir)
            for f in files:
                if f["name"] == vid["path"]:
                    f.update(video_seconds=vid["seconds"], video_frames=vid["frames"], video_fps=vid["fps"])
        result.pop("blend", None)
        progress.done(files, progress.frames_total or progress.frames_done)
        return {**common("ok", result, files), "attempt": attempt, "prefix": key_prefix,
                "blend": {"bytes": blend_bytes, "sha256": blend_sha, "blender": f"{have[0]}.{have[1]}"},
                "render": result, "timings": timings, "phase_seconds": dict(timings),
                "execution_ms": round(timings["total_s"] * 1000),
                "image": os.environ.get("IMAGE_TAG", ""), "blender": os.environ.get("BLENDER_VERSION", "")}
    except Refused as exc:
        msg = secrets.scrub(exc)
        print(f"[cfb-handler] REFUSED: {msg}", file=sys.stderr, flush=True)
        return {**common("refused", {}, _stored(uploader)), "error": msg, "timings": timings}
    except Exception as exc:  # noqa: BLE001 - reported as an error result, never a traceback
        msg = secrets.scrub(f"{exc}" if isinstance(exc, Failed) else f"{type(exc).__name__}: {exc}")
        if not isinstance(exc, Failed):   # a bug or an unexpected state: do not trust this process again
            _STATE["reuse_bad"] = _STATE["reuse_bad"] or f"internal error ({type(exc).__name__})"
        print(f"[cfb-handler] FAILED: {msg}", file=sys.stderr, flush=True)
        timings["total_s"] = round(time.perf_counter() - t0, 3)
        return {**common("error", {}, _stored(uploader)), "error": msg, "timings": timings,
                "execution_ms": round(timings["total_s"] * 1000)}
    finally:
        if uploader is not None:
            uploader.close()
        if work:
            shutil.rmtree(work, ignore_errors=True)
