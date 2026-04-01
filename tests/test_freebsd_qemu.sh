#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_DIR="${PRIMESIEVE_REPO:-$REPO_ROOT}"
FREEBSD_RELEASE="${FREEBSD_RELEASE:-15.0-RELEASE}"
FREEBSD_FS="${FREEBSD_FS:-ufs}"
MATRIX_PYTHON="${MATRIX_PYTHON:-3.11}"
VM_RAM_MB="${VM_RAM_MB:-2048}"
VM_CPUS="${VM_CPUS:-2}"
SSH_PORT="${SSH_PORT:-10022}"
CACHE_ROOT="${CACHE_ROOT:-$REPO_ROOT/test-artifacts/qemu-freebsd}"
LOG_ROOT="${LOG_ROOT:-$REPO_ROOT/test-logs/qemu-freebsd-test-$(date -u +%Y%m%dT%H%M%SZ)}"
BOOT_TIMEOUT_SECONDS="${BOOT_TIMEOUT_SECONDS:-240}"

ARCH="amd64"
BASE_URL="https://download.freebsd.org/releases/VM-IMAGES/${FREEBSD_RELEASE}/${ARCH}/Latest"
IMAGE_BASENAME="FreeBSD-${FREEBSD_RELEASE}-${ARCH}-BASIC-CLOUDINIT-${FREEBSD_FS}.qcow2"
IMAGE_ARCHIVE="${IMAGE_BASENAME}.xz"

CACHE_DIR="${CACHE_ROOT}/${FREEBSD_RELEASE}-${FREEBSD_FS}"
BASE_ARCHIVE_PATH="${CACHE_DIR}/${IMAGE_ARCHIVE}"
BASE_QCOW2_PATH="${CACHE_DIR}/${IMAGE_BASENAME}"
CHECKSUM_PATH="${CACHE_DIR}/CHECKSUM.SHA256"

RUN_ROOT="${LOG_ROOT}/${FREEBSD_RELEASE}-py${MATRIX_PYTHON}"
OVERLAY_PATH="${RUN_ROOT}/overlay.qcow2"
SEED_PATH="${RUN_ROOT}/seed.iso"
USER_DATA_PATH="${RUN_ROOT}/user-data"
META_DATA_PATH="${RUN_ROOT}/meta-data"
SSH_KEY_PATH="${RUN_ROOT}/id_ed25519"
KNOWN_HOSTS_PATH="${RUN_ROOT}/known_hosts"
PIDFILE_PATH="${RUN_ROOT}/qemu.pid"
SERIAL_LOG_PATH="${RUN_ROOT}/serial.log"
GUEST_SCRIPT_PATH="${RUN_ROOT}/guest-workflow.sh"
GUEST_LOG_PATH="${RUN_ROOT}/guest-workflow.log"
SUMMARY_PATH="${RUN_ROOT}/summary.txt"

QEMU_PID=""

timestamp() {
  date -u +"%Y-%m-%dT%H:%M:%SZ"
}

log() {
  printf '[qemu-freebsd-test][%s] %s\n' "$(timestamp)" "$*"
}

die() {
  printf '[qemu-freebsd-test][%s] ERROR: %s\n' "$(timestamp)" "$*" >&2
  exit 1
}

cleanup() {
  if [[ -n "${QEMU_PID}" ]] && kill -0 "${QEMU_PID}" 2>/dev/null; then
    log "Stopping QEMU pid ${QEMU_PID}"
    kill "${QEMU_PID}" 2>/dev/null || true
    sleep 2
    kill -9 "${QEMU_PID}" 2>/dev/null || true
  elif [[ -f "${PIDFILE_PATH}" ]]; then
    local pid
    pid="$(cat "${PIDFILE_PATH}" 2>/dev/null || true)"
    if [[ -n "${pid}" ]] && kill -0 "${pid}" 2>/dev/null; then
      log "Stopping QEMU pid ${pid}"
      kill "${pid}" 2>/dev/null || true
      sleep 2
      kill -9 "${pid}" 2>/dev/null || true
    fi
  fi
}

trap cleanup EXIT

