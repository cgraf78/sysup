# Test suites

`test/run` executes each suite in a new Bash process. The backend suites source
private implementation files and replace package, privilege, and systemd
commands with deterministic fixtures; process isolation prevents one suite's
functions and shell state from reaching another.

- `sysup-test` covers OS detection, family guards, exact argv dispatch, help and
  error behavior, Bash 3.2 constraints, shdeps-style relative and absolute
  symlinks, the manual installation layout, and the guard that every library
  is sourced at load time rather than lazily.
- `common-test` covers the shared driver with a fake backend: rejection of
  unknown arguments, `--exclude` parsing and the default rejection, notice
  recording, the sudo keeper's refresh and shutdown (normal return, failed
  upgrade, revoked credentials, and a parent that dies without cleanup),
  package-manager lock detection and waits, and `--cron`: the root check, a
  scheduled shutdown, a busy lock held by a background process, the shutdown
  inhibitor (a fake `systemd-inhibit`), stdin, each condition that prints the
  buffer, a silent no-op, and the state files. It also covers services that ran
  before the upgrade and do not come back, with a fake `systemctl` that answers
  as the real one does.
- `archup-test` covers package-manager argument policy, AUR membership and
  rebuild decisions, orphan removal, missing-library failures, package
  snapshots, service restarts, persistent deferred-restart reminders, partial
  failures, caller trap preservation, failed units, `--ignore` and rebuild
  filtering for `--exclude`, excluded-pending updates, failed install hooks,
  build-user gpg agent cleanup, and `sbctl verify` fixtures (including the
  ignored `vmlinuz`).
- `debup-test` covers apt/dpkg policy, retries, autoremove, integrity and
  advisory checks, multiarch snapshots, needrestart, check-only behavior,
  partial upgrades, family refusal, service restarts, failed units, kept-back
  packages, and the `--exclude` rejection.
- `dnfup-test` covers dnf/rpm policy, versionlocked and excluded packages,
  `--exclude`, the rpm lock wait, autoremove and its report, multilib,
  installonly, and signing-key snapshots, image-based and yum-only refusal,
  partial upgrades, each check, check-only behavior, and family refusal.
- `zypup-test` covers the per-release upgrade verb, refresh ordering, the zypp
  lock timeout, zypper's informational exit codes, the unneeded-package
  listing that never removes, package locks, each check, transactional-host
  and family refusal, check-only behavior, and the `--exclude` rejection.
- `lib/test.sh` provides only the assertions and guarded temporary directories
  these suites need. It is intentionally independent of dotfiles.
- `lib/unprivileged.sh` starts each suite of an ordinary user without a way to
  become root, on Linux. Every suite loads it right after its `set` line.

Run everything with:

```bash
test/run
```

When ShellCheck is installed, the runner also lints every program listed in
`.github/shellcheck-files.txt`. Shared CI sets `SYSUP_SKIP_SHELLCHECK=1` for the
behavior matrix because a separate required inventory job runs the same lint.

## End to end

The suites above prove sysup agrees with its fixtures, not with the real tools.
`e2e/distro-run IMAGE` closes that gap: `e2e/provision.sh` installs systemd,
sudo, and sysup's tool dependencies into a stock distribution image (without
upgrading anything else), and the runner boots it with systemd as PID 1. It
then runs `sysup --check-only` and a full upgrade as root, a full run as a
non-root user through sudo, and `--cron --check-only`. The last run must
record `status=0` and `changed=no` and write a log. Every step must exit 0.

```bash
test/e2e/distro-run docker.io/library/debian:stable
SYSUP_E2E_ENGINE=podman test/e2e/distro-run docker.io/library/fedora:latest
```

CI runs it for each supported family in the `distros` job. Some advisory
warnings are expected inside a container, such as needrestart being unable to
determine the running kernel's state.

Fixtures must stay generic and public: synthetic package/unit names, temporary
paths, and distribution defaults only. Never add real hosts, accounts, or
deployment details.
