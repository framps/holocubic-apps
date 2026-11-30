#!/usr/bin/env bash
# Deploy app packages to a HoloCubic over Wi-Fi using the firmware file API
# (/api/system/fs/*, see README.md "Firmware File API").
#
# Usage:
#   tools/deploy_apps.sh <device-ip> <app> [<app> ...]      deploy given apps
#   tools/deploy_apps.sh <device-ip> --changed <git-rev>     deploy apps changed since <git-rev>
#   DRY_RUN=1 tools/deploy_apps.sh ...                       only print what would be uploaded
#   FORCE=1 tools/deploy_apps.sh ...                         upload unchanged files as well
#
# A file is skipped if its checksum equals the one this script last uploaded to that device AND
# the size on the device matches (checksums: ~/.cache/holocubic-deploy/<device-ip>.json).
# Use FORCE=1 after changing files on the cube by other means or if the IP now belongs to another cube.
# Failed uploads are retried; every upload is verified by its size on the device.
#
# <app> is a repo directory (e.g. weather). Its package/ folder (or the folder itself if it
# has no package/) is copied to /sd/apps/<name>. <name> is the directory name, except for the
# apps in SD_NAMES below (BTC -> btc, BTC-Rotating -> btcrotating). Use repo-dir:sd-name to
# override it.
set -euo pipefail

host=${1:?usage: $0 <device-ip> <app>... | --changed <git-rev>}
shift
cd "$(git -C "$(dirname "$0")" rev-parse --show-toplevel)"

apps=()
if [[ ${1:-} == --changed ]]; then
  rev=${2:?--changed needs a git revision}
  while read -r d; do
    [[ -f $d/package/app.info || -f $d/app.info ]] && apps+=("$d")
  done < <(git diff --name-only "$rev" HEAD | cut -d/ -f1 | sort -u)
else
  apps=("$@")
