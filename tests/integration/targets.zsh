#!/usr/bin/env zsh
# Integration targets for fettle: containers reached over SSH, run in the colima profile "fettle".
#
#   targets.zsh up [names...]     build and start targets (all when none named); idempotent
#   targets.zsh down              remove every target container
#   targets.zsh status            one line per target: state, mapped port
#   targets.zsh ssh-config        print a ~/.ssh/config block for the running targets
#   targets.zsh reset <name>      recreate a target fresh
#   targets.zsh restartable <target> <name>
#                                 start a container of its own from a target's image, which comes
#                                 back when it restarts itself, and print its ssh_config block
#   targets.zsh remove <name>     remove that container
#
#   targets.zsh state-dir         print the directory holding the keypair, known_hosts and ssh_config
#
# Environment: FETTLE_COLIMA_PROFILE (default fettle), FETTLE_DOCKER_CONTEXT (default
# colima-$FETTLE_COLIMA_PROFILE). The `default` docker context is never used.
# FETTLE_INTEGRATION_STATE names the state directory. The containers are one set for the machine
# and accept only the key they were built with, so by default the state is one directory for every
# worktree of the repository: `fettle-integration` under its common git directory. A checkout that
# is not a git repository keeps it in `.state` beside this script.

setopt err_exit no_unset pipe_fail

here=${0:A:h}

# The state directory: the one named by the environment, or the repository's shared one. Where the
# shared one does not exist yet and the main worktree holds a keypair in its own `.state` (where the
# state was once kept), that keypair is copied, so that containers built with it still answer; the
# old directory is left as it is.
state_dir() {
  local common legacy
  if [[ -n ${FETTLE_INTEGRATION_STATE:-} ]]; then
    print -r -- ${FETTLE_INTEGRATION_STATE:A}
    return 0
  fi
  common=$(git -C $here rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || {
    print -r -- $here/.state
    return 0
  }
  legacy=${common:h}/tests/integration/.state
  if [[ ! -e $common/fettle-integration && -f $legacy/id_ed25519 ]]; then
    # Only the keypair: the old config names files by their old place, and the old known_hosts may
    # hold the keys of containers another worktree has since recreated; both are made anew.
    mkdir -p $common/fettle-integration
    cp -p $legacy/id_ed25519 $legacy/id_ed25519.pub $common/fettle-integration/
  fi
  print -r -- $common/fettle-integration
}

stdir=$(state_dir)
profile=${FETTLE_COLIMA_PROFILE:-fettle}
ctx=${FETTLE_DOCKER_CONTEXT:-colima-$profile}
all_targets=(debian12 ubuntu2404 ubuntu2604 alpine3 fedora44 rocky9)
prefix=fettle-target-

# The targets built from `images/dnf`, each with its base image; another is built from the directory
# of its own name.
typeset -A dnf_base
dnf_base=(fedora44 fedora:44 rocky9 rockylinux/rockylinux:9)

dk() { docker --context $ctx "$@" }

die() { print -u2 -- "targets: $*"; exit 1 }

valid_name() {
  [[ ${all_targets[(Ie)$1]} -gt 0 ]] || die "unknown target '$1' (known: ${all_targets[*]})"
}

ensure_colima() {
  if ! colima status -p $profile >/dev/null 2>&1; then
    print -u2 "starting colima profile $profile"
    # `--activate=false`: starting the profile must not make it the user's current docker context;
    # every docker call here names its context.
    colima start $profile --cpu 2 --memory 4 --disk 30 --runtime docker --activate=false >&2
  fi
  dk info >/dev/null 2>&1 || die "docker context $ctx does not answer"
}

ensure_key() {
  mkdir -p $stdir
  if [[ ! -f $stdir/id_ed25519 ]]; then
    ssh-keygen -q -t ed25519 -N "" -C fettle-integration -f $stdir/id_ed25519
  fi
  touch $stdir/known_hosts
}

# The container's mapped port on 127.0.0.1, or nothing.
port_of() {
  dk port $prefix$1 22/tcp 2>/dev/null | head -n 1 | sed 's/.*://' || true
}

is_running() {
  [[ "$(dk inspect -f '{{.State.Running}}' $prefix$1 2>/dev/null || true)" == true ]]
}

run_args() {
  case $1 in
    alpine3) print -- "--privileged" ;;
    *) print -- "--privileged --cgroupns=host --tmpfs /run --tmpfs /run/lock --tmpfs /tmp" ;;
  esac
}

write_config() {
  ssh_config_block > $stdir/ssh_config
}

ssh_config_block() {
  local n p
  for n in $all_targets; do
    is_running $n || continue
    p=$(port_of $n)
    [[ -n $p ]] || continue
    print -- "Host fettle-$n"
    print -- "  HostName 127.0.0.1"
    print -- "  Port $p"
    print -- "  User fettle"
    print -- "  IdentityFile $stdir/id_ed25519"
    print -- "  IdentitiesOnly yes"
    print -- "  PasswordAuthentication no"
    print -- "  StrictHostKeyChecking accept-new"
    print -- "  UserKnownHostsFile $stdir/known_hosts"
    print -- "  LogLevel ERROR"
    print -- "  ConnectTimeout 5"
    print -- ""
    print -- "Host fettle-$n-pw"
    print -- "  HostName 127.0.0.1"
    print -- "  Port $p"
    print -- "  User fettlepw"
    print -- "  IdentityFile $stdir/id_ed25519"
    print -- "  IdentitiesOnly yes"
    print -- "  PasswordAuthentication no"
    print -- "  StrictHostKeyChecking accept-new"
    print -- "  UserKnownHostsFile $stdir/known_hosts"
    print -- "  LogLevel ERROR"
    print -- "  ConnectTimeout 5"
    print -- ""
  done
}

