#!/usr/bin/env bash
# =============================================================================
# Upload a built static bundle to the Azure Storage static website.
# =============================================================================
# Usage:
#   scripts/azure/upload-static.sh <storage-account> <source-dir> [prefix]
#
# Why not `az storage blob upload-batch`? It applies one content type to every
# file. The dashboard/Flutter bundles need text/html, text/javascript,
# application/wasm, fonts, images, and APKs served with the right MIME types.
# This loop sets the correct Content-Type and Cache-Control per extension.
# =============================================================================
set -euo pipefail

account="${1:?usage: upload-static.sh <storage-account> <source-dir> [prefix]}"
src="${2:?usage: upload-static.sh <storage-account> <source-dir> [prefix]}"
prefix="${3:-}"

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
  echo "uploaded $name"
done < <(find "$src" -type f -print0)

echo "uploaded $uploaded file(s) from $src to $account/\$web/${prefix}"
