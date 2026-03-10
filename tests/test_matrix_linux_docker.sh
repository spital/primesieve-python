#!/usr/bin/env bash

# Full run note:
# This matrix covers 12 Linux images x 6 Python versions = 72 cases.
# A recent clean unfiltered run logged in test_matrix_linux_docker.sh.out took
# 1h08m10s, so budget about 75 minutes for the full matrix.

set -u
set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_DIR="${PRIMESIEVE_REPO:-$REPO_ROOT}"
LOG_ROOT="${MATRIX_LOG_DIR:-$REPO_ROOT/test-logs/docker-python-matrix-$(date -u +%Y%m%dT%H%M%SZ)}"
INNER_SCRIPT="$LOG_ROOT/container-matrix-runner.sh"
SUMMARY_FILE="$LOG_ROOT/matrix-summary.tsv"

PYTHON_VERSIONS=(3.9 3.10 3.11 3.12 3.13 3.14)
IMAGE_SPECS=(
  "debian12|debian:12|debian|/bin/sh"
  "debian13|debian:13|debian|/bin/sh"
  "fedora42|fedora:42|fedora|/bin/sh"
  "fedora43|fedora:43|fedora|/bin/sh"
  "ubi9|registry.access.redhat.com/ubi9/ubi:latest|rhel|/bin/sh"
  "ubi10|registry.access.redhat.com/ubi10/ubi:latest|rhel|/bin/sh"
  "rocky9|rockylinux/rockylinux:9|rhel|/bin/sh"
  "rocky10|rockylinux/rockylinux:10|rhel|/bin/sh"
  "ubuntu20.04|ubuntu:20.04|debian|/bin/sh"
  "ubuntu22.04|ubuntu:22.04|debian|/bin/sh"
  "ubuntu24.04|ubuntu:24.04|debian|/bin/sh"
  "ubuntu25.10|ubuntu:25.10|debian|/bin/sh"
)
RECENT_FULL_RUN_DURATION="1h08m10s"
RECENT_FULL_RUN_DATE="2026-03-10"
FULL_MATRIX_BUDGET="75 minutes"

CASE_RESULTS=()
TOTAL_CASES=0
PASSED_CASES=0
FAILED_CASES=0

timestamp() {
  date -u +"%Y-%m-%dT%H:%M:%SZ"
}

progress() {
  printf '[host][%s] %s\n' "$(timestamp)" "$*"
}

die() {
  printf '[host][%s] ERROR: %s\n' "$(timestamp)" "$*" >&2
  exit 1
}

preflight() {
  command -v docker >/dev/null 2>&1 || die "docker is required but was not found in PATH"
  docker info >/dev/null 2>&1 || die "docker daemon is not reachable for the current user"
  [[ -d "$REPO_DIR" ]] || die "repository directory not found: $REPO_DIR"
  [[ -f "$REPO_DIR/setup.py" ]] || die "repository does not look like primesieve-python: missing $REPO_DIR/setup.py"
  mkdir -p "$LOG_ROOT"
  printf 'case_id\tstatus\tdetail\tlog_file\n' >"$SUMMARY_FILE"
}

write_inner_script() {
  cat >"$INNER_SCRIPT" <<'INNER_EOF'
#!/bin/sh

set -eu

progress() {
  printf '[container][%s][python-%s][%s] %s\n' \
    "${DISTRO_ID:-unknown}" \
    "${MATRIX_PYTHON:-unknown}" \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date)" \
    "$*"
}

fail() {
  progress "ERROR: $*"
  exit 1
}

install_debian_packages() {
  progress "Installing Debian/Ubuntu build prerequisites"
  apt-get update
  DEBIAN_FRONTEND=noninteractive apt-get install -y \
    bash \
    build-essential \
    bzip2 \
    ca-certificates \
    curl \
    file \
    git \
    gzip \
    libbz2-dev \
    libffi-dev \
    liblzma-dev \
    libreadline-dev \
    libsqlite3-dev \
    libssl-dev \
    patch \
    pkg-config \
    tar \
    tk-dev \
    uuid-dev \
    xz-utils \
    zlib1g-dev
}

