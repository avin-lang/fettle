# Integration targets

Containers that fettle's integration tests connect to over SSH, run in their own colima profile
(`fettle`) so they never touch Docker Desktop or another colima profile. The targets:

| Name | Image | Init | `sshd` service |
|---|---|---|---|
| `debian12` | `debian:12` | systemd | `ssh` |
| `ubuntu2404` | `ubuntu:24.04` | systemd | `ssh` |
| `ubuntu2604` | `ubuntu:26.04` | systemd | `ssh` |
| `alpine3` | `alpine:3.20` | OpenRC | `sshd` |
| `fedora44` | `fedora:44` (dnf5) | systemd | `sshd` |
| `rocky9` | `rockylinux/rockylinux:9` (dnf4) | systemd | `sshd` |

`ubuntu2604` is what a 26.04 server is: its `sudo` is sudo-rs (the others have classic sudo, and
alpine3 doas as well), systemd 259 and OpenSSH 10. sudo-rs ignores `Defaults requiretty`, so the
requiretty tests run on ubuntu2404 only.

`fedora44` and `rocky9` are built from one directory, `images/dnf`, with the base image as a build
argument. They install from a repository inside the image and from nowhere else (the distribution's
own are disabled), so their tests need no network; only building the image does. `make-repo.sh` there
lists what it holds: the distribution's packages the tests install, and small packages of its own in
several versions, with a provided name, an obsoleted package and a signed one. A test that needs
another package adds it there, and `reset` rebuilds. Neither has Python beyond the one Rocky's dnf is
written in, so a test that needs it belongs on another target. Out of reach in a container: an
upgraded kernel and the reboot it asks for, SELinux, and firewalld, which is not installed.

Each has two users, both with key-only SSH login (password login is off):

- `fettle`: passwordless `sudo`.
- `fettlepw`: `sudo` needs the password `fettlepw`.

## Bringing them up

Needs `colima` and the `docker` CLI. From this directory:

    ./targets.zsh up                  all targets
    ./targets.zsh up debian12 alpine3 some of them
    ./targets.zsh status
    ./targets.zsh ssh-config
    ./targets.zsh reset debian12      recreate one fresh
    ./smoke.zsh                       check every running target

`up` starts the colima profile if it is stopped (2 CPUs, 4 GiB, 30 GiB disk, docker runtime),
generates a test keypair, builds the images, starts the containers, and waits until SSH answers. It
is idempotent: a running target is left alone. Everything is addressed with
`docker --context colima-fettle`; set `FETTLE_COLIMA_PROFILE` or `FETTLE_DOCKER_CONTEXT` to change
that. The `default` docker context is never used.

The systemd targets run `--privileged` with the host cgroup namespace (cgroup v2), so they are
throw-away machines; never publish their ports beyond `127.0.0.1`. Each maps its port 22 to a
dynamic port on `127.0.0.1`, which `status` and `ssh-config` report.

## Containers that restart

A test that restarts its host takes a container of its own, as the targets are shared:

    ./targets.zsh restartable debian12 <name>   start one from a target's image, print its ssh config
    ./targets.zsh remove <name>                 remove it

Docker starts it again whenever its init ends (`--restart always`), on one port chosen when it is
made, so `reboot` inside it cuts the connection and brings it back with its files as they were, and
`/run` empty on the systemd ones. The restart ends the container's processes only. Its kernel, the
virtual machine's, goes on running: a machine's new boot id, and a kernel changed by an upgrade, are
out of reach here.

## How tests use them

The keypair, the known_hosts file and the generated config live in the state directory, which
`./targets.zsh state-dir` prints. The containers are one set for the machine and accept only the
key they were built with, so the state is one directory for every worktree of the repository:
`fettle-integration` under its common git directory (`git rev-parse --git-common-dir`), or the
directory `FETTLE_INTEGRATION_STATE` names. Where the shared directory does not exist yet and the
main worktree has a keypair in `tests/integration/.state` (where the state was once kept), that
keypair is copied, so containers built with it still answer; known_hosts starts empty. A checkout that is not a git repository
keeps its state in `tests/integration/.state`.

`ssh-config` prints a `~/.ssh/config`-style block per running target, and `up` also writes it to
`ssh_config` in the state directory:

    Host fettle-debian12            user fettle, passwordless sudo
    Host fettle-debian12-pw         user fettlepw, sudo with a password

(and likewise `fettle-ubuntu2404`, `fettle-ubuntu2604`, `fettle-alpine3`, `fettle-fedora44`,
`fettle-rocky9`). Each block names the mapped port, the test
private key, `StrictHostKeyChecking accept-new`, and a known_hosts file in the state directory. A test run
reads the file, or runs `ssh -F "$(./targets.zsh state-dir)/ssh_config" fettle-debian12 ...`, and
uses `reset <name>` to
get a pristine machine. A recreated container has a new host key; `up` and `reset` drop the old
known_hosts entry for the port.

The state directory is inside the git directory, and `.state/` is git-ignored; no private key is
committed.

fettle's own SSH tests (`tests/ssh_integration_tests.avin`, and `tests/dnf_integration_tests.avin` for
the dnf targets, `tests/apps_integration_tests.avin` for what pip and npm install,
`tests/pkg_extras_integration_tests.avin` for debconf, held packages and `host.hasPackage`; every
test named `ssh target: …`) read
the state directory's `ssh_config`, finding it as `targets.zsh` does. Without it, or with a target that does not answer, each says it is skipped and
passes. To run them for real, from the repository root:

    tests/integration/run.zsh             up, then `avin test . "ssh target"`, a skip failing
    tests/integration/run.zsh "become"    only the tests whose names hold "become"

Some tests change their target: they add users (`fettletty…`, `fettlettypw…`, with `requiretty`),
groups, files, directories and cron jobs, and doas on alpine3. The targets are shared by every test
run on the machine, several at a time, so every name a test makes carries a token of its run
(process and time, from `named` and `account` in `ssh_integration_tests.avin`; a new test uses them
for each name it creates) and the test removes what it made. What a run cannot make its own stays
shared: the packages and services it installs (`nginx`, `cron`, the dnf targets' `fettle-…` packages), the doas rule for `fettle`, and the
crontabs and `/etc/cron.d`, in which a test looks only at its own jobs. fettle's own state (the
pending-trigger record and the apply lock) goes in `run.zsh`'s per-run directory under
`/var/lib/fettle` and `~/.local/state/fettle`, which the test-only `FETTLE_TEST_STATE` names and
`run.zsh` removes afterwards. `reset <name>` gives a fresh
target. A test reads a target through `outOf`, which runs its script in the C locale, as a locale
test may make another locale the target's default while other tests run.

## Tearing down

    ./targets.zsh down            remove the containers
    colima stop fettle            stop the VM, keeping images and disk
    colima delete fettle          remove the VM and all its images
