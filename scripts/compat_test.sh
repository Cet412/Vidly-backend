#!/usr/bin/env bash
# Vidly compatibility smoke test.
#
# Downloads a small slice (HTTP Range request) of known-good media URLs from
# each supported platform through the staging backend, verifying the whole
# chain still works: backend -> yt-dlp/gallery-dl -> platform.
#
# Usage:   ./scripts/compat_test.sh [backend_url]
# Env:
#   YT_TEST_URL        YouTube video URL      (default included)
#   IG_REEL_TEST_URL   Instagram Reel URL     (default included)
#   IG_PHOTO_TEST_URL  Instagram photo post   (default included)
#   TIKTOK_TEST_URL    TikTok video URL       (optional, skipped if empty)
#   TEST_TIMEOUT       per-request timeout seconds (default 240)
#
# Exit code: 0 = all tests passed, 1 = one or more failed.
set -uo pipefail

BACKEND="${1:-https://vidly-staging.ddns.net/api/v1/download}"
BASE="${BACKEND%/api/v1/download}"
TIMEOUT="${TEST_TIMEOUT:-240}"

YT_TEST_URL="${YT_TEST_URL:-https://www.youtube.com/watch?v=dQw4w9WgXcQ}"
IG_REEL_TEST_URL="${IG_REEL_TEST_URL:-https://www.instagram.com/reel/DgWAv9jy_cQ/}"
IG_PHOTO_TEST_URL="${IG_PHOTO_TEST_URL:-https://www.instagram.com/p/Df9Dh_KqabV/}"

FAILED=0

echo "== Vidly compat check $(date -u '+%Y-%m-%d %H:%M UTC') =="
echo "Backend: $BACKEND"
echo

# --- 1. Health check -------------------------------------------------------
health=$(curl -sS -o /dev/null -w "%{http_code}" --max-time 15 "$BASE/health" 2>/dev/null || echo "000")
if [ "$health" = "200" ]; then
  echo "PASS  health       HTTP 200"
else
  echo "FAIL  health       HTTP $health (backend down or unreachable?)"
  FAILED=1
fi

# --- 2. Media download tests ------------------------------------------------
# Range request keeps the transfer tiny: the backend (http.ServeFile) answers
# 206 Partial Content with only the first 1 KB instead of the full file.
run_media_test() {
  local name="$1" url="$2" pattern="$3"
  local res code ctype
  res=$(curl -sS -o /dev/null --max-time "$TIMEOUT" \
    -w "%{http_code}|%{content_type}" \
    -X POST -H "Content-Type: application/json" -H "Range: bytes=0-1023" \
    -d "{\"url\": \"$url\"}" "$BACKEND" 2>/dev/null) || res="000|"
  code="${res%%|*}"
  ctype="${res#*|}"
  if { [ "$code" = "200" ] || [ "$code" = "206" ]; } && printf '%s' "$ctype" | grep -qEi "$pattern"; then
    echo "PASS  $name  HTTP $code  $ctype"
  else
    echo "FAIL  $name  HTTP $code  $ctype"
    FAILED=1
  fi
}

run_media_test "YouTube"  "$YT_TEST_URL"      'video/'
run_media_test "IG Reel"  "$IG_REEL_TEST_URL" 'video/'
run_media_test "IG Photo" "$IG_PHOTO_TEST_URL" 'zip|image/'

if [ -n "${TIKTOK_TEST_URL:-}" ]; then
  run_media_test "TikTok" "$TIKTOK_TEST_URL" 'video/'
else
  echo "SKIP  TikTok      TIKTOK_TEST_URL not set"
fi

# --- 3. Summary --------------------------------------------------------------
echo
if [ "$FAILED" -ne 0 ]; then
  echo "RESULT: FAIL"
  echo
  echo "Hints:"
  echo "- All Instagram tests failing  -> cookies likely expired."
  echo "  Re-export from a logged-in browser and upload to"
  echo "  /opt/vidly/cookies/instagram.txt on the EC2 instance."
  echo "- YouTube/TikTok failing but IG works -> yt-dlp outdated."
  echo "  Run the 'Tool Update' workflow manually (Actions -> Tool Update)."
  echo "- HTTP 429 -> hourly rate limit hit; wait an hour and re-run."
  echo "- HTTP 502 on everything -> backend or EC2 egress problem;"
  echo "  check 'systemctl status vidly' and journalctl on the instance."
  exit 1
fi
echo "RESULT: PASS"
