#!/usr/bin/env bash
# Check yt-dlp / gallery-dl versions on the EC2 instance and update them
# safely:
#
#   Phase 1: compare installed vs latest GitHub release, upgrade outdated ones
#   Phase 2: run the compat smoke test ONCE against the staging backend
#   Phase 3: if the smoke test fails, roll back every tool that was upgraded
#
# Required env: AWS_REGION, EC2_INSTANCE_ID
# Optional env: BACKEND_URL (default: staging), GITHUB_TOKEN (higher API rate
#               limit for release lookups)
#
# Exit code: 0 = all tools up to date or successfully updated, 1 = failure.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BACKEND_URL="${BACKEND_URL:-https://vidly-staging.ddns.net/api/v1/download}"
SSM_POLL_MAX=60        # 60 x 5s = 5 minutes max per SSM command
SSM_POLL_INTERVAL=5

FAILED=0
UPDATED_TOOLS=""       # space-separated "tool=oldversion" pairs for rollback

# --- SSM helper --------------------------------------------------------------
# Sends a shell command to the EC2 instance via AWS SSM, polls until finished,
# prints remote stdout, returns non-zero on failure.
ssm_run() {
  local cmd="$1"
  local cid status i
  cid=$(aws ssm send-command \
    --region "$AWS_REGION" \
    --instance-ids "$EC2_INSTANCE_ID" \
    --document-name "AWS-RunShellScript" \
    --parameters "$(jq -Rn --arg c "$cmd" '{commands: [$c]}')" \
    --query "Command.CommandId" --output text 2>/dev/null) || cid=""
  if [ -z "$cid" ] || [ "$cid" = "None" ]; then
    echo "ERROR: failed to send SSM command (check AWS credentials/region)" >&2
    return 1
  fi
  status="Pending"
  i=0
  while [ "$i" -lt "$SSM_POLL_MAX" ]; do
    status=$(aws ssm get-command-invocation \
      --region "$AWS_REGION" --command-id "$cid" --instance-id "$EC2_INSTANCE_ID" \
      --query "Status" --output text 2>/dev/null || echo "Pending")
    case "$status" in
      Success|Failed|TimedOut|Cancelled|Cancelling) break ;;
    esac
    sleep "$SSM_POLL_INTERVAL"
    i=$((i + 1))
  done
  if [ "$status" = "Success" ]; then
    aws ssm get-command-invocation \
      --region "$AWS_REGION" --command-id "$cid" --instance-id "$EC2_INSTANCE_ID" \
      --query "StandardOutputContent" --output text 2>/dev/null
    return 0
  fi
  echo "ERROR: SSM command status=$status" >&2
  aws ssm get-command-invocation \
    --region "$AWS_REGION" --command-id "$cid" --instance-id "$EC2_INSTANCE_ID" \
    --query "StandardErrorContent" --output text 2>/dev/null >&2 || true
  return 1
}

# --- Version helpers ----------------------------------------------------------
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

# --- Phase 1: upgrade outdated tools ------------------------------------------
# $1 = pip package name, $2 = GitHub repo, $3 = binary name
check_and_upgrade() {
  local pkg="$1" repo="$2" bin="$3"
  echo "== $pkg =="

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
    echo "SKIP  $pkg: cannot fetch latest release from GitHub"
    return
  fi
  local latest_ver="${latest#v}"   # gallery-dl tags are prefixed with 'v'

  echo "      installed=$installed  latest=$latest_ver"

  if version_ge "$installed" "$latest_ver"; then
    echo "OK    $pkg is up to date ($installed)"
    return
  fi

  echo "UPDATE $pkg: $installed -> $latest_ver"
  if ! ssm_run "sudo pip3 install --break-system-packages --upgrade ${pkg}==${latest_ver}"; then
    echo "FAIL  $pkg: pip upgrade failed"
    FAILED=1
    return
  fi
  UPDATED_TOOLS="${UPDATED_TOOLS}${pkg}=${installed} "
  echo "OK    $pkg upgraded to $latest_ver"
}

echo "== Vidly tool update $(date -u '+%Y-%m-%d %H:%M UTC') =="
echo "Backend: $BACKEND_URL"
echo

check_and_upgrade "yt-dlp"     "yt-dlp/yt-dlp"    "yt-dlp"
check_and_upgrade "gallery-dl" "mikf/gallery-dl"  "gallery-dl"

# --- Phase 2: smoke test the full chain (once, after all upgrades) ------------
echo
if [ -n "$UPDATED_TOOLS" ]; then
  echo "Smoke-testing backend after upgrade(s): $UPDATED_TOOLS"
  if bash "$SCRIPT_DIR/compat_test.sh" "$BACKEND_URL"; then
    echo "OK    smoke test passed after upgrade"
  else
    # --- Phase 3: roll back -------------------------------------------------
    echo "ROLLBACK: smoke test failed, reverting: $UPDATED_TOOLS"
    for pair in $UPDATED_TOOLS; do
      pkg="${pair%%=*}"
      oldver="${pair##*=}"
      echo "      rolling back $pkg -> $oldver"
      ssm_run "sudo pip3 install --break-system-packages ${pkg}==${oldver}" || true
    done
    echo "FAIL  upgrade broke downloads; tools rolled back"
    FAILED=1
  fi
else
  echo "No upgrades needed; skipping smoke test."
fi

echo
if [ "$FAILED" -ne 0 ]; then
  echo "RESULT: FAIL"
  exit 1
fi
echo "RESULT: PASS"
