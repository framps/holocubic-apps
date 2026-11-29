#!/usr/bin/env bash
# Deploy app packages to a HoloCubic over Wi-Fi using the firmware file API
# (/api/system/fs/*, see README.md "Firmware File API").
#
# Usage:
#   tools/deploy_apps.sh <device-ip> <app> [<app> ...]      deploy given apps
#   tools/deploy_apps.sh <device-ip> --changed <git-rev>     deploy apps changed since <git-rev>
#   DRY_RUN=1 tools/deploy_apps.sh ...                       only print what would be uploaded
#
# <app> is a repo directory (e.g. weather). Its package/ folder (or the folder itself if it
# has no package/) is copied to /sd/apps/<name>. Use repo-dir:sd-name to override the target
# name, e.g. BTC:btc or BTC-Rotating:btc.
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

enc() { python3 -c 'import sys,urllib.parse;print(urllib.parse.quote(sys.argv[1],safe="/"))' "$1"; }
api() { # method endpoint query-path [curl args...]
  local m=$1 ep=$2 p=$3; shift 3
  curl -sS -f -X "$m" "$@" "http://$host/api/system/fs/$ep?path=$(enc "$p")"
}

for spec in "${apps[@]}"; do
  dir=${spec%%:*}; name=${spec#*:}; [[ $spec == *:* ]] || name=$dir
  src=$dir/package; [[ -d $src ]] || src=$dir
  [[ -f $src/app.info ]] || { echo "skip $dir: no app.info"; continue; }
  dst=/sd/apps/$name
  echo "== $dir -> $dst ($(grep -m1 '^version' "$src/app.info" || true))"
  [[ -n ${DRY_RUN:-} ]] || api POST mkdir "$dst" -o /dev/null 2>/dev/null || true
  while IFS= read -r -d '' d; do
    [[ -n ${DRY_RUN:-} ]] || api POST mkdir "$dst/${d#$src/}" -o /dev/null 2>/dev/null || true
  done < <(find "$src" -mindepth 1 -type d -print0 | sort -z)
  while IFS= read -r -d '' f; do
    rel=${f#$src/}
    if [[ -n ${DRY_RUN:-} ]]; then echo "   $rel"; continue; fi
    printf '   %-50s ' "$rel"
    api PUT upload "$dst/$rel" --data-binary "@$f" -H 'Content-Type: application/octet-stream' -o /dev/null \
      && echo ok || { echo FAILED; exit 1; }
  done < <(find "$src" -type f -print0 | sort -z)
done
echo "Done. Rescan apps in Launcher (or restart the cube) to pick up changes."
