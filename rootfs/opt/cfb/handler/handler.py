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


def attempt_number(job, inp):
    """job["attempt"] (Pilot), else input.attempt; None when neither is a positive int. Report only."""
    for v in (job.get("attempt"), inp.get("attempt")):
        if isinstance(v, int) and not isinstance(v, bool) and v >= 1:
            return v
    return None


def download(url, dest, what):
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
                with open(dest, "wb") as fh:
                    for chunk in r.iter_content(CHUNK):
                        fh.write(chunk)
                        h.update(chunk)
                        n += len(chunk)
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


def render(job, blend, spec_path, out_dir, uploader):
    """Run cfb-render; each frame goes to the uploader as soon as Blender has written it."""
    cmd = [CFB_RENDER, "--blend", blend, "--spec", spec_path, "--output-dir", out_dir]
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, bufsize=1,
                            errors="replace", env=_child_env())
    tail, done = [], 0
    try:
        for line in proc.stdout:
            sys.stdout.write(line)
            tail = (tail + [line.rstrip()])[-30:]
            m = re.match(r"\[cfb-render\] frame (-?\d+) -> (.+)$", line.rstrip("\n"))
            if m:
                done += 1
                uploader.submit(m.group(2))
                _progress(job, {"phase": "render", "frame": int(m.group(1)), "frames_done": done})
            if uploader.failed():   # e.g. the credential expired: rendering on is wasted GPU time
                break
        rc = proc.wait() if not uploader.failed() else None
    finally:
        if proc.poll() is None:   # stopped early or this loop failed: Blender must not keep the GPU
            proc.kill()
            proc.wait()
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

    def __init__(self, client, bucket, key_prefix, out_dir, job=None):
        from boto3.s3.transfer import TransferConfig
        self.client, self.bucket, self.key_prefix, self.out_dir, self.job = client, bucket, key_prefix, out_dir, job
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
            _progress(self.job, {"phase": "upload", "file": rel, "files_done": n})

    def finish(self):
        """Upload whatever is left (videos, then render_result.json last); wait; return the files."""
        rest = []
        for root, _, names in os.walk(self.out_dir):
            rest += [os.path.join(root, n) for n in sorted(names)]
        rest.sort(key=lambda p: (os.path.basename(p) == "render_result.json", p))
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


def handler(job):
    t0 = time.perf_counter()
    secrets = Secrets()
    work = None
    timings = {}
    try:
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
        _progress(job, {"phase": "download"})
        t = time.perf_counter()
        blend_bytes, blend_sha = download(blend_url, blend_path, "blend")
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

        _progress(job, {"phase": "render"})
        uploader = Uploader(s3_client(out), out["bucket"], key_prefix, out_dir, job)
        t = time.perf_counter()
        try:
            result = render(job, blend_path, spec_path, out_dir, uploader)
            timings["render_s"] = round(time.perf_counter() - t, 3)
            _progress(job, {"phase": "upload"})
            t = time.perf_counter()
            files = uploader.finish()
            timings["upload_after_render_s"] = round(time.perf_counter() - t, 3)
        finally:
            uploader.close()
        timings["total_s"] = round(time.perf_counter() - t0, 3)
        for fr in result.get("frames", []):
            fr["path"] = os.path.relpath(fr["path"], out_dir)
        result.pop("blend", None)
        return {"status": "ok", "attempt": attempt, "prefix": key_prefix, "files": files,
                "blend": {"bytes": blend_bytes, "sha256": blend_sha, "blender": f"{have[0]}.{have[1]}"},
                "render": result, "timings": timings, "phase_seconds": dict(timings),
                "execution_ms": round(timings["total_s"] * 1000),
                "image": os.environ.get("IMAGE_TAG", ""), "blender": os.environ.get("BLENDER_VERSION", "")}
    except Refused as exc:
        msg = secrets.scrub(exc)
        print(f"[cfb-handler] REFUSED: {msg}", file=sys.stderr, flush=True)
        return {"status": "refused", "error": msg, "timings": timings}
    except Exception as exc:  # noqa: BLE001 - reported as an error result, never a traceback
        msg = secrets.scrub(f"{exc}" if isinstance(exc, Failed) else f"{type(exc).__name__}: {exc}")
        print(f"[cfb-handler] FAILED: {msg}", file=sys.stderr, flush=True)
        timings["total_s"] = round(time.perf_counter() - t0, 3)
        return {"status": "error", "error": msg, "timings": timings,
                "execution_ms": round(timings["total_s"] * 1000)}
    finally:
        if work:
            shutil.rmtree(work, ignore_errors=True)