fi
(( ${#apps[@]} )) || { echo "nothing to deploy"; exit 0; }

exec python3 -I - "$host" "${apps[@]}" <<'PY'
import hashlib, http.client, json, os, sys, time
from pathlib import Path
from urllib.parse import quote

HOST, SPECS = sys.argv[1], sys.argv[2:]
DRY, FORCE = bool(os.environ.get("DRY_RUN")), bool(os.environ.get("FORCE"))
TRIES, TIMEOUT = 4, 30
# Repo directories whose folder on the device has a different name.
SD_NAMES = {"BTC": "btc", "BTC-Rotating": "btcrotating"}
NET_ERRORS = (OSError, http.client.HTTPException)
CACHE = Path(os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache") / "holocubic-deploy" / (
    HOST.replace(":", "_").replace("/", "_") + ".json")


class ApiError(Exception):
    def __init__(self, status, text):
        super().__init__(f"HTTP {status} {text}")
        self.status = status


def api_once(method, endpoint, path, body=None):
    conn = http.client.HTTPConnection(HOST, timeout=TIMEOUT)
    try:
        headers = {"Content-Type": "application/octet-stream"} if body is not None else {}
        conn.request(method, f"/api/system/fs/{endpoint}?path={quote(path, safe='/')}", body, headers)
        resp = conn.getresponse()
        data = resp.read()
    finally:
        conn.close()
    text = data.decode("utf-8", "replace")
    if resp.status >= 400:
        raise ApiError(resp.status, text[:100])
    try:
        doc = json.loads(text)
    except ValueError:
        raise ApiError(resp.status, "invalid JSON: " + text[:100])
    if not isinstance(doc, dict) or doc.get("ok") is False:
        raise ApiError(resp.status, text[:100])
    return doc


def retry(action):
    """Run action, retrying network errors, server errors and size mismatches (not HTTP 4xx)."""
    for attempt in range(1, TRIES + 1):
        try:
            return action()
        except NET_ERRORS + (ApiError,) as e:
            if attempt == TRIES or isinstance(e, ApiError) and 400 <= e.status < 500:
                raise
            print(f"retry {attempt} ({e}) ", end="", flush=True)
            time.sleep(2 * attempt)


def api(*args):
    return retry(lambda: api_once(*args))


def list_sizes(path):
    """{file name: size} of a device directory, or None if it does not exist."""
    try:
        doc = api("GET", "list", path)
    except ApiError as e:
        if e.status == 404:
            return None
        raise
    return {e["name"]: e.get("size") for e in doc.get("entries", []) if not e.get("is_dir")}


def put(path, data):
    def once():
        doc = api_once("PUT", "upload", path, data)
        entry = doc.get("entry")
        if not isinstance(entry, dict) or "size" not in entry:
            entry = api_once("GET", "stat", path).get("entry") or {}
        if entry.get("size") != len(data):
            raise OSError(f"size on device {entry.get('size')}, expected {len(data)}")
    retry(once)


def load_cache():
    try:
        doc = json.loads(CACHE.read_text())
        return doc if isinstance(doc, dict) else {}
    except (OSError, ValueError):
        return {}


def save_cache(cache):
    CACHE.parent.mkdir(parents=True, exist_ok=True)
    tmp = CACHE.with_suffix(".tmp")
    tmp.write_text(json.dumps(cache, indent=0, sort_keys=True))
    tmp.replace(CACHE)


def main():
    cache, failed, missing, uploaded, skipped = load_cache(), [], [], 0, 0
    for spec in SPECS:
        directory, _, name = spec.partition(":")
        directory = directory.rstrip("/")
        src = Path(directory)
        name = name or SD_NAMES.get(src.name, src.name)
        if (src / "package").is_dir():
            src = src / "package"
        if not (src / "app.info").is_file():
            print(f"skip {directory}: no app.info")
            missing.append(directory)
            continue
        dst = f"/sd/apps/{name}"
        version = next((l for l in (src / "app.info").read_text("utf-8").splitlines()
                        if l.startswith("version")), "")
        files = sorted(f for f in src.rglob("*") if f.is_file())
        print(f"== {directory} -> {dst} ({version}), {len(files)} files")
        remote = {}
        dirs = [src] + sorted(d for d in src.rglob("*") if d.is_dir())
        for d in dirs:
            path = dst if d == src else f"{dst}/{d.relative_to(src).as_posix()}"
            sizes = list_sizes(path)
            if sizes is None and not DRY:
                api("POST", "mkdir", path)
            remote[d] = sizes or {}
        app_skipped = 0
        for n, f in enumerate(files, 1):
            rel = f.relative_to(src).as_posix()
            path, data = f"{dst}/{rel}", f.read_bytes()
            digest = hashlib.sha256(data).hexdigest()
            if not FORCE and cache.get(path) == digest and remote[f.parent].get(f.name) == len(data):
                app_skipped += 1
                continue
            print(f"   [{n}/{len(files)}] {rel:<45} ", end="", flush=True)
            if DRY:
                print("would upload")
                continue
            if cache.pop(path, None) is not None:
                save_cache(cache)  # unknown content on the device until verified
            try:
                put(path, data)
            except NET_ERRORS + (ApiError,) as e:
                print(f"FAILED: {e}")
                failed.append(path)
                continue
            print("ok", flush=True)
            uploaded += 1
            cache[path] = digest
            save_cache(cache)
        if app_skipped:
            print(f"   {app_skipped} unchanged, skipped")
        skipped += app_skipped
    if DRY:
        print("Dry run, nothing uploaded.")
    else:
        print(f"{uploaded} uploaded, {skipped} unchanged, {len(failed)} failed.")
    if failed:
        print("INCOMPLETE - run the same command again. Failed:")
        print("\n".join("   " + p for p in failed))
        return 1
    if uploaded:
        print("Rescan apps in Launcher (or restart the cube) to pick up changes.")
    return 1 if missing else 0


try:
    sys.exit(main())
except NET_ERRORS + (ApiError,) as e:
    sys.exit(f"\nERROR talking to {HOST}: {e}")
except KeyboardInterrupt:
    sys.exit("\nInterrupted - run the same command again to continue.")
PY