install_rpm_packages() {
  progress "Installing Fedora/RHEL/Rocky build prerequisites"
  PKG_TOOL=""
  if command -v dnf >/dev/null 2>&1; then
    PKG_TOOL="dnf"
  elif command -v microdnf >/dev/null 2>&1; then
    PKG_TOOL="microdnf"
  elif command -v yum >/dev/null 2>&1; then
    PKG_TOOL="yum"
  else
    fail "no supported RPM package manager found"
  fi

  "$PKG_TOOL" -y install \
    bash \
    bzip2 \
    bzip2-devel \
    ca-certificates \
    diffutils \
    file \
    findutils \
    gcc-c++ \
    git \
    gzip \
    libffi-devel \
    make \
    openssl-devel \
    patch \
    pkgconf-pkg-config \
    sqlite-devel \
    tar \
    tk-devel \
    which \
    xz \
    xz-devel \
    zlib-devel || fail "failed to install RPM dependencies"

  if ! command -v curl >/dev/null 2>&1; then
    "$PKG_TOOL" -y install curl-minimal curl || fail "failed to install a curl implementation"
  fi

  if rpm -q readline-devel >/dev/null 2>&1; then
    progress "readline-devel is already installed"
  else
    progress "readline-devel is unavailable in this image; continuing without it"
  fi
}

install_base_packages() {
  case "$DISTRO_FAMILY" in
    debian)
      install_debian_packages
      ;;
    fedora|rhel)
      install_rpm_packages
      ;;
    *)
      fail "unsupported distro family: $DISTRO_FAMILY"
      ;;
  esac
}

install_mise() {
  progress "Installing mise with curl https://mise.run | sh"
  export HOME="${HOME:-/root}"
  export MISE_YES=1
  curl https://mise.run | sh
  export PATH="$HOME/.local/bin:$PATH"
  command -v mise >/dev/null 2>&1 || fail "mise was not installed into PATH"
}

install_python() {
  progress "Installing Python ${MATRIX_PYTHON} with mise"
  mise install "python@${MATRIX_PYTHON}" || fail "mise failed to install python@${MATRIX_PYTHON}"
  PYTHON_BIN="$(mise where "python@${MATRIX_PYTHON}")/bin/python"
  [ -x "$PYTHON_BIN" ] || fail "python binary missing after mise install: $PYTHON_BIN"
  export PYTHON_BIN
  progress "Using $("$PYTHON_BIN" -V 2>&1)"
}

prepare_workspace() {
  progress "Copying mounted source tree into a writable temp directory"
  WORKDIR="/tmp/primesieve-matrix-work"
  rm -rf "$WORKDIR"
  mkdir -p "$WORKDIR/primesieve-python"
  (cd /src && tar \
    --exclude='.git' \
    --exclude='.venv*' \
    --exclude='build' \
    --exclude='test-logs' \
    --exclude='test-artifacts' \
    -cf - .) | (cd "$WORKDIR/primesieve-python" && tar -xf -)
  cd "$WORKDIR/primesieve-python"
}

run_validation() {
  progress "Creating virtual environment"
  "$PYTHON_BIN" -m venv .venv || fail "failed to create venv"

  progress "Installing Python-side dependencies"
  . .venv/bin/activate
  python -m pip install --upgrade pip setuptools wheel || fail "failed to upgrade pip/setuptools/wheel"
  python -m pip install \
    "numpy>=2,<3" \
    cython \
    pytest || fail "failed to install numpy/cython/pytest"

  progress "Building primesieve extensions in place"
  python setup.py build_ext --inplace || fail "setup.py build_ext --inplace failed"

  progress "Running pytest"
  python -m pytest -q || fail "pytest failed"

  progress "Running smoke tests"
  PYTHON_BIN=python ./tests/test_smoke_output.sh || fail "smoke test failed"
}

progress "Starting in-container workflow"
install_base_packages
install_mise
install_python
prepare_workspace
run_validation
progress "Completed successfully"
INNER_EOF
}

match_filter() {
  local value="$1"
  local filter="${2:-}"
  if [[ -z "$filter" ]]; then
    return 0
  fi
  [[ "$value" =~ $filter ]]
}

