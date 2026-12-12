# fettle

Agentless configuration management with its own typed, total language, written in
[Avin](https://github.com/avin-lang/avin). A program in `.fettle` files describes the state a set of
machines should be in; `fettle` checks it, connects to each machine over SSH, shows what differs as
a plan, and changes only that.

The design is [`docs/design.md`](docs/design.md). The front end exists: the lexer, the parser, the
checker, the evaluator into the resource graph, templates and the formatter, the facts of this
machine through a local transport, the engine that plans and applies every phase 1 kind, and the
SSH transport with `become`. `plan` and `apply` run against one host of the inventory over SSH, or
against this machine with `--local`; several hosts in one run (lists, groups, patterns, batches)
are not reached yet and are refused.

```
fettle check [<vault options>] [dir]
fettle fmt [--check] [files or directories…]
fettle graph --facts <fixture.json> --host <name> [<vault options>] [dir]
fettle facts --local [--json]
fettle facts <host> [--json] [--dir d] [--ssh-config f] [--known-hosts f] [--accept-new]
fettle trust <host> [--yes] [--dir d] [--ssh-config f] [--known-hosts f]
fettle plan <host> [--dir d] [--ssh-config f] [--known-hosts f] [--accept-new] [<vault options>]
fettle plan --local [--host <name>] [<vault options>] [dir]
fettle apply <host> [--yes] [--dir d] [--ssh-config f] [--known-hosts f] [--accept-new] [<vault options>]
fettle apply --local [--host <name>] [--yes] [<vault options>] [dir]
fettle vault create|edit|view|encrypt|decrypt|rekey [<vault options>] <file>
fettle help [<command>]
fettle --version
```

- `fettle --help` (or `-h`, or `fettle help`) prints these forms; `fettle <command> --help` (or
  `fettle help <command>`) prints one command's forms and what it does; `fettle --version` prints the
  version. A usage error is two lines, the mistake and where the command's help is, and exits 2.
- A project's directory may be written any way a directory can be: absolute or relative, `.`, `..`,
  with a trailing slash, through a symbolic link; where a command takes one and none is given it is
  the current directory. A directory that holds no `.fettle` file is an error that names it.
- `check` parses and checks every `.fettle` file and `.tmpl` template of the project in `dir`, and
  renders each diagnostic with its source excerpt. A name stands for one thing: a module's types,
  functions, roles, values, groups and hosts and the names a file imports share one namespace, and
  no binding shadows another. A name is letters, digits and `_`; it holds no `-`. A clean check
  ends with one line on standard output saying what was checked, `checked site: 4 files, 1
  template, 3 hosts`, and exits 0; with an error it exits 1.
- `fmt` writes each file in its canonical form; a directory stands for every `.fettle` file under
  it, and with no argument it is the current directory. `--check` writes nothing: it names the files
  that are not in their canonical form and exits 1 when there is any.
- `graph` evaluates the program for one host against a fact fixture and prints the resource graph.
- `facts --local` runs the facts script on this machine and prints its facts; `--json` prints them
  in the form of a fact fixture, so its output can be passed to `graph --facts`.
- `facts <host>` gathers a host's facts over SSH, as its login user. `<host>` is a host of the
  inventory in `--dir` (the current directory by default), reached as its `connect` settings say
  (`user`, `port`, `key`, `password`, `hostKey`), or else `[user@]host[:port]`, where `host` may be an
  alias of `~/.ssh/config` (or of `--ssh-config`).
- `trust <host>` shows the fingerprint of a host key the known-hosts file does not list and, once
  confirmed (`--yes` confirms at once), records it. A key that changed is refused; remove the old
  line with `ssh-keygen -R` first.
- `plan <host>` and `apply <host>` plan and apply the program for one host of the inventory in
  `--dir` over SSH; with `--local` they do it on this machine (below).

## Reaching a host

The SSH transport is [avin-lang/ssh](https://github.com/avin-lang/ssh) (libssh2), linked statically
with its OpenSSL, so running `fettle` needs neither; building needs them (`brew install libssh2`).

- **One session per host**, every script an exec on it of `exec /bin/sh -c '<script>'`, never the
  login shell; a file reaches the host as bytes on the script's standard input.
- **Host keys are strict** against `~/.ssh/known_hosts` (or the configuration's `UserKnownHostsFile`,
  or `--known-hosts`). An inventory `hostKey = "SHA256:…"` pins the key and reads no file;
  `--accept-new`, or `StrictHostKeyChecking accept-new` in the configuration, records a new host's
  key and still refuses a changed one.
- **Logging in**: the SSH agent first (unless `IdentitiesOnly yes`), then the inventory's `key`, then
  the configuration's `IdentityFile`s (else `~/.ssh/id_ed25519`, `id_ecdsa`, `id_rsa`), a key under a
  passphrase tried again with `FETTLE_SSH_PASSPHRASE` or one typed at the terminal, then `password`.
- **`~/.ssh/config`** fills in what the inventory leaves out: `HostName`, `Port`, `User`,
  `IdentityFile`, `ProxyJump`, `ConnectTimeout` (else ten seconds), `ServerAliveInterval` (else 30 s).
  Through a `ProxyJump` the login is the configuration's own: the agent, then key files without a
  passphrase.
- **`become`**: `Sudo` runs `sudo -n`, `SudoPassword(secret)` runs `sudo -k -S -p ''` with the password
  as the first line of standard input and the script's own input after it, byte for byte (the
  password is checked once first, alone), `Doas` runs `doas -n`, `NoBecome` runs as the login user. A
  sudo or doas that refuses, wants a password, refuses the password or wants a terminal
  (`requiretty`) is an error saying which, never a failed script. A connection's secrets (`password`,
  `SudoPassword`'s) are read as a run reads any secret; one from `secret.vault` is read by `plan`
  and `apply`, which take the vault options, and refused by `facts` and `trust`, which take none.

Failures are `TransportError`s of a kind: `Unreachable` (DNS, refused, timed out, not SSH),
`HostKeyRefused`, `LoginRefused`, `BecomeRefused` and `Broken` (the session failed mid-run).

The modules under the front end:

- `shell`: `Command` (a program and its argument words, or `sh"…"` shell text), exact POSIX
  quoting (context-aware for `sh"…"` interpolations), and the probe script that runs many commands in one round trip with its output parser.
- `facts`: the read-only facts script (`uname`, `id`, `/etc/os-release`), its parser into `Facts`,
  and the JSON form fixtures use.
- `transport`: the `Transport` trait (run a script with bytes on its standard input, close),
  `LocalTransport`, which runs `/bin/sh` here, `SshTransport`, and `BecomeTransport`, which runs every
  script of the transport under it as another user.
- `hosts`: how a host named on the command line is reached, from the inventory or ad hoc.
- `engine`: the plan, apply and verify loop over any `Transport`, the `Provider` trait each kind
  implements, the `file`, `directory`, `symlink`, `lineInFile`, `user`, `group`, `command`, `download`,
  `archive`, `package`, `service`, `aptRepository` and `cron` providers, and the pending-trigger record.

## Plan and apply

`fettle plan <host>` connects to a host of the inventory as its `connect` settings say, gathers its
facts, evaluates the program for it, probes every resource in one round trip, and prints what would
change. Every script, the facts' among them, runs as root the way the host's `become` says, or as
the login user where it has none. The host is one host of the inventory by name: a list (`web,db`),
a group or a pattern is refused, as is a name the inventory does not have. A host that cannot be used
ends the run with exit status 1 and one line saying which trouble it is:

```
fettle: web1: unreachable: ssh deploy@10.0.0.11:22: …
fettle: web1: its host key is not trusted: ssh deploy@10.0.0.11:22: …; if that is its key, record it with `fettle trust`
fettle: web1: the login was refused: ssh deploy@10.0.0.11:22: …
fettle: web1: its scripts cannot run as root: become root: sudo needs a password to run as `root`, …
```

`fettle plan --local` does the same on this machine, with no connection: the program of one host of
the inventory (`--host`, or the only one) against this machine's facts:

```
me (macos 15.1, arm64)
  + directory /srv/site                             mode 0750
  ~ file /srv/site/index.html
      @@ -2 +2 @@
      -<h1>Old</h1>
      +<h1>New</h1>

Plan: 1 host; 1 to create, 1 to change, 0 to remove, 0 actions.
```

The kinds with providers so far (a resource of another kind is an `x` line):

| Kind | Title | Fields | Providers |
|---|---|---|---|
| `file` | path | `content` (string or secret) or `source`, `owner`, `group`, `mode`, `validate`, `present` | POSIX shell |
| `directory` | path | `owner`, `group`, `mode`, `present` | POSIX shell |
| `symlink` | path | `target`, `present` | POSIX shell |
| `lineInFile` | path | `line` (required), `validate`, `present` | POSIX shell and `awk` |
| `user` | name | `present`, `uid`, `group`, `groups` (exclusive), `shell`, `home`, `system`, `authorizedKeys` (exclusive), `password` (a crypt hash, string or secret) | shadow utilities or busybox |
| `group` | name | `present`, `gid`, `system` | shadow utilities or busybox |
| `command` | name | `run` (required), `creates`, `unless`, `onlyIf`, `always`; action `run` | POSIX shell |
| `download` | path | `url`, `sha256` (both required), `owner`, `group`, `mode` | `curl` or `wget` |
| `archive` | path (the kept archive) | `url` or `source`, `sha256`, `into` (both required), `creates` | `tar` with `gzip`, `xzcat` or `bzip2`, or `unzip`; `curl` or `wget` for a `url` |
| `package` | name | `present`, `version` (exact or `latest`), `refresh` (index age, `1h`) | apt (Debian, Ubuntu), dnf (RHEL family, Fedora), apk (Alpine) |
| `service` | name | `running`, `enabled`; actions `start`, `stop`, `restart`, `reload` | systemd, OpenRC |
| `aptRepository` | name | `uris`, `suites`, `components`, `architectures`, `key` (URL), `keySha256`, `present` | apt (a deb822 `.sources` file and its key) |
| `cron` | name | `schedule`, `command` (both needed unless `present = false`), `user` (`root`), `present` | a file in `/etc/cron.d` (Vixie cron, cronie), or the user's crontab (BusyBox crond) |

An `archive` is titled by where the archive is kept on the host; its format is that path's suffix
(`.tar.gz`/`.tgz`, `.tar.xz`/`.txz`, `.tar.bz2`/`.tbz2`/`.tbz`, `.tar`, `.zip`):

```
archive "/srv/dl/app-1.2.tar.gz"
  url = "https://example.com/app-1.2.tar.gz"
  sha256 = "…"
  into = "/opt/app"
  creates = "/opt/app/app-1.2/bin/app"
```

The archive is fetched (or, with `source`, uploaded from this machine) beside its path, checked
against `sha256` before anything is unpacked, unpacked into `into` (made if missing), and only then
kept at its path, which is how a second apply knows there is nothing to do. When `into` is empty or
`creates` is missing it is unpacked again from the kept archive, without fetching; a new `sha256`
unpacks over the tree, and files the old archive left stay. A host without the tool a format needs
plans the archive with `(unzip is not installed yet)` and the apply stops naming the package.

A scheduled job is a `cron`, known by its name, so applying it again changes that one job and never
adds a second:

```fettle
cron "backup"
  schedule = "0 3 * * *"
  user = "deploy"
  command = sh"/usr/local/bin/backup --all >/dev/null 2>&1"
```

`schedule` is cron's five fields (minute, hour, day of the month, month, weekday) or one of
`@reboot`, `@hourly`, `@daily`, `@midnight`, `@weekly`, `@monthly`, `@yearly`, `@annually`; one that
cron could not read is an error of `fettle check`. `command` is one line of shell (`sh"…"`, or
`cmd(…)` for quoted words); a `%` in it is the character itself, whichever cron runs it. The name is
letters, digits, `_` and `-`. Where cron reads `/etc/cron.d` (Debian, Ubuntu, the RHEL family) the job
is the file `/etc/cron.d/<name>` and no other file there is touched. BusyBox crond (Alpine as
installed) reads only crontabs, so there the job is a marked pair of lines in its user's crontab,
changed where it stands, and every other line of the crontab is kept in its order. `present = false`
removes the job. A job comes after the `user` it runs as; the cron daemon is the program's to install
and start (`package "cron"`, `service "cron"`), and a host without one fails the job saying so. There
is no field for a job's environment (`PATH`, `MAILTO`) yet: set what the command needs in the command.

A host's packages are probed in one command and those next to each other install in one
transaction; the package index is refreshed at most once a run. Packages come after every
`aptRepository`, and a changed repository refreshes the index itself. A restart asked for in the same
run as a reload or a start does both.

A `lineInFile` is one line of a file whose other lines are not the program's: a file a package
installed, or one the host's administrator keeps.

```
val root = lineInFile "/etc/ssh/sshd_config"
  line = "PermitRootLogin no"
  validate = cmd("sshd", "-t", "-f", staged)

service "ssh"
  on root -> reload
```

The file is as declared when any of its lines is the line, compared whole and byte for byte (a
carriage return at a line's end set aside, so a CRLF file is matched); otherwise the line is added at
the end, ending as the file's last line does. `present = false` removes every line that is the line.
The changed file is staged beside the file with its owner, group and mode, checked by `validate`, and
moved into place. The file is never created or removed: a line for a file that is not there plans as
`1 line added (no such file yet)`, for a file a package brings in the same run, and fails at apply if
it is still not there. A symlink is not edited through. A resource's identity is its kind and title,
so a path takes one `lineInFile`, and one whose path a `file` with `content` or `source`, a
`download`, a `symlink` or a `directory` declares is an error (`E0403`); a `file` that declares only
attributes may share its path, and the line comes after it. Replacing a line that matches a pattern
(the design's `match`) is not implemented.

`+` creates, `~` changes (a line diff for text under 256 KiB), `-` removes (`present = false`), `>`
runs an action a trigger asked for or a command its guards say will run, `!` a command that runs
every time, `x` is a resource that cannot be planned. A secret is shown as
`(secret)`, never its content. `plan` exits 0 when nothing would change, 2 when something would, 1 on
an error.

`fettle apply <host>` (or `fettle apply --local`) prints the plan, asks at a terminal (`--yes` skips the question; away from a
terminal it is required), then applies each resource in order: probed again, changed, and probed once
more to verify it. A resource that fails skips only what depends on it. A file's content travels on
standard input to a temporary file beside the target, is checked by `validate` (`%s` names the staged
file) and moved into place, so a file that does not validate never replaces a working one. Before a
change that triggers an action, the action is written to the host's pending record
(`/var/lib/fettle/pending`, or `~/.local/state/fettle/pending` for a non-root login), and it is
cleared once the action has run, so an action a failed run left behind runs on the next one. `apply`
exits 0 when everything applied and 1 when anything failed.

## Secrets in a vault

A vault (`*.vault`) holds named secrets sealed under a passphrase, and is committed beside the
program. Its plaintext is one secret a line, in Fettle's own string syntax:

```
dbPassword = "hunter2"
tlsKey = """
  -----BEGIN PRIVATE KEY-----
  …
  -----END PRIVATE KEY-----
  """
```

A program reads one with `secret.vault("secrets.vault", "dbPassword")`, the file relative to the
file that names it. The value is a `secret`: never printed, compared or interpolated.

```
fettle vault create|edit|view|encrypt|decrypt|rekey [<vault options>] <file>
```

- `create` and `edit` open the plaintext in `$VISUAL` or `$EDITOR` (else `vi`) inside a fresh `0700`
  directory, seal it again with a new salt and nonce, and remove the plaintext. Text that does not
  read is offered for editing again, never saved.
- `view` prints the plaintext; `encrypt` and `decrypt` seal or open a file in place; `rekey` seals it
  under a new passphrase, from `--new-vault-password-file` or typed twice.
- The passphrase comes from `--vault-password-file <file>`, then `--vault-password-command <command>`,
  then `FETTLE_VAULT_PASSWORD`, else it is asked at the terminal without echo.
- `fettle check` checks the names a program reads when a passphrase is at hand without asking;
  `fettle graph` always does, asking if it must.

The file is text, so git diffs it as text: a header line
`$FETTLE_VAULT;1;XCHACHA20-POLY1305;ARGON2ID;<ops>;<mem>`, then base64 lines of 76 characters. The key
is derived with Argon2id and the text sealed with XChaCha20-Poly1305, the header bound to it, both
from [libsodium](https://libsodium.org), which is linked into `fettle` statically: building needs
libsodium (`brew install libsodium`; Debian's `libsodium-dev`), running does not.

## Tests and examples

`tests/examples/site` holds the design's examples 2.1, 2.2, 2.3 and 2.5 as one project, and
`tests/golden` the graphs they evaluate to on Debian and Alpine.

```
avin test .
avin run . -- check tests/examples/site
avin run . -- graph --facts tests/fixtures/debian12.json --host web1 tests/examples/site
avin run . -- facts --local
```

The SSH tests run against containers (`tests/integration/README.md`). Without them they say they are
skipped and pass; with them, one command brings them up and runs only those tests, failing where a
target does not answer:

```
tests/integration/run.zsh
```

fettle depends on [avin-lang/parsing](https://github.com/avin-lang/parsing) 0.6.0 for its parsing
of token streams.
