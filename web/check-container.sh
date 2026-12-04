#!/bin/sh
# Integration test of the website's image: builds web/Dockerfile from the root
# of the repository, runs it, and checks what a visitor gets. Needs Docker.
#   sh web/check-container.sh
set -eu

cd "$(dirname "$0")/.."
image="rclone-gui-site:check"
name="rclone-gui-site-check-$$"

docker build -q -f web/Dockerfile -t "$image" . >/dev/null
docker run -d --rm --name "$name" -p 127.0.0.1::8080 "$image" >/dev/null
trap 'docker rm -f "$name" >/dev/null 2>&1 || true' EXIT
port=$(docker port "$name" 8080/tcp | head -1 | sed 's/.*://')
base="http://127.0.0.1:$port"
for i in $(seq 1 30); do curl -fs -o /dev/null "$base/" && break; sleep 0.2; done

failures=0
fail() { printf 'FAIL %s\n' "$1"; failures=$((failures + 1)); }
check() { # description, actual, expected substring
  case "$2" in
    *"$3"*) printf 'ok   %s\n' "$1" ;;
    *) fail "$1: got [$2], expected [$3]" ;;
  esac
}
status() { curl -s -o /dev/null -w '%{http_code}' "$base$1"; }
header() { curl -s -D - -o /dev/null "$base$1" | tr -d '\r' | grep -i "^$2:" | head -1; }

# Every file of docs/ is served at its own address, byte for byte.
scratch=$(mktemp -d)
for file in $(cd docs && find . -type f | sed 's#^\./##'); do
  code=$(curl -s -o "$scratch/body" -w '%{http_code}' "$base/$file")
  if [ "$code" = 200 ] && cmp -s "docs/$file" "$scratch/body"; then :; else fail "/$file ($code or different bytes)"; fi
done
rm -rf "$scratch"
printf 'ok   every file of docs/ served as committed\n'

check "home page" "$(curl -s -o /dev/null -w '%{http_code} %{content_type}' "$base/")" "200 text/html; charset=utf-8"
check "home page is index.html" "$(curl -s "$base/" | cmp -s - docs/index.html && echo same)" "same"
check "query string kept on a page" "$(status '/forum.html?id=3')" "200"
check "no clean URL, like Vercel" "$(status /privacy)" "404"
check "directory without index" "$(status /lib/)" "404"
check "unknown address" "$(status /nope)" "404"
check "API not served by the site" "$(status /api/forum)" "404"
check "HSTS" "$(header / strict-transport-security)" "max-age=63072000"
check "no-transform" "$(header /privacy.html cache-control)" "public, max-age=0, must-revalidate, no-transform"
check "CORS open like Vercel" "$(header /llms.txt access-control-allow-origin)" "*"
check "nosniff" "$(header /app.js x-content-type-options)" "nosniff"
check "scripts as JavaScript" "$(curl -s -o /dev/null -w '%{content_type}' "$base/app.js")" "application/javascript"
case "$(header / server)" in *nginx/*) fail "nginx version shown" ;; *) printf 'ok   no nginx version\n' ;; esac

if [ "$failures" -gt 0 ]; then printf '%s check(s) failed\n' "$failures"; exit 1; fi
printf 'all container checks passed\n'
