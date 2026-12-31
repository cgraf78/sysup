# Unified System Updater (`sysup`) Design

## Problem

Arch, Debian-family, Fedora-family, and SUSE-family package managers expose
different upgrade and recovery semantics, but operators need one command whose checks, service restarts, and
failure reporting remain consistent across supported hosts.

## Goals

- A Debian/Ubuntu upgrade helper, `debup`, with post-upgrade checks equivalent
  in spirit to `archup`'s.
- A Fedora/RHEL upgrade helper, `dnfup`, built on the same contract.
- An openSUSE/SLES upgrade helper, `zypup`, built on the same contract and
  sharing the rpm database helpers in `rpm.sh` with `dnfup`.
- A `sysup` front door that detects the OS family and runs the right backend.
- One authoritative copy of the logic every backend shares, rather than a second
  copy of `archup`'s systemd and snapshot handling.

## Non-goals

- Cross-release OS upgrades. `debup` never edits APT sources and never invokes
  `do-release-upgrade`; `dnfup` never runs `dnf system-upgrade`; `zypup`
  never moves Leap or SLES to another release. Tumbleweed and Slowroll are
  rolling, so `zypper dist-upgrade` is their in-release upgrade.
- Transactional and image-based hosts (Fedora Atomic, CoreOS, openSUSE
  MicroOS, SLE Micro). Their read-only root changes only through
  `rpm-ostree`, `bootc`, or `transactional-update`, which the backends name
  instead of running.
- Distributions without systemd (Alpine, Void, Gentoo with OpenRC). The shared
  restart and failed-unit handling is systemd-only, so they need a service
  layer of their own first.
- macOS/Homebrew support. `sysup` errors clearly on unsupported families; a
  `brewup` backend can be added later without changing the contract.
- Remote execution. `sysup` upgrades the host it runs on.

## Architecture

```text
bin/sysup                public dispatcher: detect family -> exec backend
lib/sysup/
  archup       private Arch backend
  debup        private Debian backend
  dnfup        private Fedora/RHEL backend
  zypup        private openSUSE/SLES backend
  detect.sh    OS family vocabulary and detection
  rpm.sh       rpm snapshot, package files, and conffile scan for dnfup/zypup
  common.sh    logging, notices, privilege, package-diff, the shared run
               driver, and unattended --cron runs
  systemd.sh   failed units and service restarts for upgraded packages
```

`common.sh` owns the run orchestration. Each backend supplies hook functions and
then calls `sysup_main "$@"`. This keeps the ordering guarantees (snapshot before
upgrade, diff after, checks before restarts, failed-unit report last) in one
place, so a fix to that sequence applies to every family.

### Backend contract

Required hooks:

| Hook | Responsibility |
| --- | --- |
| `sysup_backend_require` | Verify the host family and required commands |
| `sysup_backend_snapshot` | Print `<package> <version>` lines, sorted |
| `sysup_backend_package_files <pkg>` | Print the files a package owns |
| `sysup_backend_upgrade [args...]` | Perform the upgrade |
| `sysup_backend_usage` | Print `--help` text |

Optional hooks, with defaults in `common.sh`:

| Hook | Default | Override |
| --- | --- | --- |
| `sysup_backend_parse_arg <arg>` | unhandled (sysup rejects the argument with status 2) | `debup` adds `--full-upgrade` |
| `sysup_backend_exclude <pkg...>` | reject with status 2 (`debup`, `zypup`) | `archup` passes `--ignore=a,b` to the upgrade and skips rebuilding excluded packages; `dnfup` passes `--exclude=a,b` |
| `sysup_backend_preamble` | no-op | `archup` lists foreign packages and `IgnorePkg`/`IgnoreGroup` entries; `debup` lists held packages; `dnfup` lists versionlocked and excluded packages; `zypup` lists package locks |
| `sysup_backend_autoremove_safe <args...>` | allow no forwarded arguments | `archup` also allows `--confirm` and `--noconfirm` |
| `sysup_backend_autoremove <apply\|report>` | no-op | `archup` removes `pacman -Qdtq` orphans; `debup` runs `apt-get autoremove`; `dnfup` runs `dnf autoremove -y` and reports `dnf repoquery --unneeded`; `zypup` only lists `zypper packages --unneeded`, in both modes |
| `sysup_backend_checks <check-only>` | no-op | family-specific verification; `1` when no upgrade was requested, otherwise `0` |
| `sysup_backend_check_service_restart <unit>` | allow every restart | `archup` defers `nvidia-persistenced` while the loaded NVIDIA driver differs from the installed one or the running kernel's module tree was replaced, and reports it unverified when either version cannot otherwise be read |
| `sysup_backend_restart_services <pkg...>` | shared systemd restart | `debup` prefers `needrestart` |
| `sysup_backend_pending_updates` | keep the `excluded-pending` keys as recorded | `archup` prints the updates the sync databases offer, so that saving the notices of a `--cron` run drops keys that a manual run resolved meanwhile |

`sysup_backend_check_service_restart` returns 0 to allow a restart, 1 to defer
it, or another status to mark service restarts unverified, which fails the run.
Only the shared upgraded-service restart path consults it; `needrestart`
restarts and `--restart-failed` do not. Session-critical units are deferred by
the shared path itself, before this hook runs, so a backend cannot re-enable
them.

