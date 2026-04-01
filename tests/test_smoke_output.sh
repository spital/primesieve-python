#!/usr/bin/env bash

set -euo pipefail

EXPECTED_LINES=664579
EXPECTED_SHA256=36d6197802bc3b635b43b31cd6a2583f7cf8f5badff7992f3693c5102beefd14
OUTPUT_FILE="${TMPDIR:-/tmp}/p1e7"
PYTHON_BIN="${PYTHON_BIN:-python}"

timestamp() {
  date -u +"%Y-%m-%dT%H:%M:%SZ"
}

progress() {
  printf '[primesieve-smoke2][%s] %s\n' "$(timestamp)" "$*"
}

die() {
  progress "ERROR: $*"
  exit 1
}

command -v "$PYTHON_BIN" >/dev/null 2>&1 || die "python interpreter not found: $PYTHON_BIN"
command -v sha256sum >/dev/null 2>&1 || die "sha256sum is required"
command -v wc >/dev/null 2>&1 || die "wc is required"

progress "Using $("$PYTHON_BIN" -V 2>&1)"
progress "Writing primes output to $OUTPUT_FILE"

"$PYTHON_BIN" -c "import primesieve; primesieve.print_primes(1e7)" >"$OUTPUT_FILE"

line_count="$(wc -l <"$OUTPUT_FILE" | tr -d '[:space:]')"
sha256="$(sha256sum "$OUTPUT_FILE" | awk '{print $1}')"

progress "Observed line count: $line_count"
progress "Observed sha256: $sha256"

[[ "$line_count" == "$EXPECTED_LINES" ]] || die "expected $EXPECTED_LINES lines, got $line_count"
[[ "$sha256" == "$EXPECTED_SHA256" ]] || die "expected sha256 $EXPECTED_SHA256, got $sha256"

progress "Smoke test passed"
