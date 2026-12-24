#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

run_scenario() {
  local scenario="$1"
  local scenario_dir="$TMP_DIR/$scenario"
  local output_file="$scenario_dir/output.txt"
  mkdir -p "$scenario_dir/scripts" "$scenario_dir/bin"
  cp "$ROOT_DIR/scripts/update_tools.sh" "$scenario_dir/scripts/"

  cat > "$scenario_dir/scripts/ssm_exec.sh" <<'MOCK'
#!/usr/bin/env bash
case "$1" in
  "yt-dlp --version"|"gallery-dl --version") echo "1.0" ;;
  *"pip3 install"*) echo "$1" >> "$MOCK_SSM_LOG" ;;
esac
MOCK

  cat > "$scenario_dir/scripts/compat_test.sh" <<'MOCK'
#!/usr/bin/env bash
count=0
[[ -f "$COMPAT_COUNT_FILE" ]] && count=$(cat "$COMPAT_COUNT_FILE")
count=$((count + 1))
echo "$count" > "$COMPAT_COUNT_FILE"
cat <<'OUTPUT'
PASS  health       HTTP 200
PASS  YouTube  HTTP 206  video/webm
FAIL  IG Reel  HTTP 502  application/json; charset=utf-8
OUTPUT
if [[ "$count" -gt 1 && "$COMPAT_SCENARIO" == "new-failure" ]]; then
  echo "FAIL  YouTube  HTTP 502  application/json; charset=utf-8"
fi
echo
echo "RESULT: FAIL"
exit 1
MOCK

  cat > "$scenario_dir/bin/curl" <<'MOCK'
#!/usr/bin/env bash
printf '{}'
MOCK

  cat > "$scenario_dir/bin/jq" <<'MOCK'
#!/usr/bin/env bash
cat >/dev/null
echo "2.0"
MOCK

  chmod +x "$scenario_dir/scripts/ssm_exec.sh" \
    "$scenario_dir/scripts/compat_test.sh" \
    "$scenario_dir/bin/curl" "$scenario_dir/bin/jq"

  set +e
  PATH="$scenario_dir/bin:/usr/bin:/bin" \
    MOCK_SSM_LOG="$scenario_dir/ssm.log" \
    COMPAT_COUNT_FILE="$scenario_dir/compat-count" \
    COMPAT_SCENARIO="$scenario" \
    BACKEND_URL="https://example.invalid/api/v1/download" \
    bash "$scenario_dir/scripts/update_tools.sh" > "$output_file" 2>&1
  local status=$?
  set -e

  if [[ "$status" -ne 1 ]]; then
    echo "Expected scenario '$scenario' to report smoke-test failures (exit 1), got $status"
    cat "$output_file"
    return 1
  fi

  if [[ "$scenario" == "pre-existing-failure" ]]; then
    grep -q "RESULT: FAIL (pre-existing failures; upgrade kept in place)" "$output_file"
    [[ "$(wc -l < "$scenario_dir/ssm.log")" -eq 2 ]]
    ! grep -q "ROLLBACK:" "$output_file"
  else
    grep -q "ROLLBACK: upgrade introduced new failures:" "$output_file"
    [[ "$(wc -l < "$scenario_dir/ssm.log")" -eq 4 ]]
  fi
}

run_scenario pre-existing-failure
run_scenario new-failure
echo "Tool update rollback regression tests passed."
