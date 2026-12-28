# shellcheck shell=bash
# First command of every suite, after its `set`: start it once more without a
# way to become root.
#
#   . "$(dirname "${BASH_SOURCE[0]}")/lib/unprivileged.sh" || exit 1
#
# These suites run package manager backends. A command that a suite forgot to
# replace, or that a backend calls by its path, would change the system of
# whoever runs them wherever `sudo` asks for no password. With
# `setpriv --no-new-privs`, `sudo` and other setuid programs cannot gain rights.
# `e2e/` uses the real `sudo` of a throwaway container and does not load this.
#
# Linux only. Where setpriv is missing or refused, a suite starts without this,
# and sysup-test says so. For someone who is root already, as in a container,
# nothing changes: there, only the stand-ins of a suite protect the system.

# The process ID stays the same through `exec`, so a mark that is inherited from
# another process never counts.
if [[ "${SYSUP_TEST_UNPRIVILEGED:-}" != "$$" ]] && ((EUID != 0)) &&
  setpriv --no-new-privs env >/dev/null 2>&1; then
  SYSUP_TEST_UNPRIVILEGED=$$
  export SYSUP_TEST_UNPRIVILEGED
  case $- in
    *x*) set -- -x "$0" "$@" ;;
    *) set -- "$0" "$@" ;;
  esac
  exec setpriv --no-new-privs "$BASH" "$@"
fi
unset SYSUP_TEST_UNPRIVILEGED
