#!/usr/bin/env bash
# Create / update / close a GitHub issue for automated compatibility checks.
# One open issue per label: a new failure comments on it instead of opening
# duplicates; a passing run closes it with a recovery comment.
#
# Usage: report_issue.sh <label> <fail|recover> <results-file> [title]
# Env (from GitHub Actions): GH_TOKEN, GITHUB_REPOSITORY, GITHUB_SERVER_URL,
#       GITHUB_RUN_ID
set -uo pipefail

LABEL="$1"
MODE="$2"
RESULTS_FILE="$3"
TITLE="${4:-Vidly compatibility check failed}"

now=$(date -u '+%Y-%m-%d %H:%M UTC')
run_url="$GITHUB_SERVER_URL/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID"

gh label create "$LABEL" \
  --repo "$GITHUB_REPOSITORY" \
  --color "e11d48" \
  --description "Automated compatibility check" \
  --force >/dev/null 2>&1 || true

existing=$(gh issue list \
  --repo "$GITHUB_REPOSITORY" \
  --label "$LABEL" \
  --state open \
  --json number \
  --jq '.[0].number // empty' 2>/dev/null || true)

if [ "$MODE" = "fail" ]; then
  body=$(cat <<EOF
## $TITLE

**Waktu:** $now
**Run:** $run_url

\`\`\`
$(cat "$RESULTS_FILE" 2>/dev/null || echo "(no results)")
\`\`\`

**Kemungkinan penyebab:**
- yt-dlp / gallery-dl usang -> jalankan workflow **Tool Update** manual (tab Actions)
- Cookies Instagram kedaluwarsa -> export ulang dari browser, upload ke \`/opt/vidly/cookies/instagram.txt\`
- Platform mengubah struktur halaman -> tunggu rilis yt-dlp terbaru, lalu jalankan **Tool Update**
- Backend down -> cek \`systemctl status vidly\` dan \`journalctl -u vidly\` di EC2
- HTTP 429 -> rate limit tercapai; tunggu 1 jam lalu jalankan ulang workflow

_Dibuka otomatis oleh workflow compat check._
EOF
)
  if [ -n "$existing" ]; then
    gh issue comment "$existing" --repo "$GITHUB_REPOSITORY" \
      --body "Masih gagal ($now). Run: $run_url

$body"
    echo "Commented on existing issue #$existing"
  else
    gh issue create \
      --repo "$GITHUB_REPOSITORY" \
      --label "$LABEL" \
      --title "$TITLE" \
      --body "$body"
    echo "Created new issue"
  fi
elif [ "$MODE" = "recover" ]; then
  if [ -n "$existing" ]; then
    gh issue comment "$existing" --repo "$GITHUB_REPOSITORY" \
      --body "Recovered ($now). Semua cek lulus. Run: $run_url"
    gh issue close "$existing" --repo "$GITHUB_REPOSITORY"
    echo "Closed issue #$existing (recovered)"
  else
    echo "All good; no open issue to close."
  fi
else
  echo "Unknown mode: $MODE (expected fail|recover)" >&2
  exit 2
fi