Backends set `SYSUP_BACKEND_NAME` for user-facing messages and may append to
`SYSUP_EXTRA_UPGRADED_PACKAGES` for packages a version diff cannot detect
(`archup` rebuilds AUR packages at an unchanged version).

Flags are single tokens. A flag that needs a value carries it in the same
token after `=` (`--exclude=a,b`); a separate value word would require
extending the parser contract.

`sysup_backend_exclude` receives every `--exclude` name once, before
`sysup_backend_require` and anything else runs. The driver validates the
names (package-name characters plus the `*` and `?` globs, never a leading
`-`), and an empty name, a stray comma, or a bare `--exclude` is a usage
error. Exclusions never travel through the `--` arguments, so
`sysup_backend_autoremove_safe` still sees none and cleanup still runs after a
clean upgrade.

### Notices

`sysup_notice <kind> [subject...]` records a structured notice and prints
nothing; each call site keeps printing its own text. A subject is the path,
unit, or package the notice is about (the message, for a `warning`);
`reboot-required` has none. `sysup_warn <message>`
prints `warning: <message>` on stderr and records a `warning` notice. The
kinds, owned by `SYSUP_NOTICE_KINDS` in `common.sh`:

| Kind | Recorded for |
| --- | --- |
| `reboot-required` | each backend's reboot-required report |
| `config-merge` | pending `.pacnew`/`.pacsave`, `.rpmnew`/`.rpmsave`/`.rpmorig`, and `.dpkg-dist`/`.dpkg-new`/`.ucf-dist` files |
| `deferred-restart` | a restart deferred by the shared path or a backend's restart policy, and every deferred-restart reminder |
| `excluded-pending` | `archup`: an excluded package the sync database still has an update for |
| `kept-back` | `debup`: packages `upgrade --with-new-pkgs` left that a full-upgrade would upgrade |
| `warning` | every `sysup_warn` |

An unknown kind returns 2. Notices are appended, one `kind<TAB>subject` line
per subject (one with an empty subject when there is none), to the file in
`_SYSUP_NOTICE_FILE`; a file rather than a shell array
because reports also run inside command substitutions. Outside `--cron`
nothing sets it and notices are not kept. Policy reads kinds, never message
text.

### Run sequence

1. Parse shared flags. Arguments after `--` go to the package manager; any
   other argument the backend does not claim is rejected with status 2
   before anything runs, so a mistyped option cannot reach the package
   manager. `--cron` is taken out first by `sysup_main` (below), and
   `--exclude` names go to `sysup_backend_exclude`.
2. `sysup_backend_require`, then `sysup_backend_preamble`.
3. Unless `--check-only`: snapshot packages, warm `sudo`, upgrade, remove
   unused packages, snapshot again, and diff to get the upgraded set.
   Warming runs `sudo true`, which prompts only when needed and refreshes
   cached credentials. It avoids deliberately refusing a command with
   `sudo -n -k true`, which can send a security email. It also avoids the
   `sudo -v` prompt under mixed PASSWD/NOPASSWD policies with `verifypw=all`
   (stock openSUSE also grants `ALL ALL=(ALL) ALL`). Every non-root update
   starts a background keeper after successful warming, because a successful
   command cannot distinguish passwordless policy from cached credentials.
   The keeper refreshes sudo every
   `SYSUP_SUDO_REFRESH` seconds (default 60; 0 disables) until the run
   returns, so a long upgrade cannot leave the later steps at a password
   prompt. `sysup_main` stops and reaps it on every return path; it also
   exits on its own within one interval if the run dies without cleanup or
   `sudo -n -v` is refused. Validation refusal is noninteractive and does not
   produce a refused-command alert; on mixed passwordless policies the keeper
   may stop at its first refresh, while actual commands remain passwordless.
   `sysup_backend_autoremove apply` runs only after a clean upgrade: after a
   partial failure the dependency graph may be mid-transition, so removal is
   skipped with a note. `--no-autoremove` calls it with `report` instead. It
   precedes the second snapshot so a package upgraded and then removed drops
   out of the diff rather than reaching the restart step, which could no
   longer list its files. Its failure fails the run without skipping later
   steps. Custom package-manager arguments skip cleanup because they can
   select non-install modes or another package database; only Arch confirmation
   flags are safe to share with removal. Under `--cron`, the upgrade and the
   removal run under a shutdown inhibitor. Any difference between the two
   snapshots (an install, a removal, or a version change) marks the run as
   having changed packages.
4. `sysup_backend_checks <check-only>`.
5. Restart affected services unless `--no-restart-upgraded-services`. The
   shared fallback maps upgraded package files to active units; Debian instead
   prefers `needrestart`'s runtime deleted-file analysis when available, which
   can include services owned by other packages. The shared fallback defers
   session-critical units (`sysup_session_critical_unit`: per-user managers
   and their runtime directories, gettys, display managers, logind, D-Bus,
   rescue shells) before consulting systemd or the backend, because template
   expansion would otherwise restart the running `user@UID` or `getty@tty`
   instances and end the operator's session. The list starts from the
   session-related entries in `needrestart`'s default `override_rc`, with its
   open-ended prefixes anchored to exact unit names. Deferred units are listed
   with a hint to restart them manually or reboot, and do not fail the run.
   Of the rest, only units systemd reports `CanStop=yes` are restarted, and
   a service in `SubState=exited` with no `TasksCurrent` (a
   `RemainAfterExit` unit with no process left, such as `libvirt-guests` or
   `systemd-fsck@`) is skipped without a deferral: it runs no old code, and
   restarting it would replay its stop action.
