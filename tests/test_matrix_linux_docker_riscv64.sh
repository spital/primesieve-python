#!/usr/bin/env bash

# Full run note:
# This matrix uses official Python Docker images under --platform=linux/riscv64.
# On an amd64 host it may run via emulation. A recent clean unfiltered run
# logged in test_matrix_linux_docker_riscv64.sh.out took 31m13s, so budget
# about 40 minutes for the full matrix.
#
# Dependency note:
# RISCV64 uses a dedicated Python package index for pip-installed build/runtime
# dependencies to avoid expensive source builds of large packages.

set -u
set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_DIR="${PRIMESIEVE_REPO:-$REPO_ROOT}"
LOG_ROOT="${MATRIX_LOG_DIR:-$REPO_ROOT/test-logs/docker-python-riscv64-matrix-$(date -u +%Y%m%dT%H%M%SZ)}"
SUMMARY_FILE="$LOG_ROOT/matrix-summary.tsv"
PIP_INDEX_URL_VALUE="${PIP_INDEX_URL_OVERRIDE:-https://gitlab.com/api/v4/projects/56254198/packages/pypi/simple}"

PYTHON_IMAGES=(python:3.9 python:3.10 python:3.11 python:3.12 python:3.13 python:3.14)
RECENT_FULL_RUN_DURATION="31m13s"
RECENT_FULL_RUN_DATE="2026-03-09"
FULL_MATRIX_BUDGET="40 minutes"

CASE_RESULTS=()
TOTAL_CASES=0
PASSED_CASES=0
FAILED_CASES=0

timestamp() {
  date -u +"%Y-%m-%dT%H:%M:%SZ"
}

progress() {
  printf '[riscv64-matrix][%s] %s\n' "$(timestamp)" "$*"
}

die() {
  printf '[riscv64-matrix][%s] ERROR: %s\n' "$(timestamp)" "$*" >&2
  exit 1
}

preflight() {
  command -v docker >/dev/null 2>&1 || die "docker is required but was not found in PATH"
  docker info >/dev/null 2>&1 || die "docker daemon is not reachable for the current user"
  [[ -d "$REPO_DIR" ]] || die "repository directory not found: $REPO_DIR"
  [[ -f "$REPO_DIR/setup.py" ]] || die "repository does not look like primesieve-python: missing $REPO_DIR/setup.py"
  mkdir -p "$LOG_ROOT"
  printf 'image\tpython\tarch\tos_version\tgxx\tstatus\tdetail\tlog_file\n' >"$SUMMARY_FILE"
}

record_result() {
  local image="$1"
  local python_version="$2"
  local arch="$3"
  local os_version="$4"
  local gxx="$5"
  local status="$6"
  local detail="$7"
  local log_file="$8"

  CASE_RESULTS+=("${image}|${python_version}|${arch}|${os_version}|${gxx}|${status}|${detail}|${log_file}")
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$image" "$python_version" "$arch" "$os_version" "$gxx" "$status" "$detail" "$log_file" >>"$SUMMARY_FILE"

  if [[ "$status" == "PASS" ]]; then
    PASSED_CASES=$((PASSED_CASES + 1))
  else
    FAILED_CASES=$((FAILED_CASES + 1))
  fi
}

run_case() {
  local image="$1"
  local python_version="${image#python:}"
  local log_file="$LOG_ROOT/${image//:/-}.log"
  local arch=""
  local os_version=""
  local gxx=""

  TOTAL_CASES=$((TOTAL_CASES + 1))
  : >"$log_file"

  progress "[$image] Running RISCV64 Docker workflow"
  if ! docker run --rm \
    --platform=linux/riscv64 \
    -v "$REPO_DIR:/src:ro" \
    "$image" \
    bash -lc "
      set -euo pipefail
      export PIP_INDEX_URL='$PIP_INDEX_URL_VALUE'
      WORKDIR=/tmp/primesieve-riscv64-matrix-work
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
      uname -m > /tmp/arch.txt
      grep VERSION= /etc/os-release | head -1 > /tmp/os_version.txt
      g++ --version | head -1 > /tmp/gxx.txt
      python -m pip install --upgrade pip setuptools wheel pytest 'Cython>=3' 'numpy>=2,<3'
      python -m pip install .
      cd /tmp
      python -c 'import numpy; print(numpy.__version__)'
      python -c 'import primesieve'
      python -c 'from primesieve import numpy as pnp; print(int(pnp.primes(10)[-1]))'
      cp -R \"\$WORKDIR/primesieve-python/tests\" /tmp/tests
      python -m pytest -q tests
      PYTHON_BIN=python \"\$WORKDIR/primesieve-python/tests/test_smoke_output.sh\"
      cat /tmp/arch.txt
      cat /tmp/os_version.txt
      cat /tmp/gxx.txt
    " >"$log_file" 2>&1; then
    progress "[$image] FAIL"
    record_result "$image" "$python_version" "$arch" "$os_version" "$gxx" "FAIL" "docker run failed" "$log_file"
    return
  fi

  arch="$(grep '^riscv64$' "$log_file" | tail -n 1 || true)"
  os_version="$(grep '^VERSION=' "$log_file" | tail -n 1 | cut -d= -f2- | tr -d '\"')"
  gxx="$(grep '^g++ ' "$log_file" | tail -n 1)"
  record_result "$image" "$python_version" "$arch" "$os_version" "$gxx" "PASS" "ok" "$log_file"
  progress "[$image] PASS"
}

print_cases_for_status() {
  local requested_status="$1"
  local heading="$2"
  local item image python_version arch os_version gxx status detail log_file
  local printed=0

  for item in "${CASE_RESULTS[@]}"; do
    IFS='|' read -r image python_version arch os_version gxx status detail log_file <<<"$item"
    if [[ "$status" != "$requested_status" ]]; then
      continue
    fi
    if ((printed == 0)); then
      progress "$heading"
    fi
    printf '  - %s :: Python %s :: %s :: %s :: %s :: %s\n' \
      "$image" "$python_version" "${arch:-unknown-arch}" "${os_version:-unknown-os}" "${gxx:-unknown-g++}" "$log_file"
    printed=1
  done
}

print_summary() {
  printf '\n'
  progress "RISCV64 matrix finished: $PASSED_CASES passed, $FAILED_CASES failed, $TOTAL_CASES total"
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
