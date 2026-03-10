#!/usr/bin/env bash

# Full run note:
# This legacy matrix covers the official python:3.5 through python:3.8 Docker
# images. A recent clean unfiltered run logged in
# test_matrix_linux_docker_legacy.sh.out took 2m19s, so budget about 5 minutes
# for the full matrix. Python 3.5 uses an EOL Debian base image, so this
# harness intentionally does not rely on apt and instead uses the compiler
# already present in the image.

set -u
set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_DIR="${PRIMESIEVE_REPO:-$REPO_ROOT}"
LOG_ROOT="${MATRIX_LOG_DIR:-$REPO_ROOT/test-logs/docker-python-legacy-matrix-$(date -u +%Y%m%dT%H%M%SZ)}"
SUMMARY_FILE="$LOG_ROOT/matrix-summary.tsv"

PYTHON_IMAGES=(python:3.5 python:3.6 python:3.7 python:3.8)
RECENT_FULL_RUN_DURATION="2m19s"
RECENT_FULL_RUN_DATE="2026-03-09"
FULL_MATRIX_BUDGET="5 minutes"

CASE_RESULTS=()
TOTAL_CASES=0
PASSED_CASES=0
FAILED_CASES=0

timestamp() {
  date -u +"%Y-%m-%dT%H:%M:%SZ"
}

progress() {
  printf '[legacy-matrix][%s] %s\n' "$(timestamp)" "$*"
}

die() {
  printf '[legacy-matrix][%s] ERROR: %s\n' "$(timestamp)" "$*" >&2
  exit 1
}

numpy_requirement_for() {
  case "$1" in
    3.5) printf '%s\n' 'numpy>=1.18,<1.19' ;;
    3.6) printf '%s\n' 'numpy>=1.19,<1.20' ;;
    3.7) printf '%s\n' 'numpy>=1.21,<2' ;;
    3.8) printf '%s\n' 'numpy>=1.24,<2' ;;
    *) die "unsupported legacy Python version: $1" ;;
  esac
}

preflight() {
  command -v docker >/dev/null 2>&1 || die "docker is required but was not found in PATH"
  docker info >/dev/null 2>&1 || die "docker daemon is not reachable for the current user"
  [[ -d "$REPO_DIR" ]] || die "repository directory not found: $REPO_DIR"
  [[ -f "$REPO_DIR/setup.py" ]] || die "repository does not look like primesieve-python: missing $REPO_DIR/setup.py"
  mkdir -p "$LOG_ROOT"
  printf 'image\tpython\tos_version\tgxx\tstatus\tdetail\tlog_file\n' >"$SUMMARY_FILE"
}

record_result() {
  local image="$1"
  local python_version="$2"
  local os_version="$3"
  local gxx="$4"
  local status="$5"
  local detail="$6"
  local log_file="$7"

  CASE_RESULTS+=("${image}|${python_version}|${os_version}|${gxx}|${status}|${detail}|${log_file}")
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$image" "$python_version" "$os_version" "$gxx" "$status" "$detail" "$log_file" >>"$SUMMARY_FILE"

  if [[ "$status" == "PASS" ]]; then
    PASSED_CASES=$((PASSED_CASES + 1))
  else
    FAILED_CASES=$((FAILED_CASES + 1))
  fi
}

run_case() {
  local image="$1"
  local python_version="${image#python:}"
  local numpy_requirement
  local log_file="$LOG_ROOT/${image//:/-}.log"
  local os_version=""
  local gxx=""

  TOTAL_CASES=$((TOTAL_CASES + 1))
  : >"$log_file"
  numpy_requirement="$(numpy_requirement_for "$python_version")"

  progress "[$image] Running legacy Docker workflow with $numpy_requirement"
  if ! docker run --rm \
    -v "$REPO_DIR:/src:ro" \
    "$image" \
    bash -lc "
      set -euo pipefail
      WORKDIR=/tmp/primesieve-legacy-matrix-work
      rm -rf \"\$WORKDIR\"
      mkdir -p \"\$WORKDIR/primesieve-python\"
      cd /src
      tar \
        --exclude='.git' \
        --exclude='.venv*' \
        --exclude='build' \
        --exclude='test-logs' \
        --exclude='test-artifacts' \
        -cf - . | (cd \"\$WORKDIR/primesieve-python\" && tar -xf -)
      cd \"\$WORKDIR/primesieve-python\"
      grep VERSION= /etc/os-release | head -1 > /tmp/os_version.txt
      g++ --version | head -1 > /tmp/gxx.txt
      python -m pip install --upgrade pip setuptools wheel
      python -m pip install '$numpy_requirement' pytest
      python -m pip install .
      cd /tmp
      python -c 'import numpy; print(numpy.__version__)'
      python -c 'import primesieve'
      python -c 'from primesieve import numpy as pnp; print(int(pnp.primes(10)[-1]))'
      cp -R \"\$WORKDIR/primesieve-python/tests\" /tmp/tests
      python -m pytest -q tests
      PYTHON_BIN=python \"\$WORKDIR/primesieve-python/tests/test_smoke_output.sh\"
      cat /tmp/os_version.txt
      cat /tmp/gxx.txt
    " >"$log_file" 2>&1; then
    progress "[$image] FAIL"
    record_result "$image" "$python_version" "$os_version" "$gxx" "FAIL" "docker run failed" "$log_file"
    return
  fi

  os_version="$(grep '^VERSION=' "$log_file" | tail -n 1 | cut -d= -f2- | tr -d '\"')"
  gxx="$(grep '^g++ ' "$log_file" | tail -n 1)"
  record_result "$image" "$python_version" "$os_version" "$gxx" "PASS" "ok" "$log_file"
  progress "[$image] PASS"
}

print_cases_for_status() {
  local requested_status="$1"
  local heading="$2"
  local item image python_version os_version gxx status detail log_file
  local printed=0

  for item in "${CASE_RESULTS[@]}"; do
    IFS='|' read -r image python_version os_version gxx status detail log_file <<<"$item"
    if [[ "$status" != "$requested_status" ]]; then
      continue
    fi
    if ((printed == 0)); then
      progress "$heading"
    fi
    printf '  - %s :: Python %s :: %s :: %s :: %s\n' \
      "$image" "$python_version" "${os_version:-unknown-os}" "${gxx:-unknown-g++}" "$log_file"
    printed=1
  done
}

print_summary() {
  printf '\n'
  progress "Legacy matrix finished: $PASSED_CASES passed, $FAILED_CASES failed, $TOTAL_CASES total"
  progress "Detailed summary written to $SUMMARY_FILE"
  print_cases_for_status "PASS" "Passed cases:"

  if ((FAILED_CASES == 0)); then
    progress "No errors were reported."
    return 0
  fi

  print_cases_for_status "FAIL" "Failed cases:"
  return 1
}

main() {
  local image

  preflight
  progress "Runtime warning: the recent clean unfiltered run on ${RECENT_FULL_RUN_DATE} took ${RECENT_FULL_RUN_DURATION}; budget about ${FULL_MATRIX_BUDGET} for the full matrix."
  for image in "${PYTHON_IMAGES[@]}"; do
    run_case "$image"
  done
  print_summary
}

main "$@"