start_one() {
  local n=$1 p i image=$here/images/$1
  local -a base
  if (( ${+dnf_base[$n]} )); then
    image=$here/images/dnf
    base=(--build-arg BASE=${dnf_base[$n]})
  fi
  if is_running $n; then
    print "$n: already running"
    return 0
  fi
  dk rm -f $prefix$n >/dev/null 2>&1 || true
  print "$n: building image"
  dk build -q -t fettle-target-img-$n --build-arg "PUBKEY=$(<$stdir/id_ed25519.pub)" $base \
    $image >/dev/null
  print "$n: starting"
  dk run -d --name $prefix$n --hostname $n --label fettle.target=$n \
    ${=$(run_args $n)} -p 127.0.0.1::22 fettle-target-img-$n >/dev/null
  p=$(port_of $n)
  [[ -n $p ]] || die "$n: no mapped port"
  ssh-keygen -q -R "[127.0.0.1]:$p" -f $stdir/known_hosts >/dev/null 2>&1 || true
  write_config
  for i in {1..60}; do
    if ssh -F $stdir/ssh_config fettle-$n true >/dev/null 2>&1; then
      print "$n: ssh ready on 127.0.0.1:$p"
      return 0
    fi
    sleep 1
  done
  dk logs --tail 30 $prefix$n >&2 || true
  die "$n: ssh not ready after 60 s"
}

cmd_up() {
  local names=("$@") n
  (( $#names )) || names=($all_targets)
  for n in $names; do valid_name $n; done
  ensure_colima
  ensure_key
  for n in $names; do start_one $n; done
  write_config
}

cmd_down() {
  local ids
  colima status -p $profile >/dev/null 2>&1 || { print "colima profile $profile is not running; nothing to remove"; return 0 }
  ids=$(dk ps -aq --filter label=fettle.target)
  [[ -z $ids ]] || dk rm -f ${=ids} >/dev/null
  rm -f $stdir/ssh_config
  print "targets removed"
}

cmd_status() {
  local n p st
  if ! colima status -p $profile >/dev/null 2>&1; then
    print "colima profile $profile: stopped"
    return 0
  fi
  for n in $all_targets; do
    if is_running $n; then
      p=$(port_of $n)
      print "$n: running 127.0.0.1:$p"
    else
      print "$n: down"
    fi
  done
}

cmd_ssh_config() {
  colima status -p $profile >/dev/null 2>&1 || return 0
  ssh_config_block
}

cmd_reset() {
  [[ $# -eq 1 ]] || die "usage: targets.zsh reset <name>"
  valid_name $1
  ensure_colima
  ensure_key
  dk rm -f $prefix$1 >/dev/null 2>&1 || true
  start_one $1
  write_config
}

# A container of its own for a test that restarts it, from the image of the running target $1, named
# $2: docker starts it again whenever its init ends, on one port of its own, as a machine's reboot
# brings it back. Prints its ssh_config block, with a known_hosts file beside the shared one.
cmd_restartable() {
  [[ $# -eq 2 && $2 == [a-z0-9]* ]] || die "usage: targets.zsh restartable <target> <name>"
  valid_name $1
  local name=$2 p i known=$stdir/known_hosts-$2
  dk image inspect fettle-target-img-$1 >/dev/null 2>&1 || die "$1 is not up"
  # Docker picks a new port at every start of a container published on port 0, so one is chosen here.
  for i in {1..20}; do
    p=$(( 20000 + RANDOM % 12000 ))
    dk run -d --name $prefix$name --hostname $name --label fettle.restartable=$name --restart always \
      ${=$(run_args $1)} -p 127.0.0.1:$p:22 fettle-target-img-$1 >/dev/null 2>&1 && break
    dk rm -f $prefix$name >/dev/null 2>&1 || true
    p=
  done
  [[ -n $p ]] || die "$name: no container could be started"
  rm -f $known
  print -- "Host fettle-$name\n  HostName 127.0.0.1\n  Port $p\n  User fettle\n  IdentityFile $stdir/id_ed25519" \
    "\n  IdentitiesOnly yes\n  StrictHostKeyChecking accept-new\n  UserKnownHostsFile $known\n  ConnectTimeout 5" \
    > $known.config
  for i in {1..60}; do
    if ssh -o LogLevel=ERROR -F $known.config fettle-$name true >/dev/null 2>&1; then
      cat $known.config
      return 0
    fi
    sleep 1
  done
  die "$name: ssh not ready after 60 s"
}

# Removes the container `restartable` made under the name $1.
cmd_remove() {
  [[ $# -eq 1 ]] || die "usage: targets.zsh remove <name>"
  [[ -n "$(dk ps -aq --filter label=fettle.restartable=$1)" ]] || die "no restartable container '$1'"
  dk rm -f $prefix$1 >/dev/null
  rm -f $stdir/known_hosts-$1 $stdir/known_hosts-$1.config
}

cmd=${1:-}
(( $# )) && shift
case $cmd in
  up) cmd_up "$@" ;;
  down) cmd_down ;;
  status) cmd_status ;;
  ssh-config) cmd_ssh_config ;;
  reset) cmd_reset "$@" ;;
  restartable) cmd_restartable "$@" ;;
  remove) cmd_remove "$@" ;;
  state-dir) print -r -- $stdir ;;
  *) print -u2 "usage: targets.zsh up [names...] | down | status | ssh-config | reset <name> | restartable <target> <name> | remove <name> | state-dir"; exit 2 ;;
esac
