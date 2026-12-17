#!/usr/bin/env zsh
# Runs fettle's SSH integration tests: brings the targets up (idempotent), then runs only the tests
# whose names hold "ssh target" (or the filter given), with FETTLE_INTEGRATION=required so that a
# target that does not answer fails the run rather than being skipped.
#
#   tests/integration/run.zsh [filter]
#
# The tests find the targets' ssh_config in the state directory `targets.zsh state-dir` prints (the
# repository's shared one, or FETTLE_INTEGRATION_STATE), as `targets.zsh up` writes it.
# FETTLE_TEST_STATE gives the run a state directory of its own on each target (decision 294), under
# root's and the login user's, so its pending records and apply locks are apart from other runs';
# those directories are removed from every target afterwards, however the tests ended.
# The targets are left running; `targets.zsh down` and `colima stop fettle` tear them down.

setopt err_exit no_unset pipe_fail
zmodload zsh/datetime

here=${0:A:h}
repo=${here:h:h}

$here/targets.zsh up
config=$($here/targets.zsh state-dir)/ssh_config
run_state=run-$$-$EPOCHSECONDS

clean_state() {
  local host
  for host in $(awk '$1 == "Host" { print $2 }' $config); do
    ssh -F $config -o ConnectTimeout=5 $host \
      "sudo -n rm -rf /var/lib/fettle/$run_state; rm -rf ~/.local/state/fettle/$run_state" \
      </dev/null >/dev/null 2>&1 || true
  done
}

cd $repo
result=0
FETTLE_TEST_STATE=$run_state FETTLE_INTEGRATION=required avin test . "${1:-ssh target}" || result=$?
clean_state
exit $result