6. With `--restart-failed`, restart failed enabled units.
7. Compare the enabled services, sockets, and timers that ran right before the
   upgrade with what runs now (below).
8. Repeat the deferred-restart reminder (below).
9. Report failed systemd units.

Steps 4 through 9 each run rather than short-circuiting, and every one except
the advisory reminder in step 8 contributes to the exit status, so one run
surfaces every problem.

Once the package-manager command starts, those follow-up steps also run after a
failure: an upgrade can install some packages before returning nonzero. The
driver re-snapshots best-effort, restarts services for anything it can prove
changed, reports unverified discovery explicitly, and preserves the original
package-manager status.

### Unattended runs (`--cron`)

`sysup_main` removes `--cron` from the words before `--` and runs the rest
through `_sysup_cron`; with `--help` it prints help directly instead. In order:

0. As root, with systemd running and no shutdown scheduled, the run re-execs
   itself in its own systemd scope (`sysup-cron-<pid>-<random>.scope`, collected)
   before anything else. The upgrade can restart the cron daemon itself,
   and inside cron's unit that restart tears down the job's cgroup and,
   with `PrivateTmp`, deletes the private `/tmp` holding the run's
   snapshots. The scope escapes the cgroup and inherits environment,
   working directory, umask, and descriptors; when mountinfo shows a
   systemd-private `/tmp` or `/var/tmp`, a private mount namespace entered
   on the way unmounts it, revealing the system directory. A probe scope
   runs the exact launch chain first, so a refused namespace or scope
   falls back to running in place instead of losing the night's run. A transient service would escape
   both too, but its clean environment drops variables such as
   `SYSUP_ARCH_USER`, and needrestart would restart it mid-run; a scope is
   not restartable. The `SYSUP_CRON_SCOPE` marker names the unit and is
   validated against the process's cgroup, so a stale marker cannot skip
   the escape and the escaped run never re-execs. Without systemd or
   `systemd-run` the run proceeds in place. There is no fallback once the
   scope launches: its status is the run's, and retrying could upgrade
   twice.
1. Non-root (`sysup_is_root`, replaceable for tests) exits 2 before anything
   else runs.
2. When `SYSUP_SHUTDOWN_SCHEDULED_FILE` (`/run/systemd/shutdown/scheduled`)
   exists, it prints one line and exits 0.
3. It creates `SYSUP_RUN_DIR` (`/run/sysup`, 0755, refused when it or the
   lock is a symlink) and takes `flock -n` on `cron.lock`. When another run
   holds it, it prints one line and exits 75 (`EX_TEMPFAIL`). The lock is
   best effort: only `--cron` runs take it, and children inherit its
   descriptor. A normal exit explicitly unlocks it, but if sysup is killed,
   a child can hold the lock until it exits. The package managers' own locks
   still guard against overlap with an interactive run.
4. The shared run executes with stdin from `/dev/null` and stdout and stderr
   buffered in one file under the run directory. When systemd is running and
   `systemd-inhibit` exists, the upgrade and the removal step run under
   `systemd-inhibit --what=shutdown --who=sysup --mode=block`. It wraps a
   watcher that signals when the inhibitor is held and exits within seconds
   of the sysup shell. The upgrade waits for that signal and fails before
   changing packages if the inhibitor cannot be acquired. The cron lock
   descriptor is closed for the watcher.
5. The buffer is printed only when the exit status is non-zero, the package
   snapshots differ, `SYSUP_EXTRA_UPGRADED_PACKAGES` is non-empty, a
   `warning` was recorded, or a standing notice is new
   (`sysup_cron_should_report`). Standing notices are every kind except
   `warning`, keyed `kind<TAB>subject`; one is new when its key is missing
   from `SYSUP_STATE_DIR/cron-notices`, the keys of the last run that was
   not `--check-only` (missing or unreadable counts as empty). A
   deliberately deferred restart or a lingering `.pacnew` therefore mails
   once, not every night, and mails again if it is resolved and comes back.
   `excluded-pending` is standing state -- it persists in `cron-notices`
   like every other standing kind, so consumers between runs can see how
   far behind an excluded package has fallen -- but it never counts as
   new for mail: an excluded package with an update is the expected state
   while the exclusion stands, so it never mails by itself. A `warning`
   is the mirror image: it always mails and never persists.
6. The log is kept as root-only `SYSUP_STATE_DIR/last-cron.log`, and
   `SYSUP_STATE_DIR/last-cron` holds `time=<epoch>`, `status=<n>`, and
   `changed=yes|no`. A run that is not `--check-only` and reached the checks
   also replaces `SYSUP_STATE_DIR/cron-notices` with its standing-notice
   keys (every kind except `warning`, `excluded-pending` included). A manual
   Arch upgrade brings the `excluded-pending` keys in that file up to date and
   leaves the others alone (`sysup_reconcile_excluded_pending`). Each
   file is replaced by a rename, and a failure to write one is a warning
   printed outside the buffer.

