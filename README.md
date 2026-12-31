# sysup

[![Tests](https://github.com/cgraf78/sysup/actions/workflows/test.yml/badge.svg?branch=main)](https://github.com/cgraf78/sysup/actions/workflows/test.yml?query=branch%3Amain)
[![License](https://img.shields.io/badge/license-MIT-67ac09)](LICENSE)
[![Bash](https://img.shields.io/badge/bash-%3E%3D4.0-blue)](#requirements)
[![Platform](https://img.shields.io/badge/platform-Arch%20%7C%20Debian%20%7C%20Ubuntu%20%7C%20Fedora%20%7C%20openSUSE-lightgrey)](#requirements)

`sysup` is one command for upgrading Arch, Debian, Ubuntu, Fedora/RHEL, and
openSUSE/SLES systems. It detects the host family, applies conservative package-manager
policy, restarts services affected by the upgrade, and reports broken package
or systemd state before returning.

Tools like topgrade update everything on a machine (Homebrew, cargo, editor
plugins). `sysup` does one thing, the OS package manager, plus the
post-upgrade work that is easy to forget: it restarts services still running
old code, refuses to autoremove after a failed or partial upgrade, rebuilds
AUR packages left with missing libraries, and still checks dpkg, apt, and
systemd state when the upgrade itself fails.

```console
$ sysup --check-only
==> held packages (0)
  (none)

==> checking dpkg and apt integrity
ok: dpkg and apt report a consistent package state
```

## Installation

For the simplest checkout-backed install:

```bash
curl -fsSL https://raw.githubusercontent.com/cgraf78/sysup/main/install.sh | bash
```

This keeps a durable managed checkout under `$XDG_DATA_HOME` when that path is
absolute, or under `$HOME/.local/share` otherwise, and links the dispatcher
into the selected prefix. To manage the checkout path yourself:

```bash
git clone https://github.com/cgraf78/sysup.git
cd sysup
./install.sh
```

`PREFIX` defaults to `$HOME/.local`; `BIN_DIR` can override its `bin` child.
Dependency managers can instead expose `bin/sysup` from the checkout directly.
In either case, the launcher follows its own symlink back to the matching
provider-private `lib/sysup` tree. For example, a
[shdeps](https://github.com/cgraf78/shdeps) manifest entry is:

```text
cgraf78/sysup  github
```

Only `sysup` is a public command. The Arch, Debian, Fedora, and openSUSE
implementations live under `lib/sysup` so their shared sequencing and package policy always
update with the dispatcher.

## Usage

```text
sysup [backend args...]
```

Common options:

- `--check-only` skips package changes and service restarts while running the
  verification checks;
- `--cron` runs unattended from root's crontab (see below);
- `--exclude=PKG[,PKG...]` excludes packages from upgrade selection on Arch
  and Fedora. The other backends reject it with exit status 2;
- `--no-autoremove` lists packages no longer required instead of removing them;
- `--no-restart-upgraded-services` leaves affected active services running;
- `--restart-failed` restarts failed enabled systemd units after checks;
- `-h` or `--help` prints the options for the detected host; and
- `--` sends every remaining argument to the selected package manager.

Package-manager arguments must follow `--`. Any other argument before it is
rejected with exit status 2, so a mistyped option fails before anything runs
instead of reaching the package manager.

`--exclude` takes its names in the same word, comma-separated, and may be
repeated; names may be `*`/`?` globs. It keeps automatic cleanup enabled.
Arch also excludes those packages from orphan removal. Fedora's cleanup can
still remove an excluded package when it is an unused dependency.

### Unattended runs

`sysup --cron` is meant for root's crontab, where cron mails whatever a job
prints:

```text
30 1 * * * SYSUP_ARCH_USER=aurbuild sysup --cron --exclude=linux,linux-headers
```

It exits 2 unless run as root, before anything else happens. When systemd is
running, it first re-execs itself in its own systemd scope, outside the cron
daemon's unit: an upgrade that restarts cron itself (a glibc upgrade's
needrestart pass, say) then cannot tear down the run's cgroup or the private
`/tmp` its snapshots live in. It skips the run
with one line and exit status 0 while a shutdown is scheduled
(`/run/systemd/shutdown/scheduled`), and with one line and exit status 75 when
another `--cron` run holds `/run/sysup/cron.lock`. That lock is best effort:
it only keeps scheduled runs from overlapping, and the package managers' own
locks still guard against an interactive run. The run reads nothing from
stdin, and its package transactions run under a systemd shutdown inhibitor
when systemd and `systemd-inhibit` are available. If the inhibitor cannot be
acquired, the run fails before changing packages.

Output is buffered and printed at the end only when the run failed, packages
changed (installed, removed, upgraded, or rebuilt), the run warned, or it
reported a new pending reboot, config file awaiting a merge, deferred service
restart, or package apt kept back. These standing notices count as new when
the last cron run that was not `--check-only` did not report them, as kept in
`/var/lib/sysup/cron-notices`, so one that persists mails once rather than
every night. An excluded package that still has an
update is listed too, but does not by itself make the run print. A run with
nothing to report prints nothing. The last log is kept in
the root-only `/var/lib/sysup/last-cron.log`, and `/var/lib/sysup/last-cron` holds
`time=<epoch>`, `status=<exit status>`, and `changed=yes|no`. The exit
status is the run's own, as without `--cron`.

### Arch

The Arch backend reports foreign packages and the packages `pacman.conf`
ignores, waits for another pacman transaction to release the database lock,
upgrades with `yay -Syu --devel` when available or `pacman -Syu` otherwise,
fails the run when `pacman -Dk` finds the package database inconsistent, and
scans foreign-package ELF files for missing shared libraries. After a successful upgrade it removes orphaned
dependencies (`pacman -Qdtq`) with `pacman -Rn`, one layer at a time, so
optional dependencies still count as required. It also reports `.pacnew` and
`.pacsave` files that await manual review when `pacdiff` is available, and
reports that a reboot is required when the running kernel's module tree
under `/usr/lib/modules` is gone, as it is after a kernel package upgrade;
both reports are advisory and never change the exit status. Broken AUR
packages are rebuilt and their active services are restarted even when the
rebuilt package version is unchanged.

pacman exits 0 even when an install hook fails, so an upgrade whose output
contains pacman's `error: command failed to execute correctly` or
`error: command terminated by signal ...` (a failed or killed mkinitcpio, UKI,
or signing hook, say) is treated as a failed upgrade, and such a line during
the removal of orphaned packages fails the run; the match uses pacman's
English wording. When `sbctl` is installed, the checks also run `sbctl verify`
and fail when a unified kernel image or boot loader under `EFI/Linux`,
`EFI/systemd`, or `EFI/BOOT` is unsigned, missing, or no valid EFI binary; an
unsigned `/boot/vmlinuz-*`, expected on hosts that boot a UKI, is ignored. A
boot image removed on purpose is reported until `sbctl remove-file` forgets it.

`--exclude` names reach `yay` or `pacman` as one `--ignore=a,b` argument.
Explicit rebuild and orphan removal targets also skip those packages. The
preamble lists them beside `pacman.conf`'s `IgnorePkg`. Cron mode makes
pacman decline the prompt to install an ignored package when yay selects it
as a dependency. Combining `--cron` and `--exclude` rejects a forwarded
`--ask` override. After the upgrade, sysup lists any excluded packages that
still have updates in the sync database.

Package operations are noninteractive by default. Pass `--confirm` after `--`
to restore package-manager prompts. Other custom package-manager arguments
skip automatic cleanup: they can select a simulation or another package
database, while cleanup operates on the default host database. Run plain
`sysup` to upgrade and clean up the default host.

When `sysup` is started from an interactive root shell, it never runs `yay` as
root. It uses the non-root account in `SYSUP_ARCH_USER`, falling back to
`SUDO_USER` when that is unset, warms that account's sudo credential before
starting the upgrade, and passes `yay --sudoloop` so a long AUR build does not
outlive it. An unattended root invocation that names an AUR account
therefore fails closed unless the account already has noninteractive sudo
authorization; `sysup --check-only` remains suitable for unattended
diagnostics. With `yay` installed, `SYSUP_ARCH_USER` naming root or a missing
account is an error. When neither variable names a non-root account (a
`su -` shell or root login, where `SUDO_USER` is unset or root), `sysup` warns
that AUR packages are skipped and upgrades repository packages with
`pacman -Syu`. After the `yay` steps of a cron run with an explicit
`SYSUP_ARCH_USER`, the build account's `gpg-agent` and `keyboxd` are stopped
with `gpgconf --kill all`.

### Debian and Ubuntu

The Debian backend runs `apt-get update`, then
`apt-get --with-new-pkgs upgrade -y`. This permits new dependencies without
removing installed packages. `--full-upgrade` permits dependency-driven
removals. After a successful upgrade, `apt-get autoremove` removes
packages no longer required and keeps their configuration files. Neither step performs a release upgrade or edits
APT sources.

It keeps locally modified conffiles, retries transient package-index failures,
checks dpkg and apt integrity, reports pending conffile merges and reboot
state, and prefers `needrestart` when installed. With the default upgrade
arguments it also lists kept-back packages that a full-upgrade would install.

### Fedora and RHEL

The Fedora backend covers Fedora, RHEL, CentOS Stream, Rocky, AlmaLinux, and
other dnf-based RHEL derivatives. It lists versionlocked and excluded
packages, waits for another rpm transaction to release its lock, runs
`dnf upgrade --refresh -y` (with `--exclude=a,b` for `sysup --exclude`), then
`dnf autoremove -y` after a successful upgrade. It never runs
`dnf system-upgrade`, and it refuses rpm-ostree/bootc image-based hosts, which
upgrade through `rpm-ostree upgrade` or `bootc upgrade` instead. It runs
`dnf check`, reports `.rpmnew`/`.rpmsave`/`.rpmorig` files awaiting a merge,
and reports reboot state through `dnf needs-restarting -r` when that plugin is
installed. Services are restarted through the shared package-diff path.

### openSUSE and SLES

The openSUSE backend covers Tumbleweed, Slowroll, Leap, and SLES. It lists
package locks, runs `zypper refresh`, then upgrades with
`zypper dist-upgrade` on the rolling releases (Tumbleweed and Slowroll) and
`zypper update` on Leap and SLES. It never moves Leap or SLES to another
release. zypper runs with `--non-interactive` and `ZYPP_LOCK_TIMEOUT`, so it
waits for PackageKit or another zypper instead of failing at once; licenses
are never accepted automatically, so a package that needs license
confirmation stops the upgrade. When zypper installs a patch affecting the
package manager and asks to be run again (rare for these verbs), the upgrade
runs once more.

zypper has no autoremove, so this backend only lists the packages
`zypper packages --unneeded` reports and never removes them. It refuses
transactional hosts with a read-only root (MicroOS, Aeon, Kalpa, Leap Micro,
SLE Micro), which upgrade through `transactional-update` instead. It runs
`zypper verify --dry-run`, reports `.rpmnew`/`.rpmsave`/`.rpmorig` files
awaiting a merge, and reports reboot state through
`zypper needs-rebooting`. Services are restarted through the shared
package-diff path.

## Failure and restart policy

`sysup` snapshots package versions before and after mutation. Unused packages
are removed only after a clean upgrade, never after a failed or partial one,
because the dependency graph may still be mid-transition. Once a package
manager starts, later checks still run after a failure because a partially
applied upgrade may already require service restarts. The original package
manager status retains precedence, while independent check and restart
failures are also surfaced instead of short-circuiting one another.

The shared fallback (Arch, Fedora, openSUSE, and Debian without
`needrestart`) restarts
only active units owned by packages proven to have changed. When `needrestart` is available, Debian instead uses its
runtime deleted-file analysis, which may restart another service affected by an
upgraded library even when that service belongs to a different package. The
shared fallback skips units systemd will not stop by hand and
`RemainAfterExit` services with no process left (`libvirt-guests`,
`systemd-fsck@`), which run no old code and whose restart would only replay
their stop action. It never restarts units whose restart would end a login or
graphical session (`user@`, `user-runtime-dir@`, gettys, display managers,
`systemd-logind`, D-Bus, rescue shells), starting from `needrestart`'s
session-related defaults; it
reports them as deferred until a reboot or manual restart instead. Deferrals
are recorded in `/var/lib/sysup/deferred-restarts`, and every later run,
including `--check-only`, repeats one stderr line,
`reboot recommended: session-critical units may still run pre-upgrade code: ...`,
until the host reboots or each unit is restarted or stopped. The reminder is
advisory and never changes the exit status. Missing
systemd, or systemd installed but not running as the init system (a container
or chroot), is a supported no-op; an unreachable or failed systemd query is an
error rather than being mistaken for a healthy empty result.

At the end, every enabled service, socket, and timer that had been up for half
an hour before the upgrade must still run. One that crashes in a loop, stayed
down because of a dependency, or was stopped or removed by a package fails the
run and is named with its state; systemd's own list of failed units does not
show these. An unattended run waits ten seconds for late crashes. A missing
service gets up to fifty seconds to come back, one that is still starting up to
five minutes.

Each run compares with the state right before its own upgrade, so only the run
that lost a service names it this way. If the service stays down or keeps
crashing, later runs report it only when systemd lists it as failed.

See [`docs/design.md`](docs/design.md) for the hook contract and detailed run
ordering.

## Pending updates

`sysup --list-updates` prints pending repository updates as `name version`,
one per line, using the package manager's current cached metadata. Empty output
and exit status zero mean no updates; a query failure returns nonzero. Arch
uses `pacman -Qu` and does not include AUR updates. Debian and Ubuntu simulate
the normal `apt-get --with-new-pkgs upgrade` transaction and list packages it
would install, including newly required dependencies. Phased updates, held
packages and dependency-kept candidates are omitted until APT selects them.
This preserves the host's phasing and pinning policy; it does not force phased
updates or plan the optional `--full-upgrade` mode. The listing is currently
available on these families; other supported upgrade families return an
unsupported error.

The APT query is read-only and takes no package-manager lock. It reflects the
configuration and cached metadata visible to the caller; use the normal
upgrade account for monitoring. Later metadata or package-state changes can
change the transaction before it is applied.

`sysup --refresh-updates` separately refreshes metadata with `pacman -Sy` or
`apt-get update`; it never upgrades packages or restarts services. It needs root
or sudo, and APT is configured to fail when any repository refresh fails.
Refreshing Arch's shared package database without a full upgrade can make later
individual package installs unsafe; use a full system upgrade before installing
individual packages. Metadata can go stale after a refresh, so consumers should
track freshness themselves. Neither command manages a monitoring cache.

## Requirements

Upgrading a supported host requires Bash 4 or newer, `sudo` for privilege
transitions, and the host's normal package tools. The Arch path additionally uses
`file`, `id`, `ldd`, `sort`, and `uname`; `yay` and `pacdiff` from
`pacman-contrib` are optional. The Debian path uses `apt-get`,
`apt-mark`, `dpkg`, `dpkg-query`, `find`, `sed`, and `sort`; `needrestart` is
optional. The Fedora path uses `dnf`, `rpm`, `find`, and `sort`; the
`needs-restarting` plugin (dnf-plugins-core or dnf5-plugins) is optional.
The openSUSE path uses `zypper`, `rpm`, `find`, and `sort`; reboot state
needs a zypper with `needs-rebooting`. systemd integration is used when
`systemctl` is available and systemd is the running init
(`/run/systemd/system` exists); recording deferred
restarts also uses `install` and `mktemp`. `--cron` needs Bash 4.1 or newer,
`flock`, `date`, and, when present, `systemd-inhibit`. The Arch upgrade
uses `tee` to capture hook errors and checks boot signatures where `sbctl` is
installed.

The dispatcher and OS detection remain compatible with Bash 3.2 so an
unsupported macOS host can still run `sysup --help` and receive a clear
diagnostic instead of a shell-version failure.

## Development

Run the complete behavior and ShellCheck suite with:

```bash
test/run
```

The tests use command fixtures and temporary OS roots; they never invoke the
live package manager. Separately, `test/e2e/distro-run IMAGE` runs the real
`sysup` inside a systemd container of each supported distribution; CI does this
for every family. See [`test/README.md`](test/README.md) for suite ownership
and [`lib/sysup/README.md`](lib/sysup/README.md) for the private backend
boundary.

## License

MIT. See [`LICENSE`](LICENSE).
