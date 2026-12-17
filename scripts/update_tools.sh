#!/usr/bin/env bash
# Check yt-dlp / gallery-dl versions on the EC2 instance and update them
# safely:
#
#   Phase 0: compare installed vs latest GitHub releases (no changes yet)
#   Phase 1: BASELINE smoke test — records which checks already fail before
#            any upgrade, so pre-existing breakage does not cause rollback
#   Phase 2: upgrade outdated tools via pip on EC2 (through SSM)
#   Phase 3: post-upgrade smoke test; rollback ONLY if the upgrade introduced
#            NEW failures. Pre-existing failures are kept and reported.
#
# Required env: AWS_REGION, EC2_INSTANCE_ID
# Optional env: BACKEND_URL (default: staging), GITHUB_TOKEN (higher API rate
#               limit for release lookups)
#
# Exit code: 0 = all tools up to date or safely upgraded AND all checks pass,
#            1 = failure (broken upgrade rolled back, or pre-existing
#            failures remain, or version check errors).
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BACKEND_URL="${BACKEND_URL:-https://vidly-staging.ddns.net/api/v1/download}"

FAILED=0
declare -a OUTDATED=()   # entries: "pkg=installed=latest"
declare -a UPGRADED=()   # entries: "pkg=oldversion"

ssm_run() { bash "$SCRIPT_DIR/ssm_exec.sh" "$1"; }

# True when $1 >= $2 (version sort).
version_ge() {
  [ "$1" = "$2" ] && return 0
  [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n1)" = "$2" ]
}

# owner/repo -> latest release tag (e.g. "2026.11.23" or "v1.32.21").
latest_tag() {
  curl -sS --max-time 30 \
    -H "Accept: application/vnd.github+json" \
    ${GITHUB_TOKEN:+-H "Authorization: Bearer $GITHUB_TOKEN"} \
    "https://api.github.com/repos/$1/releases/latest" 2>/dev/null \
    | jq -r '.tag_name // empty'
}

# Extract failing check names from a compat_test.sh results file.
extract_failures() {
  sed -n 's/^FAIL  \(.*\)  HTTP.*/\1/p' "$1" | sort
}

# Print lines of $2 (post) that are absent from $1 (baseline).
new_failure_lines() {
  local b="$1" p="$2" line
  [ -z "$p" ] && return 0
  if [ -z "$b" ]; then
    printf '%s\n' "$p"
    return
  fi
  printf '%s\n' "$p" | while IFS= read -r line; do
    [ -z "$line" ] && continue
    printf '%s\n' "$b" | grep -Fxq "$line" || printf '%s\n' "$line"
  done
}

echo "== Vidly tool update $(date -u '+%Y-%m-%d %H:%M UTC') =="
echo "Backend: $BACKEND_URL"
echo

# --- Phase 0: version check ---------------------------------------------------
# $1 = pip package name, $2 = GitHub repo, $3 = binary name
check_tool() {
  local pkg="$1" repo="$2" bin="$3"
  echo "== checking $pkg =="

  local installed
  installed=$(ssm_run "$bin --version" 2>/dev/null | tr -d '[:space:]')
  if [ -z "$installed" ]; then
    echo "FAIL  $pkg: cannot read installed version (SSM unreachable?)"
    FAILED=1
    return
  fi

  local latest
  latest=$(latest_tag "$repo")
  if [ -z "$latest" ]; then
    echo "WARN  $pkg: cannot fetch latest release from GitHub; skipping"
    return
  fi
  local latest_ver="${latest#v}"   # gallery-dl tags are prefixed with 'v'

  echo "      installed=$installed  latest=$latest_ver"
  if version_ge "$installed" "$latest_ver"; then
    echo "OK    $pkg is up to date"
  else
    echo "OUT   $pkg outdated: $installed -> $latest_ver"
    OUTDATED+=("${pkg}=${installed}=${latest_ver}")
  fi
}

check_tool "yt-dlp"     "yt-dlp/yt-dlp"    "yt-dlp"
check_tool "gallery-dl" "mikf/gallery-dl"  "gallery-dl"

if [ "$FAILED" -ne 0 ]; then
  echo
  echo "RESULT: FAIL (version check errors)"
  exit 1
fi

if [ "${#OUTDATED[@]}" -eq 0 ]; then
  echo
  echo "All tools up to date; nothing to do."
  echo "RESULT: PASS"
  exit 0
fi

# --- Phase 1: baseline smoke test ----------------------------------------------
echo
echo "Phase 1: baseline smoke test (before upgrade)..."
BASELINE_FILE=$(mktemp)
bash "$SCRIPT_DIR/compat_test.sh" "$BACKEND_URL" > "$BASELINE_FILE" 2>&1
cat "$BASELINE_FILE"
BASELINE_FAILS=$(extract_failures "$BASELINE_FILE")
echo "Baseline failures: ${BASELINE_FAILS:-none}"

# --- Phase 2: upgrade ------------------------------------------------------------
echo
for entry in "${OUTDATED[@]}"; do
  pkg="${entry%%=*}"
  rest="${entry#*=}"
  installed="${rest%%=*}"
  latest_ver="${rest##*=}"
  echo "== upgrading $pkg: $installed -> $latest_ver =="
  if ssm_run "sudo pip3 install --break-system-packages --upgrade ${pkg}==${latest_ver}"; then
    echo "OK    $pkg upgraded to $latest_ver"
    UPGRADED+=("${pkg}=${installed}")
  else
    echo "FAIL  $pkg: pip upgrade failed"
    FAILED=1
  fi
done

# --- Phase 3: post-upgrade smoke test + rollback decision -----------------------
echo
echo "Phase 3: post-upgrade smoke test..."
POST_FILE=$(mktemp)
bash "$SCRIPT_DIR/compat_test.sh" "$BACKEND_URL" > "$POST_FILE" 2>&1
POST_CODE=$?
cat "$POST_FILE"
POST_FAILS=$(extract_failures "$POST_FILE")
NEW_FAILS=$(new_failure_lines "$BASELINE_FAILS" "$POST_FAILS")

if [ -n "$NEW_FAILS" ] && [ "${#UPGRADED[@]}" -gt 0 ]; then
  # The upgrade introduced new breakage -> roll back everything we upgraded.
  echo
  echo "ROLLBACK: upgrade introduced new failures:"
  printf '%s\n' "$NEW_FAILS" | while IFS= read -r line; do
    [ -n "$line" ] && echo "          - $line"
  done
  for pair in "${UPGRADED[@]}"; do
    pkg="${pair%%=*}"
    oldver="${pair##*=}"
    echo "      rolling back $pkg -> $oldver"
    ssm_run "sudo pip3 install --break-system-packages ${pkg}==${oldver}" || true
  done
  echo
  echo "RESULT: FAIL (upgrade broke downloads; tools rolled back)"
  exit 1
fi

if [ "$POST_CODE" -ne 0 ]; then
  # No new failures, but the system was already broken before the upgrade.
  echo
  echo "Upgrade applied successfully and caused no new failures."
  echo "Pre-existing failures remain (NOT caused by the upgrade):"
  printf '%s\n' "$POST_FAILS" | while IFS= read -r line; do
    [ -n "$line" ] && echo "          - $line"
  done
  echo
  echo "RESULT: FAIL (pre-existing failures; upgrade kept in place)"
  exit 1
fi

echo
echo "OK: tools upgraded (or already current) and all smoke tests pass."
echo "RESULT: PASS"
exit 0