The exit status is the shared run's, unchanged.

### Library loading and in-place updates

An install can be replaced while a run is in progress: shdeps or `dot update`
pulling a new checkout during a long AUR build. git and shdeps replace files
by unlink and rename, so a running bash keeps reading the file it opened.
`sysup` therefore relies on an invariant instead of copying itself to a
snapshot: every library file is sourced at the top level while the backend
loads, before the first mutation; no function sources a library or resolves
a library path later; and each backend's `sysup_main` call is its last
statement, so bash parses nothing after it from a replaced file.
`sysup-test` fails when a backend or library breaks this.

### Lock waits

`sysup_wait_path_free PATH TIMEOUT WHAT` waits, polling every
`SYSUP_LOCK_POLL` seconds, until no process has a package-manager lock file
open. Holders are found through `/proc/<pid>/fd` links (read as root), not
`/proc/locks`: the latter names files by device and inode, and on btrfs
`stat()` reports a per-subvolume device that never matches it. Backends use it
where the package manager itself fails at once on a held lock: `debup` before
`apt-get update`, and `archup` and `dnfup` before the upgrade.

### Config-merge scans

The pending config-merge reports (`pacdiff --output`, and the `find` over
`/etc` in `debup` and `rpm.sh`) run through `sysup_scan_as_root`: as root
when that needs no password (a root run, a cached sudo credential, or
NOPASSWD), and as the invoking user otherwise. Root-only directories such as
`/etc/sudoers.d` and `/etc/ssl/private` hide pending merges from an
unprivileged scan, but `--check-only` never warms sudo, and an advisory report
must not stop an unattended check at a password prompt. An unprivileged
`find` that cannot read a directory reports the scan as incomplete rather than
clean; `pacdiff` tests each pacman-recorded backup path and cannot tell an
unreadable directory from a missing file, so its unprivileged report may be
silently incomplete.

### Deferred restarts

A deferral is reported once by the run that upgraded the package, which is
easy to miss on an unattended host, so the shared path also records it in
`/var/lib/sysup/deferred-restarts` (`SYSUP_STATE_DIR`). The record is
host-wide and root-owned (directory `0755`, file `0644`, written through
`sudo` like the restarts themselves and replaced by an atomic rename), because
sysup runs both as the operator and as root and each run must see the same
record. Each line holds the kernel `boot_id`, the unit, and the unit's
`ActiveEnterTimestampMonotonic` at deferral time. `user-runtime-dir@` is
deferred but not recorded: it is a oneshot with no code left running.

Every run reads the record, including `--check-only`, and prints one
`reboot recommended: ...` line on stderr, with a `deferred-restart` notice,
while any entry still applies. An
entry is spent once `boot_id` changes, the unit is inactive or failed (stopped
or removed), or its activation timestamp changes (restarted manually).
Transient states such as `reloading` still count as running. When
the boot or the unit cannot be checked the entry is kept, trading a redundant
reminder for never dropping one silently. Only mutating runs prune spent
entries or remove the file; `--check-only` never writes. The reminder is
advisory, matching debup's reboot-required report, and a failure to record it
is a warning rather than a failed run, and an unreadable record is never
overwritten. Concurrent sysup runs could race on the rename; package-manager
locks make overlapping upgrade runs unlikely, and the loser only warns.

### Services that do not come back

The failed-unit report cannot see every service an upgrade took down. A
service with `Restart=` that crashes on its new code is `activating` between
two attempts, one whose dependency did not start is `inactive`, and so is one
that a package script or a package removal stopped. `needrestart` ignores the
result of the restarts it makes. The driver therefore lists the enabled
services, sockets, and timers that have been active for at least
`SYSUP_WATCHED_UPTIME` seconds (default 1800) right before the upgrade
(`sysup_enabled_running_units`) and fails the run when one of them is not back
at the end (`sysup_report_lost_units`), naming its state. The age is what tells
a daemon from a unit that comes and goes: a service that leaves when idle, a
job, or a service that restarts by design. A run within that time after boot
therefore watches nothing.

A unit is back when it is active and systemd did not restart it by itself
between two looks (`NRestarts`). A missing one gets `SYSUP_SETTLE_LOOKS` looks
(default 5), `SYSUP_SETTLE_DELAY` seconds apart (default 10). Under `--cron`
the first verdict also waits that long, because a service often crashes only
seconds after a successful start; at a terminal a healthy host does not wait. A
unit that systemd is still working on (starting, stopping, or queued behind
another unit) without having to restart it gets `SYSUP_PENDING_LOOKS` looks
(default 30, so five minutes), and the count for missing ones starts again after
it.

These are not reported: static and transient units, session-critical units,
and an `inactive` job while its timer is active. An active socket is no excuse:
Docker behind its socket is down, with its containers, until someone connects.
A unit that no longer exists is reported once,
by the run that lost it, also when its process still runs. When systemd cannot
be queried before the upgrade, that is a warning; afterwards it fails the run.

## Detection

