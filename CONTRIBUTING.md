# Contributing to fettle

fettle is written in [Avin](https://github.com/avin-lang/avin). The language is specified in
[`docs/design.md`](docs/design.md); the user documentation is the site
[fettleops.sh](https://fettleops.sh), whose source is
[fettleops/fettleops.sh](https://github.com/fettleops/fettleops.sh).

## Building

Building needs the Avin compiler, and libssh2 and libsodium, which are linked into `fettle`
statically (running the binary needs neither):

```
brew install avin-lang/tap/avin
brew install libssh2 libsodium
avin build . -o fettle
```

On Debian, libsodium is `libsodium-dev`. fettle depends on
[avin-lang/parsing](https://github.com/avin-lang/parsing) 0.6.0 for its parsing of token streams,
and on [avin-lang/ssh](https://github.com/avin-lang/ssh) for its SSH transport.

## Tests

```
avin test .
avin run . -- check tests/examples/site
avin run . -- graph --facts tests/fixtures/debian12.json --host web1 tests/examples/site
avin run . -- facts --local
```

`tests/examples/site` holds the design's examples 2.1, 2.2, 2.3 and 2.5 as one project, and
`tests/golden` the graphs they evaluate to on Debian and Alpine. `tests/golden/synopsis.txt` is
every form `fettle --help` prints; the documentation site's build checks its command line page
against it.

The SSH tests run against containers (`tests/integration/README.md`). Without them they say they
are skipped and pass; with them, one command brings them up and runs only those tests, failing where
a target does not answer:

```
tests/integration/run.zsh
```

`tests/grammar_tests.avin` holds the TextMate grammars in `grammars/` to the language: their
keyword, resource-kind and directive lists equal to the lexer's, parser's and checker's, and their
comments (`//`, and `/* … */` nesting) equal to the lexer's. The documentation site copies the
grammars for its highlighting, and its build fails when its copies drift.

## Examples

`examples/ubuntu-vps` and `examples/rhel-vps` are the programs the site's
[examples](https://fettleops.sh/examples/) walk through. The site quotes each file verbatim and its
build fails when one changes, so a change to an example goes with a change to its page. Each
database password is in the example's `secrets.vault`, whose passphrase is not in the repository:
make your own with `fettle vault create`.

## The source

The modules under the front end (the lexer, parser, checker, evaluator, templates and formatter):

- `shell`: `Command` (a program and its argument words, or `sh"…"` shell text), exact POSIX quoting
  (context-aware for `sh"…"` interpolations), and the probe script that runs many commands in one
  round trip, with its output parser.
- `facts`: the read-only facts script (`uname`, `id`, `/etc/os-release`, `/proc`, `/sys`), its parser
  into `Facts` (`network.avin` the interfaces and routes, `machine.avin` the mounts and hypervisor),
  and the JSON form fixtures use.
- `transport`: the `Transport` trait (run a script with bytes on its standard input, close),
  `LocalTransport`, which runs `/bin/sh` here, `SshTransport`, and `BecomeTransport`, which runs
  every script of the transport under it as another user. Failures are `TransportError`s of a kind:
  `Unreachable`, `HostKeyRefused`, `LoginRefused`, `BecomeRefused` and `Broken`.
- `hosts`: how a host named on the command line is reached, from the inventory or ad hoc, and which
  hosts a target selection names.
- `engine`: the plan, apply and verify loop over any `Transport`, the `Provider` trait each kind
  implements, the providers of the built-in kinds, and the pending-trigger record.

## Releasing

`scripts/release.sh <version> --out <dir>` builds the release tarball
`fettle-<version>-darwin-arm64.tar.gz`. It refuses unless the tree is clean and both `avin.hocon`'s
package version and `val version` in `dev/avinlang/fettle/version/version.avin` are `<version>`.
Between releases both stay at the last release's, and a manifest's `fettle` is compared with it. It
checks that the built `fettle --version` prints `fettle <version>`, that `otool -L` lists only `/usr/lib/`
libraries and that `fettle check examples/ubuntu-vps` passes, then prints the tarball's sha256 and,
as text, the `gh release create` and Homebrew commands that come next. It tags, releases and edits
nothing, and runs no marshal itself: run it under marshal. `sh scripts/release_test.sh` tests it
with a stub in place of the compiler.