record_result() {
  local case_id="$1"
  local status="$2"
  local detail="$3"
  local log_file="$4"

  CASE_RESULTS+=("${case_id}|${status}|${detail}|${log_file}")
  printf '%s\t%s\t%s\t%s\n' "$case_id" "$status" "$detail" "$log_file" >>"$SUMMARY_FILE"

  if [[ "$status" == "PASS" ]]; then
    PASSED_CASES=$((PASSED_CASES + 1))
  else
    FAILED_CASES=$((FAILED_CASES + 1))
  fi
}

run_case() {
  local distro_id="$1"
  local image="$2"
  local family="$3"
  local shell_path="$4"
  local pyver="$5"
  local case_id="${distro_id}-py${pyver}"
  local log_file="$LOG_ROOT/${case_id}.log"

  TOTAL_CASES=$((TOTAL_CASES + 1))
  : >"$log_file"

  progress "[$case_id] Pulling image $image"
  if ! docker pull "$image" >>"$log_file" 2>&1; then
    progress "[$case_id] FAILED during docker pull"
    record_result "$case_id" "FAIL" "docker pull failed" "$log_file"
    return
  fi

  progress "[$case_id] Running container workflow"
  if ! docker run --rm \
    -e DISTRO_ID="$distro_id" \
    -e DISTRO_FAMILY="$family" \
    -e MATRIX_PYTHON="$pyver" \
    -v "$REPO_DIR:/src:ro" \
    -v "$INNER_SCRIPT:/runner/container-matrix-runner.sh:ro" \
    "$image" \
    "$shell_path" /runner/container-matrix-runner.sh >>"$log_file" 2>&1; then
    progress "[$case_id] FAILED during container run"
    record_result "$case_id" "FAIL" "docker run failed" "$log_file"
    return
  fi

  record_result "$case_id" "PASS" "ok" "$log_file"
  progress "[$case_id] PASS"
}

print_cases_for_status() {
  local requested_status="$1"
  local heading="$2"
  local item case_id status detail log_file
  local printed=0

  for item in "${CASE_RESULTS[@]}"; do
    IFS='|' read -r case_id status detail log_file <<<"$item"
    if [[ "$status" != "$requested_status" ]]; then
      continue
    fi
    if ((printed == 0)); then
      progress "$heading"
    fi
    printf '  - %s :: %s :: %s\n' "$case_id" "$detail" "$log_file"
    printed=1
  done
}

print_summary() {
  printf '\n'
  progress "Matrix finished: $PASSED_CASES passed, $FAILED_CASES failed, $TOTAL_CASES total"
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
  local image_filter="${MATRIX_ONLY_IMAGES_REGEX:-}"
  local python_filter="${MATRIX_ONLY_PYTHONS_REGEX:-}"
  local spec distro_id image family shell_path pyver

  preflight
  write_inner_script

  progress "Logs will be written under $LOG_ROOT"
  progress "Source repository: $REPO_DIR"
  progress "Runtime warning: the recent clean unfiltered run on ${RECENT_FULL_RUN_DATE} took ${RECENT_FULL_RUN_DURATION}; budget about ${FULL_MATRIX_BUDGET} for the full matrix."
  progress "Images filter regex: ${image_filter:-<none>}"
  progress "Python filter regex: ${python_filter:-<none>}"
  progress "Note: FreeBSD images were removed from this Docker matrix and should be tested separately in a VM."

  for spec in "${IMAGE_SPECS[@]}"; do
    IFS='|' read -r distro_id image family shell_path <<<"$spec"
    if ! match_filter "$distro_id" "$image_filter"; then
      progress "Skipping image $distro_id because it does not match MATRIX_ONLY_IMAGES_REGEX"
      continue
    fi

    for pyver in "${PYTHON_VERSIONS[@]}"; do
      if ! match_filter "$pyver" "$python_filter"; then
        progress "Skipping python $pyver because it does not match MATRIX_ONLY_PYTHONS_REGEX"
        continue
      fi
      run_case "$distro_id" "$image" "$family" "$shell_path" "$pyver"
    done
  done

  print_summary
}

main "$@"
