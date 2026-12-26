#!/usr/bin/env bash
# cl/formal/run-acl2-gate.sh
#
# Decoupled parallel ACL2 8.7 certification gate for `cl/formal/`.
# Uses Homebrew's installed ACL2 8.7 + pre-certified system books (`std/top`,
# `centaur/fty/top`, `arithmetic-5/top`) with incremental `.cert` caching.
# Strictly enforces ZERO `skip-proofs` and ZERO unauthorized `defttag`.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ACL2_BIN="${ACL2:-/opt/homebrew/bin/acl2}"
ACL2_BOOKS_DIR="${ACL2_SYSTEM_BOOKS:-/opt/homebrew/Cellar/acl2/8.7_9/libexec/books}"
CERT_PL="${ACL2_BOOKS_DIR}/build/cert.pl"

if [[ ! -x "${ACL2_BIN}" ]]; then
  echo "[FAIL] ACL2 executable not found at ${ACL2_BIN}" >&2
  exit 1
fi
if [[ ! -x "${CERT_PL}" ]]; then
  echo "[FAIL] ACL2 cert.pl not found at ${CERT_PL}" >&2
  exit 1
fi

export ACL2="${ACL2_BIN}"
export ACL2_SYSTEM_BOOKS="${ACL2_BOOKS_DIR}"

echo "=== Mandrill ACL2 8.7 Formal Verification Gate ==="
echo "ACL2:       ${ACL2}"
echo "Books root: ${ACL2_SYSTEM_BOOKS}"

# Static pre-flight: reject skip-proofs or trust tags across all formal books.
if grep -rnE '\((skip-proofs|skip-proofs-okp|defttag)\b' "${SCRIPT_DIR}" --include='*.lisp' --include='*.acl2'; then
  echo "[FAIL] Forbidden skip-proofs or defttag detected under ${SCRIPT_DIR}" >&2
  exit 1
fi

cd "${SCRIPT_DIR}"

BOOKS=("portcullis.cert")
for dir in kernels models; do
  if [[ -d "${dir}" ]]; then
    while IFS= read -r lisp_file; do
      BOOKS+=("${lisp_file%.lisp}.cert")
    done < <(find "${dir}" -maxdepth 1 -name '*.lisp' | sort)
  fi
done

JOBS="${ACL2_JOBS:-4}"
echo "Certifying ${#BOOKS[@]} book(s) with -j ${JOBS}: ${BOOKS[*]}"
"${CERT_PL}" -j "${JOBS}" "${BOOKS[@]}"
echo "[PASS] All ${#BOOKS[@]} ACL2 formal books certified cleanly (0 skip-proofs, 0 ttags)."