require_tools() {
  local missing=()
  local tool

  for tool in qemu-system-x86_64 qemu-img curl xz sha256sum ssh ssh-keygen cloud-localds tar timeout; do
    if ! command -v "${tool}" >/dev/null 2>&1; then
      missing+=("${tool}")
    fi
  done

  if ((${#missing[@]} > 0)); then
    die "missing required tools: ${missing[*]}"
  fi

  [[ -d "${REPO_DIR}" ]] || die "repository directory not found: ${REPO_DIR}"
  [[ -f "${REPO_DIR}/setup.py" ]] || die "repository does not look like primesieve-python: missing ${REPO_DIR}/setup.py"
  [[ -e /dev/kvm ]] || die "/dev/kvm is not available"
}

prepare_paths() {
  mkdir -p "${CACHE_DIR}" "${RUN_ROOT}"
  rm -f "${OVERLAY_PATH}" "${SEED_PATH}" "${PIDFILE_PATH}" "${SERIAL_LOG_PATH}" "${GUEST_LOG_PATH}" "${SUMMARY_PATH}"
  : > "${KNOWN_HOSTS_PATH}"
}

download_image() {
  if [[ ! -f "${CHECKSUM_PATH}" ]]; then
    log "Downloading ${BASE_URL}/CHECKSUM.SHA256"
    curl -fL --retry 5 --retry-delay 2 -o "${CHECKSUM_PATH}" "${BASE_URL}/CHECKSUM.SHA256"
  fi

  if [[ ! -f "${BASE_ARCHIVE_PATH}" ]]; then
    log "Downloading ${BASE_URL}/${IMAGE_ARCHIVE}"
    curl -fL --retry 5 --retry-delay 2 -o "${BASE_ARCHIVE_PATH}" "${BASE_URL}/${IMAGE_ARCHIVE}"
  fi

  log "Verifying SHA256 for ${IMAGE_ARCHIVE}"
  awk -v image="${IMAGE_ARCHIVE}" '$2 == "(" image ")" { print $4 "  " image }' "${CHECKSUM_PATH}" > "${CACHE_DIR}/selected.sha256"
  [[ -s "${CACHE_DIR}/selected.sha256" ]] || die "checksum entry for ${IMAGE_ARCHIVE} not found"
  (cd "${CACHE_DIR}" && sha256sum -c "selected.sha256")

  if [[ ! -f "${BASE_QCOW2_PATH}" ]]; then
    log "Decompressing ${IMAGE_ARCHIVE}"
    xz -dk "${BASE_ARCHIVE_PATH}"
  fi
}

prepare_ssh_key() {
  if [[ ! -f "${SSH_KEY_PATH}" ]]; then
    log "Generating dedicated SSH key"
    ssh-keygen -q -t ed25519 -N "" -f "${SSH_KEY_PATH}"
  fi
}

write_seed_files() {
  local pubkey
  pubkey="$(cat "${SSH_KEY_PATH}.pub")"

  cat > "${USER_DATA_PATH}" <<EOF
#!/bin/sh
set -eu
umask 077
mkdir -p /root/.ssh
cat > /root/.ssh/authorized_keys <<'KEYEOF'
${pubkey}
KEYEOF
chmod 700 /root/.ssh
chmod 600 /root/.ssh/authorized_keys
sysrc sshd_enable=YES
if grep -Eq '^[#[:space:]]*PermitRootLogin' /etc/ssh/sshd_config; then
  sed -i '' -E 's/^[#[:space:]]*PermitRootLogin.*/PermitRootLogin yes/' /etc/ssh/sshd_config
else
  echo 'PermitRootLogin yes' >> /etc/ssh/sshd_config
fi
if grep -Eq '^[#[:space:]]*PasswordAuthentication' /etc/ssh/sshd_config; then
  sed -i '' -E 's/^[#[:space:]]*PasswordAuthentication.*/PasswordAuthentication no/' /etc/ssh/sshd_config
else
  echo 'PasswordAuthentication no' >> /etc/ssh/sshd_config
fi
service sshd restart || service sshd onerestart || true
echo 'seed-finished $(timestamp)' > /var/tmp/qemu-seed.done
EOF

  cat > "${META_DATA_PATH}" <<EOF
instance-id: qemu-test-${FREEBSD_RELEASE}-${FREEBSD_FS}-$(date -u +%Y%m%dT%H%M%SZ)
local-hostname: freebsd-test-${FREEBSD_RELEASE,,}-${FREEBSD_FS}
EOF

  log "Creating NoCloud seed ISO"
  cloud-localds -f iso "${SEED_PATH}" "${USER_DATA_PATH}" "${META_DATA_PATH}"
}

create_overlay() {
  log "Creating qcow2 overlay"
  qemu-img create -f qcow2 -F qcow2 -b "${BASE_QCOW2_PATH}" "${OVERLAY_PATH}" >/dev/null
}

start_vm() {
  log "Starting headless QEMU/KVM on ssh port ${SSH_PORT}"
  qemu-system-x86_64 \
    -name "freebsd-test-${FREEBSD_RELEASE}-${FREEBSD_FS}-py${MATRIX_PYTHON}" \
    -machine q35,accel=kvm \
    -cpu host \
    -smp "${VM_CPUS}" \
    -m "${VM_RAM_MB}" \
    -display none \
    -serial "file:${SERIAL_LOG_PATH}" \
    -monitor none \
    -daemonize \
    -pidfile "${PIDFILE_PATH}" \
    -drive "if=virtio,format=qcow2,file=${OVERLAY_PATH}" \
    -drive "media=cdrom,format=raw,file=${SEED_PATH},readonly=on" \
    -netdev "user,id=net0,hostfwd=tcp:127.0.0.1:${SSH_PORT}-:22" \
    -device virtio-net-pci,netdev=net0

  QEMU_PID="$(cat "${PIDFILE_PATH}")"
}

ssh_cmd_base() {
  printf '%s\0' \
    ssh \
    -T \
    -i "${SSH_KEY_PATH}" \
    -o BatchMode=yes \
    -o IdentitiesOnly=yes \
    -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile="${KNOWN_HOSTS_PATH}" \
    -o ConnectTimeout=5 \
    -p "${SSH_PORT}" \
    root@127.0.0.1
}

wait_for_ssh() {
  local deadline
  local -a ssh_cmd

  mapfile -d '' -t ssh_cmd < <(ssh_cmd_base)

  deadline=$((SECONDS + BOOT_TIMEOUT_SECONDS))
  while ((SECONDS < deadline)); do
    if ! kill -0 "${QEMU_PID}" 2>/dev/null; then
      die "QEMU exited before SSH became ready; see ${SERIAL_LOG_PATH}"
    fi

    if "${ssh_cmd[@]}" "test -f /var/tmp/qemu-seed.done" >/dev/null 2>&1; then
      return 0
    fi

    sleep 5
  done

  die "timed out waiting for SSH and seed completion; see ${SERIAL_LOG_PATH}"
}

write_guest_script() {
  cat > "${GUEST_SCRIPT_PATH}" <<EOF
#!/bin/sh

set -eu
export PATH="/usr/local/bin:/usr/local/sbin:/usr/bin:/bin:/usr/sbin:/sbin"

progress() {
  printf '[guest][freebsd][python-%s][%s] %s\n' \
    "${MATRIX_PYTHON}" \
    "\$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date)" \
    "\$*"
}

fail() {
  progress "ERROR: \$*"
  exit 1
}

install_freebsd_packages() {
  progress "Installing FreeBSD build prerequisites"
  env ASSUME_ALWAYS_YES=yes pkg bootstrap -f || true
  env ASSUME_ALWAYS_YES=yes pkg update -f
  env ASSUME_ALWAYS_YES=yes pkg install -y \
    bash \
    bzip2 \
    ca_root_nss \
    cmake \
    curl \
    git \
    gmake \
    gtar \
    libffi \
    ninja \
    openssl \
    pkgconf \
    readline \
    sqlite3 || fail "failed to install FreeBSD dependencies"
  export SSL_CERT_FILE="/usr/local/share/certs/ca-root-nss.crt"
}

pkg_has() {
  pkg search -q -e "\$1" >/dev/null 2>&1
}

python_numpy_requirement() {
  case "${MATRIX_PYTHON}" in
    3.9|3.10)
      printf '%s\n' 'numpy<2'
      ;;
    *)
      printf '%s\n' 'numpy'
      ;;
  esac
}

install_python_from_pkg() {
  PYTHON_PKG="python\$(printf '%s' "${MATRIX_PYTHON}" | tr -d .)"
  PYTHON_MODULE_PKG="py\$(printf '%s' "${MATRIX_PYTHON}" | tr -d .)"
  USE_SYSTEM_SITE_PACKAGES=no

  progress "Installing Python ${MATRIX_PYTHON} interpreter from FreeBSD packages"
  env ASSUME_ALWAYS_YES=yes pkg install -y "\${PYTHON_PKG}" || return 1

  if pkg_has "\${PYTHON_MODULE_PKG}-numpy"; then
    progress "Installing \${PYTHON_MODULE_PKG}-numpy from FreeBSD packages"
    env ASSUME_ALWAYS_YES=yes pkg install -y "\${PYTHON_MODULE_PKG}-numpy" || fail "failed to install \${PYTHON_MODULE_PKG}-numpy"
    USE_SYSTEM_SITE_PACKAGES=yes
  else
    progress "\${PYTHON_MODULE_PKG}-numpy is not available in this repository; will use pip inside the venv"
  fi

  export PYTHON_PKG PYTHON_MODULE_PKG USE_SYSTEM_SITE_PACKAGES
  return 0
}

latest_python_patch_release() {
  PYTHON_SOURCE_VERSION="\$(curl -fsSL https://www.python.org/ftp/python/ \
    | tr '\"' '\n' \
    | awk -v prefix='${MATRIX_PYTHON}.' 'index(\$0, prefix) == 1 && \$0 ~ /^[0-9]+\.[0-9]+\.[0-9]+\/$/ { sub(/\/$/, "", \$0); print \$0 }' \
    | sort -t. -k1,1n -k2,2n -k3,3n \
    | tail -n 1)"
  [ -n "\$PYTHON_SOURCE_VERSION" ] || fail "could not determine a CPython source release for ${MATRIX_PYTHON}"
  export PYTHON_SOURCE_VERSION
}

install_python_from_source() {
  latest_python_patch_release

  PYTHON_PREFIX="/opt/python/${MATRIX_PYTHON}"
  PYTHON_SOURCE_DIR="/var/tmp/Python-\${PYTHON_SOURCE_VERSION}"
  PYTHON_SOURCE_ARCHIVE="/var/tmp/Python-\${PYTHON_SOURCE_VERSION}.tgz"
  USE_SYSTEM_SITE_PACKAGES=no

  progress "Building CPython \${PYTHON_SOURCE_VERSION} from source for Python ${MATRIX_PYTHON}"
  rm -rf "\$PYTHON_PREFIX" "\$PYTHON_SOURCE_DIR" "\$PYTHON_SOURCE_ARCHIVE"
  curl -fL -o "\$PYTHON_SOURCE_ARCHIVE" "https://www.python.org/ftp/python/\${PYTHON_SOURCE_VERSION}/Python-\${PYTHON_SOURCE_VERSION}.tgz" || fail "failed to download CPython \${PYTHON_SOURCE_VERSION}"
  tar -xf "\$PYTHON_SOURCE_ARCHIVE" -C /var/tmp || fail "failed to extract CPython \${PYTHON_SOURCE_VERSION}"

  if ! (
    cd "\$PYTHON_SOURCE_DIR" && \
    env CPPFLAGS="-I/usr/local/include" LDFLAGS="-L/usr/local/lib" ./configure \
      --prefix="\$PYTHON_PREFIX" \
      --with-openssl=/usr/local \
      --with-ensurepip=upgrade > /var/tmp/python-configure.log 2>&1 && \
    gmake -j2 > /var/tmp/python-build.log 2>&1 && \
    gmake install > /var/tmp/python-install.log 2>&1
  ); then
    progress "CPython source build failed; showing recent build logs"
    tail -n 40 /var/tmp/python-configure.log 2>/dev/null || true
    tail -n 40 /var/tmp/python-build.log 2>/dev/null || true
    tail -n 40 /var/tmp/python-install.log 2>/dev/null || true
    fail "failed to build Python ${MATRIX_PYTHON} from source"
  fi

  export PYTHON_PREFIX USE_SYSTEM_SITE_PACKAGES
}

install_python() {
  if ! install_python_from_pkg; then
    progress "FreeBSD packages do not provide a usable Python ${MATRIX_PYTHON} stack; falling back to CPython source build"
    install_python_from_source
  fi

  PYTHON_BIN="\$(command -v "python${MATRIX_PYTHON}" || true)"
  if [ -z "\$PYTHON_BIN" ] && [ -n "\${PYTHON_PREFIX:-}" ] && [ -x "\${PYTHON_PREFIX}/bin/python${MATRIX_PYTHON}" ]; then
    PYTHON_BIN="\${PYTHON_PREFIX}/bin/python${MATRIX_PYTHON}"
  fi
  if [ -z "\$PYTHON_BIN" ] && [ -x "/usr/local/bin/python${MATRIX_PYTHON}" ]; then
    PYTHON_BIN="/usr/local/bin/python${MATRIX_PYTHON}"
  fi
  [ -n "\$PYTHON_BIN" ] || fail "python${MATRIX_PYTHON} was not found in PATH after install"
  [ -x "\$PYTHON_BIN" ] || fail "python binary missing after install: \$PYTHON_BIN"
  export PYTHON_BIN
  "\$PYTHON_BIN" -m ensurepip --upgrade >/dev/null 2>&1 || true
  PYTHON_VERSION="\$("\$PYTHON_BIN" -V 2>&1)" || fail "failed to query Python version"
  progress "Using \$PYTHON_VERSION"
}

prepare_workspace() {
  progress "Preparing workspace"
  cd /root/primesieve-qemu-work/primesieve-python
}

run_validation() {
  if [ "\${USE_SYSTEM_SITE_PACKAGES:-no}" = "yes" ]; then
    progress "Creating virtual environment with system site-packages"
    "\$PYTHON_BIN" -m venv --system-site-packages .venv || fail "failed to create venv"
  else
    progress "Creating isolated virtual environment"
    "\$PYTHON_BIN" -m venv .venv || fail "failed to create venv"
  fi

  progress "Upgrading pip/setuptools/wheel/Cython and installing pytest in the venv"
  . .venv/bin/activate
  python -m ensurepip --upgrade >/dev/null 2>&1 || true
  python -m pip install --upgrade pip setuptools wheel "cython>=3,<4" pytest || fail "failed to prepare venv tooling"

  if ! python -c 'import numpy' >/dev/null 2>&1; then
    NUMPY_REQUIREMENT="\$(python_numpy_requirement)"
    progress "Installing \${NUMPY_REQUIREMENT} in the venv"
    python -m pip install "\${NUMPY_REQUIREMENT}" || fail "failed to install \${NUMPY_REQUIREMENT}"
  fi

  progress "Building primesieve extensions in place"
  python setup.py build_ext --inplace || fail "setup.py build_ext --inplace failed"

  progress "Running pytest"
  python -m pytest -q || fail "pytest failed"

  progress "Running smoke tests"
  PYTHON_BIN=python ./tests/test_smoke_output.sh || fail "smoke test failed"
}

progress "Starting in-guest workflow"
install_freebsd_packages
install_python
prepare_workspace
run_validation
progress "Completed successfully"
EOF
}

copy_repo_to_guest() {
  local -a ssh_cmd

  mapfile -d '' -t ssh_cmd < <(ssh_cmd_base)

  log "Copying source tree into the guest"
  "${ssh_cmd[@]}" "rm -rf /root/primesieve-qemu-work && mkdir -p /root/primesieve-qemu-work/primesieve-python"
  tar \
    --exclude='.git' \
    --exclude='.venv*' \
    --exclude='build' \
    --exclude='test-logs' \
    --exclude='test-artifacts' \
    -C "${REPO_DIR}" \
    -cf - . | "${ssh_cmd[@]}" "cd /root/primesieve-qemu-work/primesieve-python && tar -xf -"
}

run_guest_workflow() {
  local -a ssh_cmd

  mapfile -d '' -t ssh_cmd < <(ssh_cmd_base)

  write_guest_script
  copy_repo_to_guest

  log "Running guest workflow"
  if ! "${ssh_cmd[@]}" sh -s < "${GUEST_SCRIPT_PATH}" | tee "${GUEST_LOG_PATH}"; then
    die "guest workflow failed; see ${GUEST_LOG_PATH}"
  fi
}

shutdown_guest() {
  local -a ssh_cmd

  mapfile -d '' -t ssh_cmd < <(ssh_cmd_base)

  log "Requesting clean guest shutdown"
  "${ssh_cmd[@]}" "shutdown -p now" >/dev/null 2>&1 || true
  timeout 60 bash -lc "while kill -0 '${QEMU_PID}' 2>/dev/null; do sleep 2; done" || true
}

write_summary() {
  cat > "${SUMMARY_PATH}" <<EOF
release=${FREEBSD_RELEASE}
filesystem=${FREEBSD_FS}
python=${MATRIX_PYTHON}
ssh_port=${SSH_PORT}
repo_dir=${REPO_DIR}
run_root=${RUN_ROOT}
serial_log=${SERIAL_LOG_PATH}
guest_log=${GUEST_LOG_PATH}
completed_at=$(timestamp)
EOF
}

main() {
  require_tools
  prepare_paths
  download_image
  prepare_ssh_key
  write_seed_files
  create_overlay
  start_vm
  wait_for_ssh
  run_guest_workflow
  shutdown_guest
  write_summary
  log "QEMU FreeBSD test completed successfully"
  log "Artifacts written under ${RUN_ROOT}"
}

main "$@"