`sysup_os_family` maps os-release `ID`, then each `ID_LIKE` token, to a family.
It reads `/etc/os-release`, falling back to `/usr/lib/os-release` as
os-release(5) specifies. A per-family marker file under `/etc`
(`/etc/arch-release`, `/etc/debian_version`, `/etc/redhat-release`,
`/etc/SUSE-brand`) is the fallback for derivatives
with an unhelpful `os-release`.

`_sysup_family_table` is the single family table. Each row holds the family,
its backend command, a human label, the os-release IDs that select it, and its
marker file, so adding a family is one row plus its backend. Detection,
`sysup_family_command`, `sysup_family_label`, and the dispatcher's `--help`
routes all read it.

`sysup` follows its own portable symlink chain and resolves the backend from the
provider's `lib/sysup` directory, never through `PATH`. A shdeps link, manual
install, or worktree invocation therefore dispatches within one coherent
checkout.

## `archup` behavior

The preamble lists foreign packages and, from `pacman-conf`, the `IgnorePkg`
and `IgnoreGroup` entries `-Syu` leaves alone, the Arch analogue of held
packages; an unreadable `pacman.conf` is a warning. Before upgrading,
`archup` waits for `/var/lib/pacman/db.lck` to be free (shared lock waits,
`ARCHUP_LOCK_TIMEOUT`, default 300 seconds): libalpm holds that file open for
a whole transaction and fails at once. Pacman reports a stale lock file as
an error. Before invoking yay to upgrade or rebuild in cron mode, `archup`
checks that the file is gone because yay waits indefinitely for it.

Upgrade with `yay -Syu --devel`, or `pacman -Syu` when `yay` is absent, then
rebuild installed AUR packages whose ELF files have missing libraries. As
root, `yay` runs as the non-root user in `SYSUP_ARCH_USER` (else
`SUDO_USER`) with `--sudoloop`, so that user's sudo credential, warmed once
before the upgrade, does not expire during a long build. With `yay`
installed, a named user that is root or does not exist fails the run before
any package manager starts. When
no user is named at all (both unset, or `SUDO_USER=root` from sudo in a
root shell),
`archup` warns that AUR packages are skipped and upgrades repository packages
with `pacman -Syu` rather than failing the whole upgrade. After the yay steps
of a cron run with an explicit `SYSUP_ARCH_USER`,
`sudo -u <user> -H -- gpgconf --kill all` stops the build user's `gpg-agent`
and `keyboxd`, best effort: nothing else ends them for a service account.

`--exclude` names become one `--ignore=a,b` argument to `yay -Syu` or the
`pacman -Syu` fallback (yay applies it to AUR upgrades too). The AUR rebuild
also passes `--ignore` for dependency resolution and drops explicit excluded
targets. Orphan cleanup skips excluded packages while still removing other
orphans. All three stages use pacman's glob matching. Under `--cron`,
`--ask=1` makes pacman decline the install-ignored-package prompt when yay
selects an ignored dependency as an explicit target. A forwarded `--ask`
value could override that answer, so the backend rejects it with status 2
when both `--cron` and `--exclude` are set. The preamble lists
exclusions in the ignored-packages section marked `(--exclude)`. After the
upgrade, `pacman -Qu` against the
just-synced database lists excluded packages that still have updates, each
an `excluded-pending` notice; a failed query is a warning.

pacman exits 0 when an install scriptlet or ALPM hook fails. The stderr of the
upgrade and of the orphan removal is therefore copied (through `tee`, keeping
it live and the command in the running shell) and matched, color sequences
stripped, against the whole lines `error: command failed to execute correctly`
and `error: command terminated by signal <n>: <name>`; a match fails that step,
and a failed upgrade step also skips cleanup. Other `error:` lines, such as a mirror
failing over to the next, do not match. The match uses pacman's English
wording, so a translated message locale hides it and only the sbctl check
below remains.

The missing-library scan runs `file -N -r -0 -f -` once per foreign package,
feeding names on stdin so a large package cannot exceed the argument limit.
It splits the output on NUL and requires each record to start with the name
it was given, because a raw description can itself contain a newline or
`: `. Output that does not pair one record with each name leaves the scan
unverified. `ldd` still runs per dynamically linked ELF file.

Checks:

| Check | Severity |
| --- | --- |
| Package database consistency (`pacman -Dk`) | fatal |
| Missing shared libraries in foreign packages | fatal |
| Unsigned, missing, or invalid boot-chain EFI images (`sbctl verify`, when installed) | fatal; unverifiable is advisory |
| Pending `.pacnew`/`.pacsave` merges (`pacdiff --output`) | advisory |
| Reboot required (`/usr/lib/modules/$(uname -r)/kernel` missing) | advisory |
| Failed systemd units | fatal |

