#!/usr/bin/env bash
# =============================================================================
# Upload a built static bundle to the Azure Storage static website.
# =============================================================================
# Usage:
#   scripts/azure/upload-static.sh <storage-account> <source-dir> [prefix] [prune]
#
# `prune` is an optional path relative to `prefix` whose remote blobs are
# deleted when they are no longer present locally. Use `assets` for the
# dashboard (never prune the root, which also holds /student/ and /downloads/)
# and `.` for the /student/ prefix. Leave empty to keep existing blobs, e.g.
# for /downloads/ where old APKs may be intentionally kept when build_apks=false.
#
# Why not `az storage blob upload-batch`? It applies one content type to every
# file. The dashboard/Flutter bundles need text/html, text/javascript,
# application/wasm, fonts, images, and APKs served with the right MIME types.
# This loop sets the correct Content-Type and Cache-Control per extension.
# =============================================================================
set -euo pipefail

account="${1:?usage: upload-static.sh <storage-account> <source-dir> [prefix] [prune]}"
src="${2:?usage: upload-static.sh <storage-account> <source-dir> [prefix] [prune]}"
prefix="${3:-}"
prune="${4:-}"

src="${src%/}"
prefix="${prefix#/}"
if [[ -n "$prefix" && "$prefix" != */ ]]; then
  prefix="${prefix}/"
fi

if [[ ! -d "$src" ]]; then
  echo "source directory not found: $src" >&2
  exit 1
fi

uploaded=0
uploaded_names=()
while IFS= read -r -d '' file; do
  rel="${file#"$src"/}"
  name="${prefix}${rel}"

  case "$rel" in
    *.html)                              ct="text/html; charset=utf-8" ;;
    *.js|*.mjs)                          ct="text/javascript; charset=utf-8" ;;
    *.css)                               ct="text/css; charset=utf-8" ;;
    *.json|*.map)                        ct="application/json" ;;
    *.webmanifest)                       ct="application/manifest+json" ;;
    *.wasm)                              ct="application/wasm" ;;
    *.png)                               ct="image/png" ;;
    *.jpg|*.jpeg)                        ct="image/jpeg" ;;
    *.svg)                               ct="image/svg+xml" ;;
    *.ico)                               ct="image/x-icon" ;;
    *.woff)                              ct="font/woff" ;;
    *.woff2)                             ct="font/woff2" ;;
    *.ttf)                               ct="font/ttf" ;;
    *.apk)                               ct="application/vnd.android.package-archive" ;;
    *.txt)                               ct="text/plain; charset=utf-8" ;;
    *)                                   ct="application/octet-stream" ;;
  esac

  case "$rel" in
    index.html|firebase-messaging-sw.js) cache="no-cache" ;;
    assets/*|*.wasm|*.woff|*.woff2|*.ttf) cache="public, max-age=31536000, immutable" ;;
    *)                                   cache="public, max-age=3600" ;;
  esac

  az storage blob upload \
    --account-name "$account" \
    --auth-mode login \
    --container-name '$web' \
    --file "$file" \
    --name "$name" \
    --content-type "$ct" \
    --content-cache-control "$cache" \
    --overwrite \
    --only-show-errors >/dev/null

  uploaded=$((uploaded + 1))
  uploaded_names+=("$name")
  echo "uploaded $name"
done < <(find "$src" -type f -print0)

if [[ -n "$prune" ]]; then
  if [[ "$prune" == "." ]]; then
    if [[ -z "$prefix" ]]; then
      echo "refusing to prune the entire \$web root; pass a subdirectory" >&2
      exit 1
    fi
    prune_prefix="$prefix"
  else
    prune_prefix="${prefix}${prune%/}/"
  fi

  declare -A uploaded_set=()
  for name in "${uploaded_names[@]}"; do
    uploaded_set["$name"]=1
  done

  # Only delete blobs under the explicitly scoped prune prefix. If the remote
  # listing fails, abort before deleting anything.
  remote_names="$(
    az storage blob list \
      --account-name "$account" \
      --auth-mode login \
      --container-name '$web' \
      --prefix "$prune_prefix" \
      --query "[].name" \
      -o tsv \
      --only-show-errors
  )"

  deleted=0
  while IFS= read -r remote; do
    [[ -z "$remote" ]] && continue
    if [[ -z "${uploaded_set[$remote]+x}" ]]; then
      az storage blob delete \
        --account-name "$account" \
        --auth-mode login \
        --container-name '$web' \
        --name "$remote" \
        --only-show-errors >/dev/null
      deleted=$((deleted + 1))
      echo "deleted stale $remote"
    fi
  done <<< "$remote_names"

  echo "pruned $deleted stale blob(s) under ${prune_prefix}"
fi

echo "uploaded $uploaded file(s) from $src to $account/\$web/${prefix}"
