#!/bin/bash
# Tests setup-ssh-access.sh and setup-firewall.sh with a stubbed sudo.
# Run: bash tests/test-ssh-firewall-setup.sh

# sudo is a PATH stub that runs nothing real, except tee under the mktemp dir.

# SSHD_CONF_DIR, ADMIN_HOME and HOME point under the mktemp dir too.

set -uo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SERVER_DIR="${TESTS_DIR}/../scripts/server"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/ssh-fw-test.XXXXXX")"
trap '/bin/rm -rf "${WORK}"' EXIT

PASS=0
FAIL=0

# --- stubs ---

mkdir -p "${WORK}/bin" "${WORK}/scripts/server" "${WORK}/scripts/config"
# The scripts resolve config as <script dir>/../config/config.conf.
cp "${SERVER_DIR}/setup-ssh-access.sh" "${SERVER_DIR}/setup-firewall.sh" "${WORK}/scripts/server/"
echo 'SERVER_NAME=testhost' >"${WORK}/scripts/config/config.conf"

# sudo stub: log each call, skip -p <prompt>, run tee only under STUB_ALLOWED_DIR.

# Any other command exits 98 so the test notices it.
cat >"${WORK}/bin/sudo" <<'STUB'
#!/bin/bash
if [[ "$1" == "-p" ]]; then shift 2; fi
echo "$*" >>"${STUB_DIR}/sudo.calls"
case "$1" in
  systemsetup) echo "Remote Login: On"; exit 0 ;;
  /usr/libexec/ApplicationFirewall/socketfilterfw) exit 0 ;;
  tee)
    [[ "${STUB_TEE_FAIL:-0}" == 1 ]] && exit 1
    case "$2" in
      "${STUB_ALLOWED_DIR}"/*) exec /usr/bin/tee "$2" ;;
      *) echo "tee outside allowed dir: $2" >>"${STUB_DIR}/sudo.violations"; exit 99 ;;
    esac
    ;;
  *) echo "unexpected: $*" >>"${STUB_DIR}/sudo.violations"; exit 98 ;;
esac
STUB
chmod +x "${WORK}/bin/sudo"

# --- helpers ---

# new_case: fresh state dir, home with .ssh, empty sshd_config.d.
new_case() {
  CASE_DIR="${WORK}/case.$1"
  mkdir -p "${CASE_DIR}/home/.ssh" "${CASE_DIR}/sshd_config.d" "${CASE_DIR}/stub"
  : >"${CASE_DIR}/stub/sudo.calls"
}

# run_script <name>: run a copied script under the stubs; sets OUT and RC.
run_script() {
  OUT="$(
    env -i PATH="${WORK}/bin:/usr/bin:/bin" HOME="${CASE_DIR}/home" \
      ADMIN_HOME="${CASE_DIR}/home" SSHD_CONF_DIR="${CASE_DIR}/sshd_config.d" \
      STUB_DIR="${CASE_DIR}/stub" STUB_ALLOWED_DIR="${CASE_DIR}/sshd_config.d" \
      STUB_TEE_FAIL="${STUB_TEE_FAIL:-0}" \
      /bin/bash "${WORK}/scripts/server/$1" 2>&1 </dev/null
  )"
  RC=$?
}

check() {
  local desc="$1" cond="$2"
  if [[ "${cond}" == ok ]]; then
    PASS=$((PASS + 1))
    echo "ok   - ${desc}"
  else
    FAIL=$((FAIL + 1))
    echo "FAIL - ${desc}"
    echo "${OUT:-}" | sed 's/^/       /'
  fi
}

# One throwaway key, made inside the temp dir only. Its public half is the valid key.
ssh-keygen -q -t ed25519 -N '' -f "${WORK}/k" >/dev/null
VALID_KEY="$(cat "${WORK}/k.pub")"

KEYS_ONLY="${WORK}/keys-only.expected"
printf 'PasswordAuthentication no\nKbdInteractiveAuthentication no\n' >"${KEYS_ONLY}"
conf() { echo "${CASE_DIR}/sshd_config.d/000-keys-only.conf"; }
violations() { [[ ! -s "${CASE_DIR}/stub/sudo.violations" ]] && echo ok || echo bad; }

# --- ssh: no key ---

new_case nokey
run_script setup-ssh-access.sh
check "no authorized_keys: exits 0" "$([[ ${RC} -eq 0 ]] && echo ok)"
check "no authorized_keys: keys-only file not written" "$([[ ! -e "$(conf)" ]] && echo ok)"
check "no authorized_keys: loud warning" "$([[ "${OUT}" == *"NOT writing"* ]] && echo ok)"
check "no authorized_keys: no unexpected sudo" "$(violations)"

new_case commentkey
printf '# only a comment\n\n   \n' >"${CASE_DIR}/home/.ssh/authorized_keys"
run_script setup-ssh-access.sh
check "comment-only authorized_keys: file not written" "$([[ ! -e "$(conf)" ]] && echo ok)"

new_case garbagekey
printf 'this is not a key\nssh-ed25519 AAAAnotbase64!! junk\n' >"${CASE_DIR}/home/.ssh/authorized_keys"
run_script setup-ssh-access.sh
check "garbage-only authorized_keys: exits 0" "$([[ ${RC} -eq 0 ]] && echo ok)"
check "garbage-only authorized_keys: file not written" "$([[ ! -e "$(conf)" ]] && echo ok)"
check "garbage-only authorized_keys: loud warning" "$([[ "${OUT}" == *"NOT writing"* ]] && echo ok)"

# --- ssh: key present ---

new_case key
echo "${VALID_KEY}" >"${CASE_DIR}/home/.ssh/authorized_keys"
run_script setup-ssh-access.sh
check "key present: exits 0" "$([[ ${RC} -eq 0 ]] && echo ok)"
check "key present: file has exactly the two lines" "$(cmp -s "${KEYS_ONLY}" "$(conf)" && echo ok)"
check "key present: no unexpected sudo" "$(violations)"
printf '%s\n' "$(grep -c 'tee .*000-keys-only.conf' "${CASE_DIR}/stub/sudo.calls")" >"${CASE_DIR}/n1"
run_script setup-ssh-access.sh
check "rerun: file unchanged" "$(cmp -s "${KEYS_ONLY}" "$(conf)" && echo ok)"
check "rerun: idempotent, no second write" "$([[ "$(grep -c 'tee .*000-keys-only.conf' "${CASE_DIR}/stub/sudo.calls")" == "$(cat "${CASE_DIR}/n1")" ]] && echo ok)"

# --- ssh: write failure ---

new_case teefail
echo "${VALID_KEY}" >"${CASE_DIR}/home/.ssh/authorized_keys"
STUB_TEE_FAIL=1 run_script setup-ssh-access.sh
check "tee fails: script still exits 0" "$([[ ${RC} -eq 0 ]] && echo ok)"
check "tee fails: warns" "$([[ "${OUT}" == *"Failed to write sshd keys-only config"* ]] && echo ok)"

# --- firewall ---

new_case fw
run_script setup-firewall.sh
check "firewall: exits 0" "$([[ ${RC} -eq 0 ]] && echo ok)"
check "firewall: stealth mode turned on" "$(grep -qx '/usr/libexec/ApplicationFirewall/socketfilterfw --setstealthmode on' "${CASE_DIR}/stub/sudo.calls" && echo ok)"
check "firewall: no setallowsigned change" "$(grep -q 'setallowsigned' "${CASE_DIR}/stub/sudo.calls" && echo bad || echo ok)"
check "firewall: no unexpected sudo" "$(violations)"

echo "passed=${PASS} failed=${FAIL}"
[[ ${FAIL} -eq 0 ]]