Arch writes no reboot-required flag, but a kernel package upgrade deletes the
running release's module tree, which is exactly the state a reboot resolves.
The check tests the release's `kernel/` subdirectory because pacman keeps the
release directory while unowned files (depmod indexes, DKMS `updates/`)
remain in it. A missing modules root (a container running the host's kernel) or an
unavailable or empty release reports reboot state as unknown rather than
required.

The Secure Boot check runs `sbctl verify` through `sysup_scan_as_root` (sbctl
needs root) and reads only its lines about one file: `✓ <path> is signed`,
`✗ <path> is not signed`, `‼ <path> does not exist` (a file of its database that
is gone; verify still exits 0), `<path>: invalid pe header`, and
`failed to read|verify file <path>: <error>`. Any but the first, for a path
ending in `EFI/Linux/*.efi`, `EFI/systemd/*.efi`, or `EFI/BOOT/*.efi`, compared
case-folded because the ESP is FAT and may be mounted at `/boot`, `/efi`, or
`/boot/efi`, fails the run: the firmware could not boot it. A file removed on
purpose stays in sbctl's database, and so in this report, until
`sbctl remove-file`. Other files are ignored, in
particular `/boot/vmlinuz-*`, which a UKI host never boots directly. Output
with no verdict line (an unprivileged run, a changed format) is a warning
rather than "all signed".

## `debup` behavior

Upgrade, as root, with `DEBIAN_FRONTEND=noninteractive`:

- `apt-get update`, retried on failure
- `apt-get --with-new-pkgs upgrade -y` — installs new dependencies so kernel ABI
  bumps land, but never removes a package. `--full-upgrade` opts into
  `full-upgrade`, which permits removals to resolve dependencies. Neither crosses
  an OS release.
- after `upgrade` with no forwarded arguments, an unprivileged
  `apt-get --simulate full-upgrade`,
  whose `Inst <pkg> [<installed>]` records (untranslated pkgSimulate output)
  name the packages the upgrade kept back; they are listed and recorded as a
  `kept-back` notice. Holds and phasing apply to full-upgrade too, so neither
  shows up. A failed query is a warning.
- `apt-get autoclean -y`, advisory — a failure to reclaim the cache must not
  cancel the checks and restarts that make the upgrade safe.
- `apt-get autoremove -y`, through the shared autoremove step above;
  `--no-autoremove` reports the `--simulate` candidates instead. It does not
  purge: the old version of a service that a metapackage moved on from is also
  "no longer required", and its configuration is the administrator's work.

Conffiles use `--force-confdef --force-confold`, so a package never silently
replaces a locally modified config file. `NEEDRESTART_MODE=l` keeps
`needrestart`'s APT hook from prompting mid-upgrade; `debup` drives the restart
itself afterward with `needrestart -r a` under the noninteractive debconf
frontend, so its kernel and microcode pending-reboot notices print instead of
waiting for a keypress on a terminal.
In cron mode, a batch, list-only scan after automatic restarts records any
services that still need a restart. Cron check-only runs do the same scan
without restarting any services.

The package snapshot keeps rows whose dpkg desired state is install (`i`) or
hold (`h`) and whose current state is not `n` (not installed) or `c` (config
files only). A held package is still installed and can be upgraded on explicit
request, so leaving it out would hide that upgrade from the restart step.

`DPkg::Lock::Timeout` covers only the two dpkg locks, not the lists lock that
`apt-get update` takes (Debian #1012173), so before each `update` attempt
`debup` waits for `/var/lib/apt/lists/lock` to be free (shared lock waits,
bounded by the same `DEBUP_LOCK_TIMEOUT`). `unattended-upgrades` routinely
holds that lock on Debian-family hosts, and a collision must not abort the run
or spend the bounded retry, which is kept for fetch failures. Note that `unattended-upgrades` itself is python-apt and
does not run `apt-get`; the verb above is equivalent in effect, not identical in
implementation.

`--check-only` must not mutate the host, and the driver enforces that centrally
by skipping the restart step entirely. A backend cannot be trusted to infer it
from an empty package list: `debup` defers to `needrestart`, which discovers work
on its own.

Checks:

| Check | Severity |
| --- | --- |
| `dpkg --audit` and `apt-get check` | fatal |
| Reboot required (`needrestart -b -k`, falling back to `/var/run/reboot-required`) | advisory |
| Pending conffiles (`.dpkg-dist`/`.dpkg-new`/`.ucf-dist` under `/etc`) | advisory |
| Failed systemd units | fatal |

## `dnfup` behavior

The `fedora` family matches os-release `fedora`, `rhel`, and `centos`, so
Fedora, RHEL, CentOS Stream, Rocky, AlmaLinux, Oracle Linux, and Amazon Linux
2023 all select it, with `/etc/redhat-release` as the marker fallback.
`dnfup` then refuses two kinds of host before touching dnf:

- Image-based hosts (`/run/ostree-booted`: Fedora Atomic desktops, CoreOS,
  image-mode RHEL), where dnf cannot change the read-only root. The error
  names `rpm-ostree upgrade` and `bootc upgrade`.
- yum-only releases (RHEL/CentOS 7, Amazon Linux 2), with an error that says
  so instead of a bare missing-command report.

The preamble lists the packages dnf will not upgrade, the analogue of held
packages: `excludepkgs` (or the older `exclude`) in the `[main]` section of
`/etc/dnf/dnf.conf`, marked `(excluded)`, and the versionlock entries of both
dnf generations, marked `(versionlock)`: dnf4's plugin list
(`/etc/dnf/plugins/versionlock.list`, one NEVRA pattern per line, `!` for an
exclude entry) and dnf5's built-in `/etc/dnf/versionlock.toml` (package names
only). The files are read directly because `dnf versionlock list` needs a
plugin on dnf4 and loads repositories. Per-repository excludes and drop-in
files under `/etc/dnf/libdnf5.conf.d` are not listed. An unreadable file is a
warning.

Upgrade, as root:

- Wait for the rpm transaction lock (`rpm --eval '%{_rpmlock_path}'`, falling
  back to `/var/lib/rpm/.rpm.lock`) with `sysup_wait_path_free`, up to
  `DNFUP_LOCK_TIMEOUT` seconds (default 300). dnf4 waits for it itself, but
  dnf5 fails at once while `dnf-automatic` or PackageKit holds it. rpm
  keeps the file open after releasing the lock, so it counts as held only
  while `/proc/locks` also shows a write lock on its inode; an idle daemon
  with the file open never delays the upgrade.
- `dnf upgrade --refresh -y`, with `--exclude=a,b` for `sysup --exclude`
  (both dnf generations accept the comma list; the preamble lists the names
  marked `(--exclude)`), forwarding extra arguments. dnf never prompts
  about config files; it writes `.rpmnew`/`.rpmsave` instead, which the checks
  report. Fedora's default `best=False` lets dnf skip a package whose
  dependencies cannot be met and still exit 0; RHEL's `best=True` fails
  instead.
- `dnf autoremove -y`, through the shared autoremove step. It removes packages
  whose recorded install reason is "dependency"; `installonly_limit` does not
  apply. `protect_running_kernel` makes the transaction fail rather than skip
  the running kernel, so a wrongly recorded kernel surfaces as a failed
  cleanup. `--no-autoremove` reports `dnf repoquery --unneeded` instead.

The snapshot keys packages by `NAME.ARCH` with `EPOCHNUM:VERSION-RELEASE`, so
both arches of a multilib library stay distinct and an epoch-only bump counts
as an upgrade; `rpm -ql` accepts the same `NAME.ARCH` form. Installonly
packages (`kernel`, `kernel-core`, ...) keep several versions under one
`NAME.ARCH`, and the driver's diff keys on the name, so each is one row of
comma-joined versions: an unchanged kernel set compares equal, and an added
or removed kernel registers as a change. `gpg-pubkey` entries (architecture
`(none)`) are signing keys rather than packages and are dropped: importing a
key during an upgrade would otherwise look like an upgraded package whose
files cannot be listed.

Service restarts use the shared package-diff path, like `archup`.

Checks, using commands available under both dnf4 and dnf5:

| Check | Severity |
| --- | --- |
| `dnf check`: unsatisfied dependencies, duplicates, obsoleted packages | fatal |
| Reboot required (`dnf needs-restarting -r`, when the plugin is installed) | advisory |
| Pending config merges (`.rpmnew`/`.rpmsave`/`.rpmorig` under `/etc`) | advisory |
| Failed systemd units | fatal |

`dnf check` is preferred over `rpm -Va --nofiles` because it also reports
duplicate packages, the usual remains of an interrupted transaction.

`check`, `needs-restarting`, and `repoquery --unneeded` run with
`--disablerepo='*'`. dnf otherwise loads every enabled repository first, and a
load failure (offline host, expired cache) exits 1, which `needs-restarting -r`
also uses for "reboot needed". The cost is on dnf5: without repositories its
`needs-restarting` checks only its built-in core-package list, not the
`reboot_suggested` flags in repository advisories, so the "ok" message says
advisories were not consulted. dnf4's check uses only the rpmdb. For the same
reason `dnfup` probes `needs-restarting --help` first, since dnf exits 1 for
an unknown command too, and reports reboot state as unknown when the plugin
is missing rather than claiming a reboot.

## `zypup` behavior

The `suse` family matches os-release `opensuse`, `suse`, and `sles`, plus the
flavor IDs `opensuse-tumbleweed`, `opensuse-slowroll`, and `opensuse-leap` so
detection does not depend on `ID_LIKE`; `/etc/SUSE-brand` is the marker
fallback. `zypup` refuses transactional hosts before touching zypper: when
the last `/` entry in `/proc/self/mounts` is mounted `ro` and
`transactional-update` is installed (openSUSE MicroOS, Aeon, Kalpa, Leap
Micro, SLE Micro), the error names `transactional-update up` and `dup`. Both
conditions are required, since either alone also occurs on ordinary hosts.

Upgrade, as root, every zypper call with `--non-interactive` and
`ZYPP_LOCK_TIMEOUT` (default 300 seconds, `ZYPUP_LOCK_TIMEOUT`) passed through
`sudo env`, so another zypper, YaST, or PackageKit holding the zypp lock is
waited out; libzypp's own default fails at once:

- `zypper refresh` as its own step, so a repository that cannot be refreshed
  stops the run before any package changes. zypper(8) warns that
  `dist-upgrade` must not continue when enabled repositories fail to refresh.
- `zypper dist-upgrade` when os-release `ID` is `opensuse-tumbleweed` or
  `opensuse-slowroll`, or `ID_LIKE` names either (a derivative of a rolling
  release), otherwise `zypper update`, forwarding extra arguments.
  On a rolling release `update` cannot apply vendor changes, splits, or
  removals, so `dist-upgrade` is the supported verb there.
- Licenses are never accepted automatically: under `--non-interactive` the
  license prompt's default declines, the transaction aborts, and the failure
  is reported like any other.

Decisions use zypper's exit status alone (zypper(8), EXIT CODES):

| Status | Meaning | `zypup` |
| --- | --- | --- |
| 102 `ZYPPER_EXIT_INF_REBOOT_NEEDED` | succeeded; reboot suggested (also hides 106 and 107, below) | success; reported by the reboot check |
| 103 `ZYPPER_EXIT_INF_RESTART_NEEDED` | a patch affecting the package manager was installed; run again (rare for `update` and `dist-upgrade`) | runs the same command once more and uses that result |
| 106 `ZYPPER_EXIT_INF_REPOS_SKIPPED` | a repository failed to refresh and was skipped | failure, status kept |
| 107 `ZYPPER_EXIT_INF_RPM_SCRIPT_FAILED` | installed, but a `%post` script failed | failure, status kept |
| other non-zero | error | failure, status kept |

A failure skips the cleanup step like any other backend's. zypper substitutes
106 or 107 only when its main exit code is 0 (`main.cc` returns the "info"
code only then), so a run that also needs a reboot exits 102 and hides them.

Not yet handled: an upgrade that exits 102 is treated as a success even if it
also skipped a repository (106) or a `%post` script failed (107), because the
exit status no longer carries those and `zypup` does not parse zypper's
output. That combination is common on Tumbleweed, where most snapshots need
a reboot.

zypper has no autoremove. `zypper packages --unneeded` lists what libzypp
considers unneeded from install-reason records, which `zypup` does not trust
for unattended removal, so both `apply` and `report` only list them, and
`apply` adds a note saying so. The listing is printed as zypper renders it
and never parsed: `--xmlout` does not cover the `packages` command (its table
is written as plain text even in XML mode), so there is no structured form.
`--quiet` suppresses the "No packages found." notice while still printing the
table, so empty output means nothing is unneeded. A failed query is a warning.

The preamble lists the `solvable_name` of each lock in `/etc/zypp/locks`, the
openSUSE analogue of held packages, with its `type` in parentheses when the
lock is on a pattern, patch, or product rather than a package. An absent file means no locks; an
unreadable one is a warning, since the list is informational.

The snapshot, package files, and conffile scan come from `rpm.sh` and match
`dnfup`'s exactly (`NAME.ARCH`, epochs, joined multiversion kernels, no
`gpg-pubkey`). Service restarts use the shared package-diff path.

