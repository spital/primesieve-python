#!/usr/bin/env bash

# Full run note:
# This matrix boots a FreeBSD VM for each supported Python version. A recent
# clean unfiltered run logged in test_matrix_freebsd_qemu.sh.out took 29m43s,
# so budget about 35 minutes for the full matrix.

set -u
set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
QEMU_TEST_SCRIPT="${QEMU_TEST_SCRIPT:-$SCRIPT_DIR/test_freebsd_qemu.sh}"
REPO_DIR="${PRIMESIEVE_REPO:-$REPO_ROOT}"
FREEBSD_RELEASE="${FREEBSD_RELEASE:-15.0-RELEASE}"
FREEBSD_FS="${FREEBSD_FS:-ufs}"
PYTHON_VERSIONS_RAW="${PYTHON_VERSIONS:-3.9 3.10 3.11 3.12 3.13 3.14}"
PYTHON_VERSION_FILTER="${PYTHON_VERSION_FILTER:-}"
RECENT_FULL_RUN_DURATION="29m43s"
RECENT_FULL_RUN_DATE="2026-03-09"
FULL_MATRIX_BUDGET="35 minutes"
BASE_SSH_PORT="${BASE_SSH_PORT:-10022}"
VM_RAM_MB="${VM_RAM_MB:-2048}"
VM_CPUS="${VM_CPUS:-2}"
CACHE_ROOT="${CACHE_ROOT:-$REPO_ROOT/test-artifacts/qemu-freebsd}"
BOOT_TIMEOUT_SECONDS="${BOOT_TIMEOUT_SECONDS:-240}"
MATRIX_LOG_ROOT="${MATRIX_LOG_ROOT:-$REPO_ROOT/test-logs/qemu-freebsd-test-matrix-$(date -u +%Y%m%dT%H%M%SZ)}"
RUN_LOG_ROOT="${MATRIX_LOG_ROOT}/qemu-runs"
SUMMARY_FILE="${MATRIX_LOG_ROOT}/matrix-summary.tsv"

TOTAL_CASES=0
PASSED_CASES=0
FAILED_CASES=0

timestamp() {
  date -u +"%Y-%m-%dT%H:%M:%SZ"
}

progress() {
  printf '[qemu-freebsd-matrix][%s] %s\n' "$(timestamp)" "$*"
}

die() {
  printf '[qemu-freebsd-matrix][%s] ERROR: %s\n' "$(timestamp)" "$*" >&2
  exit 1
}

match_filter() {
  local value="$1"
  if [[ -z "$PYTHON_VERSION_FILTER" ]]; then
    return 0
  fi
  [[ "$value" =~ $PYTHON_VERSION_FILTER ]]
}

preflight() {
  local missing=()
  local tool

  for tool in bash qemu-system-x86_64 ssh awk tee; do
    if ! command -v "$tool" >/dev/null 2>&1; then
      missing+=("$tool")
    fi
  done

  if ((${#missing[@]} > 0)); then
    die "missing required tools: ${missing[*]}"
  fi

  [[ -x "$QEMU_TEST_SCRIPT" ]] || die "QEMU test script not found or not executable: $QEMU_TEST_SCRIPT"
  [[ -d "$REPO_DIR" ]] || die "repository directory not found: $REPO_DIR"
  [[ -f "$REPO_DIR/setup.py" ]] || die "repository does not look like primesieve-python: missing $REPO_DIR/setup.py"

  mkdir -p "$MATRIX_LOG_ROOT" "$RUN_LOG_ROOT"
  printf 'case_id\tpython\tstatus\tdetail\trun_dir\tconsole_log\n' >"$SUMMARY_FILE"
}

record_result() {
  local case_id="$1"
  local python_version="$2"
  local status="$3"
  local detail="$4"
  local run_dir="$5"
  local console_log="$6"

  printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$case_id" \
    "$python_version" \
    "$status" \
    "$detail" \
    "$run_dir" \
    "$console_log" >>"$SUMMARY_FILE"

  if [[ "$status" == "PASS" ]]; then
    PASSED_CASES=$((PASSED_CASES + 1))
  else
    FAILED_CASES=$((FAILED_CASES + 1))
  fi
}

run_case() {
  local python_version="$1"
  local ssh_port="$2"
  local case_id="freebsd-${FREEBSD_RELEASE}-${FREEBSD_FS}-py${python_version}"
  local run_dir="${RUN_LOG_ROOT}/${FREEBSD_RELEASE}-py${python_version}"
  local console_log="${MATRIX_LOG_ROOT}/${case_id}.log"

  progress "Running ${case_id} on ssh port ${ssh_port}"
  if env \
    PRIMESIEVE_REPO="$REPO_DIR" \
    FREEBSD_RELEASE="$FREEBSD_RELEASE" \
    FREEBSD_FS="$FREEBSD_FS" \
    MATRIX_PYTHON="$python_version" \
    SSH_PORT="$ssh_port" \
    VM_RAM_MB="$VM_RAM_MB" \
    VM_CPUS="$VM_CPUS" \
    CACHE_ROOT="$CACHE_ROOT" \
    LOG_ROOT="$RUN_LOG_ROOT" \
    BOOT_TIMEOUT_SECONDS="$BOOT_TIMEOUT_SECONDS" \
    "$QEMU_TEST_SCRIPT" >"$console_log" 2>&1; then
    progress "PASS ${case_id}"
    record_result "$case_id" "$python_version" "PASS" "ok" "$run_dir" "$console_log"
    return 0
  fi

  progress "FAIL ${case_id}"
  record_result "$case_id" "$python_version" "FAIL" "see console log" "$run_dir" "$console_log"
  return 1
}

print_summary() {
  progress "Matrix complete: ${PASSED_CASES} passed, ${FAILED_CASES} failed, ${TOTAL_CASES} total"
  progress "Summary written to ${SUMMARY_FILE}"
}

main() {
  local normalized_versions
  local -a python_versions=()
  local ssh_port
  local index=0
  local failed=0
  local version

  preflight
  progress "Runtime warning: the recent clean unfiltered run on ${RECENT_FULL_RUN_DATE} took ${RECENT_FULL_RUN_DURATION}; budget about ${FULL_MATRIX_BUDGET} for the full matrix."

  normalized_versions="${PYTHON_VERSIONS_RAW//,/ }"
  read -r -a python_versions <<<"$normalized_versions"
  ((${#python_versions[@]} > 0)) || die "no Python versions configured"

  for version in "${python_versions[@]}"; do
    if ! match_filter "$version"; then
      continue
    fi

    TOTAL_CASES=$((TOTAL_CASES + 1))
    ssh_port=$((BASE_SSH_PORT + index))
    if ! run_case "$version" "$ssh_port"; then
      failed=1
    fi
    index=$((index + 1))
  done

  ((TOTAL_CASES > 0)) || die "no matrix entries matched the configured filter"
  print_summary
  exit "$failed"
}

main "$@"