Checks:

| Check | Severity |
| --- | --- |
| `zypper verify --dry-run` | fatal |
| Reboot required (the upgrade's 102, else `zypper needs-rebooting`) | advisory |
| Pending config merges (`.rpmnew`/`.rpmsave`/`.rpmorig` under `/etc`) | advisory |
| Failed systemd units | fatal |

`verify` and `packages --unneeded` run with `--no-refresh`, so an unreachable
repository cannot fail a question about the installed system;
`needs-rebooting` reads only a flag file. A repair that
`verify` can plan still exits 0 under `--dry-run`, so its "ok" message claims
only that no unresolvable problem was found. `needs-rebooting` exits 102 for
a suggested reboot and 0 otherwise; a zypper that predates the command exits 2,
which is reported as unknown rather than as a reboot.

## Testing

- `common-test` drives the shared driver with a fake backend: argument
  rejection, `--exclude` parsing and the default rejection, notices, the sudo
  keeper's lifecycle, lock waits, root config scans, and `--cron` (root
  check, scheduled shutdown, the busy lock against a background holder, the
  shutdown inhibitor, stdin, every print condition, and the state files).
- `archup-test` covers the extracted shared hooks, AUR decisions and the root
  build-user policy, orphan removal, batched library scanning, the reboot
  check, package diffs, service restarts, partial failures, `--ignore` and
  rebuild filtering for `--exclude`, excluded-pending updates, failed install
  hooks, build-user agent cleanup, and `sbctl verify` parsing from fixtures.
- `debup-test` mocks `apt-get`, `dpkg`, `dpkg-query`, and `systemctl` to cover
  the upgrade verb, default autoremove and its opt-out, each check,
  `needrestart` preference, kept-back packages, and the `--exclude`
  rejection.
- `dnfup-test` mocks `dnf`, `rpm`, and `systemctl` to cover the upgrade and
  autoremove policy, versionlocked and excluded packages, `--exclude`, the
  rpm lock wait, multilib, installonly, and signing-key snapshots, each
  check, and the image-based, yum-only, and family guards.
- `test/e2e/distro-run` boots a stock image of each supported family with
  systemd as PID 1 and runs the real `sysup` (check-only, upgrade as root,
  upgrade through sudo, then cron check-only with status verification) against
  the real package manager.
  It is the only test that does not mock them, and CI runs it per family.
- `zypup-test` mocks `zypper`, `rpm`, `sudo`, and `systemctl` to cover the
  per-release verb, refresh ordering, lock timeout, informational exit codes,
  the unneeded listing that never removes, package locks, each check, the
  transactional and family guards, and the `--exclude` rejection.
- `sysup-test` covers family detection from fixture `os-release` files,
  symlink-aware dispatch to the private backend, exact argument forwarding,
  portability constraints, the installation layout, and the load-time
  library sourcing invariant.
