# fettle

Agentless configuration management with its own typed, total language, written in
[Avin](https://github.com/avin-lang/avin). A program in `.fettle` files describes the state a set of
machines should be in; `fettle` checks it, connects to each machine over SSH, shows what differs as
a plan, and changes only that.

```
brew install fettleops/tap/fettle
```

macOS on Apple silicon; documentation at [fettleops.sh](https://fettleops.sh).

## Where fettle fits

fettle is an agentless, push-based, declarative configuration management tool with a statically
typed language and a plan/apply workflow: Ansible's model of reaching machines (nothing installed on
them, SSH, run from your own machine) with Terraform's workflow (a plan before any change, drift
shown as a diff), and a checked language in place of YAML and Jinja.

| Term | What it means for fettle | Shared with |
|---|---|---|
| Configuration management | Packages, files, users, services and cron on machines that already exist | Ansible, Puppet, Chef, Salt |
| Infrastructure as code | The whole setup lives in version-controlled files | the above, Terraform, Pulumi |
| Agentless, push-based | Nothing runs on the target but `sshd`; you run `fettle` from your own machine | Ansible |
| Declarative, desired state | You write the end state; fettle works out the steps | Puppet, Terraform |
| Idempotent, convergent | A second run changes nothing once a machine matches | every CM tool |
| Plan/apply, drift detection | `plan` shows the diff and exits 2 when a machine has drifted | Terraform, Pulumi |
| Typed language | `fettle check` rejects type errors, unknown fields and bad references before any host is touched | Pulumi, CUE, Nix |
| Built-in secrets | Vault files sealed at rest; a secret can never be printed, compared or interpolated | Ansible Vault, SOPS |

It is not a provisioning tool (it does not create machines or DNS records — that is Terraform's
job), a container orchestrator, or an image builder: it sets machines up and keeps them that way.

## State

The design is [`docs/design.md`](docs/design.md). The front end exists: the lexer, the parser, the
checker, the evaluator into the resource graph, templates and the formatter, the facts of this
machine through a local transport, the engine that plans and applies every phase 1 kind and the
kinds a program declares (`kind`, below), and the
SSH transport with `become`. `plan` and `apply` run against the hosts and groups of the inventory
named on the command line over SSH, up to 32 hosts at once (`--parallel n`), in the inventory's
`rollout` batches, with `--max-failures`, `--stop-on-failure` and timeouts, or against this machine
with `--local`.

```
fettle check [<vault options>] [dir]
fettle fmt [--check] [files or directories…]
fettle graph --facts <fixture.json> --host <name> [--ssh-config f] [<vault options>] [dir]
fettle facts --local [--json]
fettle facts <host> [--json] [--dir d] [--ssh-config f] [--known-hosts f] [--accept-new]
fettle trust <host> [--yes] [--dir d] [--ssh-config f] [--known-hosts f]
fettle plan <targets> [--parallel n] [--host-timeout d] [--dir d] [--ssh-config f] [--known-hosts f] [--accept-new] [<vault options>]
fettle plan --local [--host <name>] [--host-timeout d] [<vault options>] [dir]
fettle apply <targets> [--yes] [--parallel n] [--max-failures n] [--stop-on-failure] [--host-timeout d] [--dir d] [--ssh-config f] [--known-hosts f] [--accept-new] [<vault options>]
fettle apply --local [--host <name>] [--yes] [--stop-on-failure] [--host-timeout d] [<vault options>] [dir]
fettle run <targets> [--become] [--parallel n] [--max-failures n] [--host-timeout d] [--dir d] [--ssh-config f] [--known-hosts f] [--accept-new] [<vault options>] -- <command> [args…]
fettle run --local [--host <name>] [--host-timeout d] [<vault options>] [dir] -- <command> [args…]
fettle get [<url>[@<version>]] [--dir d]
fettle update [<package>] [--dir d]
fettle vendor [--dir d]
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
- A project's files are every `.fettle` and `.tmpl` file below its directory. A name that starts with
  `.` (`.git`) is not looked at. A symbolic link to a directory is not gone into, so a link back up
  the tree is no loop and no file is read twice; a link to a file is read as that file, under the
  link's name; a link that names nothing is skipped. A directory that may not be read is an error
  that names it, and so is a FIFO, socket or device with a project file's name (or a link to one):
  it is never opened. A directory named like a file (`x.fettle/`) is a directory, and is gone into.
- Every local file fettle reads by a path it is given — a project's files, what `local(...)` reads, a
  `file`'s or an `archive`'s `source`, a secret file, a vault and its passphrase file, a facts
  fixture — must be a regular file or a link to one. A directory, a FIFO or a device is refused with
  an error naming it, before it is opened.
- `check` parses and checks every `.fettle` file and `.tmpl` template of the project in `dir`, and
  renders each diagnostic with its source excerpt. A name stands for one thing: a module's types,
  functions, roles, values, groups and hosts and the names a file imports share one namespace, and
  no binding shadows another. A name is letters, digits and `_`; it holds no `-`. A clean check
  ends with one line on standard output naming the directory as given and saying what was checked
  (`fettle check site` prints `checked site: 4 files, 1 template, 3 hosts`; with no directory it
  prints `checked .: …`), and exits 0; with an error it exits 1.
- Strings interpolate as Scala's do, in `"…"`, `"""…"""`, `sh"…"`, `cmd"…"` and templates alike:
  `$name` interpolates a name (the longest run of letters, digits and `_` after the `$`, so
  `"$dir/app.conf"` and `"$name.service"` interpolate only `dir` and `name`), `${expr}` any
  expression (`"${site.domain}"`, `"${x}y"`), and `$$` writes a `$`. Any other `$` — `$1`, `$?`,
  `$(`, a `$` at the end — is E0118, its help `$$`, so a shell's or nginx's `$` written by habit
  is caught rather than lost; `\$` is no escape. `fmt` writes `${name}` as `$name` wherever no name
  character follows it. A regex, `re"…"`, is the exception: there any other `$` is the regex's end
  anchor and a backslash is the regex's own (see Built-in functions).
- A template (`*.tmpl`, made a `file`'s content by `render("name.tmpl", arg = …)`) begins with
  `@params(name: Type, …)`; the rest is text in which `$name` and `${expr}` interpolate and `$$`
  writes `$` (`proxy_set_header Host $$host;`).
  A line whose first non-blank characters are `@for p in xs`, `@if cond`, `@else if cond`, `@else`
  or `@end` is a directive line and writes nothing — its indentation and line end included; the
  lines between are written as they stand, once per element of a `@for` (the binding forms and
  collections of the language's `for`) and for the first `@if` branch whose condition holds. Blocks
  nest, and each closes with `@end`. `@@` at the start of a line writes one `@`; any other line
  beginning with `@` (`@reboot`, a zone file's `@`) is text. The `@params` line and a directive
  line take comments as a `.fettle` line does, a block comment closing on its line (outside
  brackets); the text's comment is `@/* … */`, which runs over lines, nests, and writes nothing (a line
  holding only comments writes no line; one never closed is E0117), `@@/*` writing `@/*`, while `//`
  and a `/*` without the `@` are written as they stand. `check` checks a
  template against its parameters and reports each mistake, a misplaced `@else` or an unclosed
  block too, at the template's line. `fmt` never touches a template.
- Comments are `//` to the end of the line and `/* … */`, which runs over lines and nests (`/* a /*
  b */ c */` is one comment), so a region holding a block comment can be commented out. A block
  comment is white space: a line's indentation is the blanks before it, a line of only comments
  counts for nothing, and code after a `*/` carries on the line the comment began. One never closed
  is E0115; a `*/` outside one is E0116.
- A list type is written `[T]` and a map type `{K: V}`, as their literals are (`["a"]`,
  `{ "a": 1 }`): `[string]`, `[[string]]`, `{string: [int]}`. A `?` after either makes it optional
  (`[string]?`), and one inside makes its elements optional (`[string?]`). `List[T]` and
  `Map[K, V]` are not types: each is E0159, its help writing the type in the form it takes. Sets and
  hosts keep their brackets (`Set[string]`, `Host[WebVars]`), and messages write types the same way.
- `fmt` writes each file in its canonical form, comments kept — a block comment as written, the
  lines inside it untouched; a directory stands for every `.fettle` file under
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
- `plan <targets>` and `apply <targets>` plan and apply the program for the hosts of the inventory
  in `--dir` that the targets name, over SSH; with `--local` they do it on this machine (below).
  Targets are hosts and groups by name (`all` is every host): several words, comma lists (`web,db`),
  and exclusions written `!name`, alone or after a `:` (`web:!web2`, `all !db1`). The hosts run one
  after another in the order the inventory declares them, each once. A name the inventory does not
  have, a group with no host, or a selection that excludes every host is a usage error naming the
  word.
- `run <targets> -- <command> [args…]` runs one command on every host the targets name, the way
  `ansible <pattern> -m command -a …` does, reached as `plan` and `apply` reach them (same targets,
  connection settings, `--parallel`, rollout, `--max-failures` and `--host-timeout`). The command
  runs as the login user; `--become` runs it as root the way each host's `become` says. The words
  after `--` are the program and its arguments, each quoted once for the host's shell, so nothing in
  them is expanded or split: a pipe, a redirect or a variable is written `-- sh -c 'df -h | tail
  -1'`. The command reads nothing on its standard input. Each host's part is printed whole, in the
  inventory's order and byte for byte as `--parallel 1` prints it: a line with the host and how its
  command ended (`exited with status 0`, `killed by signal 9`, or why it did not run: `unreachable:
  …`, `its scripts cannot run as root: …`, `timed out: …`, `not run: …`), then each line it printed
  on standard output after `  | `, then each line it printed on standard error after `  ! `, on
  fettle's standard error. A summary line ends the run:

  ```
  web1  exited with status 0
    |  10:02:11 up 3 days,  1:04,  0 users,  load average: 0.00, 0.01, 0.00
  web2  unreachable: ssh deploy@10.0.0.2:22: connection refused

  Run: 2 hosts; 1 succeeded, 0 failed, 1 unreachable.
  ```

  Nothing of the program is evaluated, planned or recorded on a host: the command is not a resource.
  `run --local` runs the command on this machine as fettle's own user (`--become` is refused with
  it). Exit status 0 when the command exited with status 0 on every host, 1 when it did not on any,
  a host was not reached, timed out or not run, or on an error; 2 for a usage error. A `--help` after
  the `--` is the command's, not fettle's.

## Custom kinds

A program declares a resource kind of its own with `kind` where no built-in kind covers the thing
to manage (design 2.6, decisions 200–206 and 214):

```fettle
kind gitConfig(key: string, value: string)
  probe = cmd"git config --system --get $key"
  ok = probe.stdout.trim() == value
  apply = cmd"git config --system $key $value"
  show = "$key = ${probe.stdout.trim()} -> $value"

role tools()
  gitConfig "init.defaultBranch"
    value = "main"
```

- The first parameter is the title, a `string` or a `path`; the others are the resource's fields,
  required unless they have a default. Every resource of the kind also takes `timeout` and `after`,
  and may be the source of another resource's `on … -> action`. A reference to one (`val g =
  gitConfig "…"`) reads its parameters as fields (`g.value`).
- The block sets four parts, each once: `probe`, the `Command` that reads the current state;
  `ok`, a `bool` over `probe`, what it printed (`probe.stdout`, `probe.stderr`, both strings) and
  its exit status (`probe.exit`, an `int`, the kind's own to read); `apply`, the one `Command` that
  makes the change; and `show`, the plan's line for the change. `ok`, `apply` and `show` read
  `probe`; `probe` reads only the parameters (and `host` and the module's values).
- A kind whose `apply` makes directories may say which with a fifth part, `makes`, a `[path]` over
  the parameters (`makes = [dir]`, `makes = ["/etc/$name"]`; decision 222). A path the program
  creates in a missing directory may then be left to a resource of the kind that comes before it,
  when an entry of its `makes` is that directory or one below it (`mkdir -p` makes every directory
  on the way). A kind without `makes` is never taken to make a directory.
- Planning runs `probe` with every other probe, in one round trip. Where `ok` holds, the resource
  is in sync. Where it does not, the plan shows `~ kind title show`, and applying runs `apply`,
  probes again and fails the resource ("did not converge: …") if `ok` is still false. A probe that
  cannot run at all (status 126 or 127), or a part that stops (`fail`), leaves the resource
  unplanned with that reason — except a probe whose program a `package`, `command` or `archive`
  before it and still to apply may install: it plans as `~ ufwAllow OpenSSH (ufw is not installed
  yet)` and is probed again at apply, failing in the same words if it still cannot run (decision
  229). So `package "ufw"` declared above the resources of a kind that runs `ufw` lets one run
  install it and use it; write the probe as the program itself (`cmd"ufw status"`), not as a pipe,
  whose status is its last program's and hides a missing first one. A `command`'s `unless` and
  `onlyIf` wait the same way.
- `as "user"` runs `probe` and `apply` as that user through `su`, as it does a `command`'s, which
  needs a root login. A parameter may be a `secret`; it reaches `apply` only on its standard input
  (`.stdin(…)`), never `show` (a string) or the plan, and an `apply` handling one keeps its error
  output out of reports. `probe` takes a string on standard input but never a secret, as its text
  becomes part of the host's probe script.
- A kind is declared in a module and imported like a role (`import kinds.{gitConfig}`), `private`
  keeping it in its module; its name may not be a built-in kind's (E0276) nor any other declaration's
  in its module (E0230). The checker's own errors for kinds are E0277 (a part missing), E0278 (no
  such part), E0279 (no title, or one that is not a `string` or a `path`), E0280 (a parameter named
  `probe` or `timeout`) and E0281 (a secret on `probe`'s standard input).
- A kind may declare actions that only a trigger runs (decision 214), each `action name = command`
  over its parameters, a secret only on standard input; `probe` is not in an action's scope, as it
  runs whatever the probe found. A resource of the kind names one as a built-in's action is named:

  ```fettle
  kind appUser(name: string, password: secret)
    probe = cmd("appctl", "has-user", name)
    ok = probe.exit == 0
    apply = cmd("appctl", "add-user", name).stdin(password)
    show = "add $name"
    action rotate = cmd("appctl", "set-password", name).stdin(password)

  role app(password: secret)
    val vault = file "/etc/app/vault.version"
      content = "7"
    appUser "app"
      password = password
      on vault -> rotate
  ```

  The action runs once, after its resource, when a source changed, never on a plain apply; it is
  kept in the host's pending record until it has run, as a service's `restart` is, and the plan
  shows it as `> appUser app rotate (file /etc/app/vault.version)`. An `on` naming an action the
  kind does not declare is E0214, which lists those it does; one declared twice is E0235.
- A `val` in the block names a value for the parts and actions after it (decision 237), worked out
  for each resource as the parts are. One may read `probe`'s result, directly or through another
  `val`; `ok`, `apply` and `show` may then read it, but `probe`, `makes` and the actions, which run
  without a result, may not (E0304):

  ```fettle
  kind firewalldService(name: string, allowed: bool = true)
    probe = cmd"firewall-cmd --permanent --query-service=$name"
    ok = (probe.exit == 0) == allowed
    val change =
      if allowed then "--add-service=$name"
      else "--remove-service=$name"
    apply = sh"""
      firewall-cmd $change &&
        firewall-cmd --permanent $change
      """
    show = if allowed then "allow $name" else "close $name"
  ```

  A `val` is seen only by the lines after it (E0305 names one used above it), shadows nothing (a
  parameter, `probe`, another `val` or a module's name is E0246), and takes no part's name (`ok`,
  `show`, `makes`: E0303); one never used is a warning (W0216).

## Built-in functions

The functions Ansible users reach for in Jinja filters are methods of their value, called with
`()`; `pathJoin` and `version` are the free functions among them. Each is total, and `check` refuses a wrong
argument (E0267) or a function the type does not have, naming fettle's name for a Jinja filter's
(for `"A".lower()` the hint reads ``fettle calls it `toLower` ``). The full table and the reasons are in
`docs/design.md` section 3.6 and decisions 177–186 and 219.

| Function | What it does |
|---|---|
| `cmd(program, args…)` | A command of quoted words; an argument is a string, a path, or a list of them, whose elements are spliced in as separate words (`cmd("certbot", "certonly", if mail then ["--email", addr] else [])`); an empty list adds nothing |
| `cmd"program args…"` | The same command written as one string, with no shell: the text splits into words at white space, each `$x` or `${x}` is one word (spaces and all), `--dir=$d` joins into one word, a `$list` standing alone splices its elements, and `'a b'` is one word of literal text (`'$$HOME'` passes `$HOME`). A shell character (`\|`, `>`, `;`, `&`, `$$`, …) is refused: that is what `sh"…"` is for |
| `cmd"""program args…"""` | The same over several lines, for a command too long for one: line ends are white space between words, and the layout is that of `"""…"""` text, so a continuation line may sit further in. `sh"""…"""` is shell text over lines, its line ends kept |
| `s.split(sep)` | The pieces between each `sep`, empty ones kept; `""` splits into characters |
| `s.replace(old, new)` | Every occurrence of the literal `old`; an empty `old` changes nothing |
| `s.startsWith(p)`, `s.endsWith(p)`, `s.contains(t)` | Literal text tests |
| `s.matches(re)` | Whether the regex matches anywhere in `s` (Jinja's `search` test); `^…$` asks for the whole string |
| `s.find(re)`, `s.findAll(re)` | The first match, or `none` (Jinja's `regex_search`); every match, as a list (`regex_findall`) |
| `s.groups(re)` | The first match's group, or a tuple of its groups: `v.groups(re"^v(\d+)")` is `"1"` for `v1.2`; `none` without a match |
| `s.replaceAll(re, with)` | Jinja's `regex_replace`: every match replaced by the string `with`, as it is, or by what a function of the match's groups answers: `v.replaceAll(re"(\d+)\.(\d+)", (a, b) -> "$b.$a")` |
| `s.trim()`, `s.toLower()`, `s.toUpper()`, `s.length()` | Jinja's `trim`, `lower`, `upper`, `length` |
| `s.toInt()` | Sign and decimal digits in 64 bits; anything else is an error (at `check` for a literal) |
| `x.toString()` | A scalar as `${x}` writes it |
| `x.orElse(d)` | An optional value's default where it is `none` (Jinja's `default`) |
| `m.get(k)`, `m.contains(k)`, `m.keys()`, `m.values()` | A map's lookup (`none` when missing), key test, keys and values |
| `m.merge(other)` | Jinja's `combine`, one level: `other`'s values win |
| `xs.sort()`, `xs.sortBy(x -> key)` | Stable order of strings, ints, paths, modes, durations, sizes or versions |
| `xs.groupBy(x -> key)` | A map from each key to its elements, keys in first-seen order |
| `xs.unique()`, `xs.flatten()`, `xs.mkString(sep)` | First occurrences; one level of nesting removed; Jinja's `join` |
| `xs.map(f)`, `xs.filter(f)`, `xs.contains(x)`, `xs.length()` | As in Jinja and Python |
| `pathJoin(a, b, …)` | A path joined and normalised, as Go's `path.Join` does: `pathJoin("/srv", "/etc")` is `/srv/etc` |
| `version(s)` | A Debian package version, compared with `<`, `==` and the rest as dpkg compares them: `version("9.0") < version("10.0")`, `version("1.0~rc1") < version("1.0")`, `version("1:0.9") > version("2.0")`; text that is not a version is an error (at `check` for a literal) |
| `p.basename()`, `p.dirname()` | As the shell's `basename` and `dirname`: `/etc/nginx/` is `nginx` in `/etc` |

They work wherever an expression does: a resource's fields, `render(…)`'s arguments and a
template's `${…}`, `@for` and `@if` lines.

A regex is written `re"…"`, its text exactly as the regex reads it: a backslash needs no doubling,
and a `$` that begins no interpolation is the end anchor. The dialect is Java's (`\d`, `\w`,
`\b`, lookaround, `(?i)`), matching characters, not bytes. An interpolation matches its value
literally, so `re"^$user:"` finds the name `a.b` and not `axb`. A pattern known only when the
program runs is a `string`, and `check` compiles a string literal too. A pattern that is not a
regex is E0325 (at `check` where it is written out), and `groups` and a replacement function need a
`re"…"`, whose groups `check` counts. The replacement string has no `$1`: a function takes the
groups instead. Details in `docs/design.md` decision 238.

```
val major = match release.groups(re"^v?(\d+)\.(\d+)")
  none -> fail "not a version: $release"
  (n, _) -> n.toInt()
```

A command too long for one line is written over several, the closing quotes setting the margin:

```
run = cmd"""
  certbot certonly --webroot -w ${site.webroot} -d ${site.domain}
    --non-interactive --agree-tos $contact
  """
```

A quote inside `"""…"""` text is text, and one may end it: in a run of four or more quotes the last
three close the text. So a one-line `"""…"""` is the way to write quotes without `\"`:
`"""APT::Periodic::Update-Package-Lists "1";"""`, `"""DEFAULT_INPUT_POLICY="DROP""""`. Details in
`docs/design.md` decision 217.

Any value after `=` may start on the line under it, alone in the block indented below: a resource's
field, a kind's part or action, a `val`, a function's body, a group's, host's or `connect`'s
setting. An `if` there may run over lines, `else` lined up under its `if`, or each branch in a
block of its own; a call chain breaks before a `.`, a level in (decision 237):

```
val banner =
  if host.distro is Ubuntu(_) then "managed by fettle on Ubuntu: do not edit"
  else "managed by fettle: do not edit"
apply =
  if allowed
    sh"""
      firewall-cmd --add-service=$name
      """
  else
    sh"""
      firewall-cmd --remove-service=$name
      """
state(report: string) -> string = report.split("\n")
  .filter(l -> l.startsWith("Status: "))
  .mkString("")
  .replace("Status: ", "")
```

A line ending at `=` with nothing indented under it is an error (E0150). `fettle fmt` puts a value
back after its `=` where it fits, and lays out in these forms an `if` that does not (a branch in a
block where one does not fit on its line or holds `"""…"""` text over lines), a call chain that does
not, one call a line, and a function's body that does not fit after its header but does on the
line under it.

The encoders write typed data as a config file, Ansible's `to_json`, `to_nice_yaml`, `b64encode`
and `hash('sha256')`: `file "/etc/app.yaml"` with `content = cfg.toYaml()`. Keys keep their order
(a record's fields as declared, a map's as written), so a plan never churns; a path, mode,
duration or size is written as `${…}` writes it; no encoder writes a secret (E0210). Details in
`docs/design.md` section 3.6 and decisions 188–195.

| Function | What it does |
|---|---|
| `x.toJson()`, `x.toPrettyJson()` | Compact JSON; JSON two spaces per level with a final newline |
| `x.toYaml()` | Block YAML; a string YAML could misread (`"yes"`, `"0123"`, `"1.5"`) is double-quoted |
| `x.toToml()` | A map or record as TOML: plain keys, then `[tables]` and `[[arrays of tables]]`; `none` left out |
| `x.toIni()` | A map or record as INI: plain keys, then `[sections]` of plain keys; `none` left out |
| `s.toBase64()`, `s.fromBase64()` | UTF-8 bytes as padded base64, and back (line breaks ignored; bad input is an error) |
| `s.sha256()` | The SHA-256 digest in lower-case hex, as `sha256sum` prints it |

Besides `orElse`, an optional value is taken apart with `match`. After a `none` arm, a binding arm
binds the present value, a `T` rather than the `T?`; `Some(x)` matches a present value in any
position. A `match` on a `T?` covers `none` and the present values, or `check` says which it misses
(E0204):

```
run = match site.email
  none -> cmd("certbot", "renew")
  email -> cmd("certbot", "renew", "--email", email)
```

`Some(x)` on a value that is never `none` is E0290, and no variant may be named `Some` (E0291).

`x is pattern` is true where the pattern matches `x`: `host.distro is Debian(_)`,
`host.init is Systemd`, `site.email is none`, `port is 80 | 443`. It binds more tightly than `==`,
`&&` and `||`, so `host.distro is Ubuntu(_) && host.cpu is Amd64` needs no parentheses. Its pattern
binds no names (E0238); write `_` for a part it does not test, or use `match` to take a value out.

`assert` stops a host whose facts a role was not written for, as Ansible's `assert` does:

```
assert host.distro is Ubuntu(_) else "these roles are written for Ubuntu, not ${host.distro}"
assert host.memory >= 1GiB
```

It stands on a line of its own wherever a resource or a `val` may in a role, inside `if`, `for`,
`as` and `match` blocks too, but not in a resource's block (E0234) or at the top of a module. When
the host is planned and its condition is false, that host's plan stops with the message, exactly as
`fail` stops it: E0315 at the `assert`, the host not planned, the other hosts planned, exit status
1. Without `else` the message is `assertion failed: ` and the condition as `fmt` writes it.

## Reaching a host

The SSH transport is [avin-lang/ssh](https://github.com/avin-lang/ssh) (libssh2), linked statically
with its OpenSSL, so running `fettle` needs neither; building needs them (`brew install libssh2`).

- **One session per host**, every script an exec on it of `exec /bin/sh -c '<script>'`, never the
  login shell; a file reaches the host as bytes on the script's standard input. A script whose
  command would be over 32000 bytes (a plan of many resources probes them all in one script) is
  sent ahead of its input on standard input instead, read to its last byte before any of it runs.
- **Host keys are strict** against `~/.ssh/known_hosts` (or the configuration's `UserKnownHostsFile`,
  or `--known-hosts`). An inventory `hostKey = "SHA256:…"` pins the key and reads no file;
  `--accept-new`, or `StrictHostKeyChecking accept-new` in the configuration, records a new host's
  key and still refuses a changed one. As `ssh` does, fettle asks the host first for a key of the
  types the file records for it, so a host `ssh` recorded by its Ed25519 key is checked by that key;
  a new host's key (what `fettle trust` records) is Ed25519 where the host has one, then ECDSA, then
  RSA.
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
- **`host.login` and `host.user`**: in a program, `h.login` is the account fettle logs in as (the
  inventory's `user`, else the configuration's `User`, else the local user) and `h.user` the account
  resources are applied as, `root` under `become`. A role managing the login user's own keys takes
  `h.login`. With `--local`, or with `NoBecome`, the two are the same. `fettle graph --facts` reads
  `login` from the inventory and `~/.ssh/config` (or `--ssh-config f`) without connecting.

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
- `hosts`: how a host named on the command line is reached, from the inventory or ad hoc, and which
  hosts a target selection names.
- `engine`: the plan, apply and verify loop over any `Transport`, the `Provider` trait each kind
  implements, the `file`, `directory`, `symlink`, `lineInFile`, `blockInFile`, `user`, `group`,
  `command`, `download`, `archive`, `package`, `service`, `aptRepository`, `rpmRepository`, `cron`,
  `gitCheckout` and `waitFor` providers, and the pending-trigger record.

## Plan and apply

`fettle plan <targets>` connects to each host the targets name as its `connect` settings say,
gathers its facts, evaluates the program for it, probes every resource in one round trip, and prints
what would change, under the host's heading, one host after another; one summary line covers the
run. Every script, the facts' among them, runs as root the way the host's `become` says, or as the
login user where it has none. A host that cannot be used does not stop the others: under its name
is one line saying which trouble it is, the summary counts it, and the exit status is 1:

```
web1
  unreachable: ssh deploy@10.0.0.11:22: …
web2
  its host key is not trusted: ssh deploy@10.0.0.12:22: …; if that is its key, record it with `fettle trust`
db1
  the login was refused: ssh deploy@10.0.0.13:22: …
db2
  its scripts cannot run as root: become root: sudo needs a password to run as `root`, …

Plan: 4 hosts; 0 to create, 0 to change, 0 to remove, 0 actions. 3 hosts unreachable. 1 host not planned.
```

A host is `unreachable` when it was not connected to, its key is not trusted, its login was refused
or its session broke; `not planned` when its scripts cannot run as root, its facts cannot be
gathered, the program has errors for it, or its plan cannot be made.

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
| `directory` | path | `owner`, `group`, `mode`, `present`, `source` (a local tree to copy) with `fileMode`, `purge` (`false`) | POSIX shell |
| `symlink` | path | `target`, `present` | POSIX shell |
| `lineInFile` | path and line | `line` (required), `replaces`, one of `insertAfter`, `insertBefore` and `atStart`, `validate`, `present` | POSIX shell and `awk` |
| `blockInFile` | path and name | `name` (required), `block` (needed unless `present = false`), `comment` (`"#"`), `commentEnd`, one of `insertAfter`, `insertBefore` and `atStart`, `validate`, `present` | POSIX shell and `awk` |
| `replaceInFile` | path and pattern | `pattern` and `replacement` (both required), `onlyAfter`, `onlyBefore`, `validate` | POSIX shell and `cksum` |
| `iniSetting` | path, section and option | `option` (required), `section`, `value`, `separator`, `validate`, `present` | POSIX shell and `cksum` |
| `user` | name | `present`, `uid`, `group`, `groups` (exclusive), `shell`, `home`, `system`, `authorizedKeys` (exclusive), `password` (a crypt hash, string or secret) | shadow utilities or busybox |
| `group` | name | `present`, `gid`, `system` | shadow utilities or busybox |
| `authorizedKey` | user and key | `key` (required), `options`, `path`, `present` | POSIX shell and `cksum` |
| `command` | name | `run` (required), `creates`, `removes`, `unless`, `onlyIf`, `always`, `okStatus` (`[0]`), `failIfOutputHas`; action `run` | POSIX shell |
| `download` | path | `url`, `sha256` (both required), `owner`, `group`, `mode` | `curl` or `wget` |
| `archive` | path (the kept archive) | `url` or `source`, `sha256`, `into` (both required), `creates`, `owner`, `group`, `stripComponents` (`0`) | `tar` with `gzip`, `xzcat` or `bzip2`, or `unzip`; `curl` or `wget` for a `url` |
| `package` | name | `present`, `version` (exact or `latest`), `refresh` (index age, `1h`) | apt (Debian, Ubuntu), dnf (RHEL family, Fedora), apk (Alpine) |
| `upgrade` | mode: `safe` or `full` | `refresh` (index age, `1h`); `timeout` is `1h` | apt, dnf, apk, as for `package` |
| `service` | name (and `user`) | `running`, `enabled`, `masked` (systemd), `user` (the user's own systemd manager); actions `start`, `stop`, `restart`, `reload` | systemd, OpenRC |
| `aptRepository` | name | `uris`, `suites`, `components`, `architectures`, `key` (URL), `keySha256`, `present` | apt (a deb822 `.sources` file and its key) |
| `rpmRepository` | id | `description` (the id), `baseurl`, `metalink` or `mirrorlist` (one needed), `enabled` (`true`), `gpgcheck` (`true`), `repoGpgcheck` (`false`), `key` (URL), `keySha256`, `present` | dnf (a `.repo` file in `/etc/yum.repos.d` and its key, imported with `rpm --import`) |
| `cron` | name | `schedule`, `command` (both needed unless `present = false`), `user` (`root`), `environment` (`{string: string}`), `present` | a file in `/etc/cron.d` (Vixie cron, cronie), or the user's crontab (BusyBox crond) |
| `gitCheckout` | path | `repo` (required); one of `revision` (a full commit SHA-1), `branch` or `tag`; `update` (`true`), `owner`, `group`, `depth`, `present` | `git` |
| `waitFor` | `port <n>`, an `http://` or `https://` URL, or an absolute path | `address` (a port's host, `127.0.0.1`), `status` (a URL's, any 2xx), `contains`; `timeout` is `5m`, `delay` `1s` | `bash`, `/proc/net/tcp` or `nc` for a port; `curl` or `wget` for a URL |
| `sysctl` | key (`net.ipv4.ip_forward`) | `value` (needed unless `present = false`), `present` | `/proc/sys` and a drop-in in `/etc/sysctl.d` |
| `hostname` | the host name | none | `hostnamectl` (systemd), else `/etc/hostname` and `hostname` |
| `timezone` | the zone (`UTC`, `Europe/Paris`) | none | `timedatectl` (systemd), else the link `/etc/localtime`; zone data from `tzdata` |
| `mount` | the mount point | `src`, `fstype` (both needed unless `present = false`), `options` (`defaults`), `dump` (`0`), `passno` (`0`), `mounted` (`true`), `present` | `/etc/fstab`, `mount`, `umount` |
| `locale` | the locale (`en_CA.UTF-8`) | `default` (`false`; `true` makes it `LANG`), `present` | `/etc/locale.gen` and `locale-gen` (Debian, Ubuntu; the package `locales`), `glibc-langpack-<language>` (RHEL family), nothing (Alpine); `LANG` in `/etc/default/locale`, `/etc/locale.conf` or a profile.d file |

Every kind also takes `timeout` (`10m`), `retries` (`0`) and `delay` (`5s`); see "Waiting and
retrying" below.

A unit file or a drop-in is a `file`. fettle runs `systemctl daemon-reload` itself, once, before
the next `service` after any file it writes under a directory systemd reads units from, so a
program never asks for it; `on` restarts the service with its new definition:

```
directory "/etc/systemd/system/app.service.d"
val limits = file "/etc/systemd/system/app.service.d/limits.conf"
  content = "[Service]\nLimitNOFILE=65536\n"
service "app"
  running = true
  on limits -> restart
```

`masked = true` masks a unit and stops it (`systemctl mask --now`), so nothing starts it;
`masked = false` unmasks it before it is started or enabled. OpenRC has no masking, so
`masked = true` cannot be planned there. `user = "ana"` manages the unit in ana's own systemd
manager (`systemctl --user`); ana then lingers (`loginctl enable-linger`), so the manager runs
without a login, and the same unit may be declared for several users (decision 243).

A `directory` with a `source` copies that local directory tree to the host, and with `purge`
removes what it holds there that nothing declares:

```
directory "/srv/site"
  source = "/home/me/site"
  owner = "www-data"
  mode = 0o755
  fileMode = 0o644
  purge = true
```

Each subdirectory of the tree becomes a `directory` and each file a `file` (with that local file as
its `source`) when the program is evaluated, planned and applied like any other; `fettle graph` shows
them `(from directory "/srv/site")`. `owner` and `group` go to every entry, `mode` to the
subdirectories and `fileMode` to the files; a mode left out is the local entry's. Hidden names are
copied, a link to a file is copied as that file, and a link to a directory, a dangling link or a
FIFO in the tree means the directory cannot be planned. Templates are not rendered in a tree: a
`file` declared at a path in it (`content = render(...)`), or any other resource declared there,
replaces the tree's entry. `on site -> reload` runs when any entry changes, and `after site` waits
for all of them.

`purge` removes, in the directory and in each subdirectory its tree made, every entry that no
resource of the host declares at or below it (a directory with all it holds), listing each in the
plan under `- purge /srv/site`. It runs with the removals, after everything is created or changed. A
`directory` declared itself below it is kept with all it holds. It refuses `/`, every directory
directly under it, each `/home/<name>` and the shared directories of `/usr` and `/var`, and a
directory an `archive` unpacks into.

A `command` runs only when every guard it has says so: `creates` while its path is missing,
`removes` while its path exists, `unless` while that command fails, `onlyIf` while it succeeds.
Without a guard it needs `always = true` or a trigger (`on … -> run`). It succeeds when it exits
with a status `okStatus` lists (`[0]` when not given) and, with `failIfOutputHas`, that text is in
neither its standard output nor its standard error:

```
command "import queue"
  run = cmd("/usr/local/bin/importer", "/var/spool/app/queue")
  removes = "/var/spool/app/queue"
  okStatus = [0, 1]
  failIfOutputHas = "ERROR"
```

An `archive` is titled by where the archive is kept on the host; its format is that path's suffix
(`.tar.gz`/`.tgz`, `.tar.xz`/`.txz`, `.tar.bz2`/`.tbz2`/`.tbz`, `.tar`, `.zip`):

```
archive "/srv/dl/app-1.2.tar.gz"
  url = "https://example.com/app-1.2.tar.gz"
  sha256 = "…"
  into = "/opt/app"
  creates = "/opt/app/bin/app"
  owner = "app"
  group = "app"
  stripComponents = 1
```

The archive is fetched (or, with `source`, uploaded from this machine) beside its path, checked
against `sha256` (64 hexadecimal digits in either case, as for a `download`; anything else written
out is `E0275` at `fettle check`) before anything is unpacked, unpacked into `into` (made if missing), and only then
kept at its path, which is how a second apply knows there is nothing to do. When `into` is empty or
`creates` is missing it is unpacked again from the kept archive, without fetching; a new `sha256`
unpacks over the tree, and files the old archive left stay. A host without the tool a format needs
plans the archive with `(unzip is not installed yet)` and the apply stops naming the package.

`stripComponents` drops that many leading path components from every entry, as tar's
`--strip-components` does, for zip archives too: above, `app-1.2/bin/app` lands at `/opt/app/bin/app`.
`owner` and `group` are given to everything the archive unpacks, never to `into` itself (a
`directory` declares its owner) or to other files in it; the archive comes after the `user` and `group` they name. Either
field, or a strip, unpacks through a scratch directory beside `into`, so an account the host lacks,
or a strip deeper than the archive, fails before `into` is touched. Changing `owner`, `group` or
`stripComponents` unpacks the kept archive again without fetching it; a strip other than 0 is
recorded in a file beside the kept archive, `<path>.unpacked`.

A `gitCheckout` is a git working tree at one commit, pinned or followed:

```
package "git"

gitCheckout "/srv/app"
  repo = "https://github.com/example/app.git"
  revision = "9fceb02d0ae598e95dc970b74767f19372d61af8"
  owner = "app"
  depth = 1
```

`revision` is the commit's full 40-digit SHA-1, so every run checks out the same tree; anything
else is `E0265` at `fettle check`. `branch = "main"` follows a branch instead, and `tag = "v1.4"` a
tag (Ansible's `version`): exactly one of the three is set (`E0245` for none, `E0440` for two), and
a name git would not take is `E0441`. The plan reads the branch or tag on the host with `git
ls-remote` — the host's network, and the key of the account git runs as — and shows the commit it
names, an annotated tag peeled to its commit; the apply checks out that commit, never a newer one
pushed in between, and the next run follows. A branch or tag the repository lacks (deleted
upstream), or a repository that cannot be read, cannot be planned and leaves the checkout as it is.
`update = false` (Ansible's `update: no`) makes a missing checkout and then leaves it at its commit
for good: no read of the repository, no move, its files its own; only `owner` and `group` are kept.

```
val app = gitCheckout "/srv/app"
  repo = "https://github.com/example/app.git"
  branch = "main"
  owner = "app"

service "app"
  on app -> restart
```

The plan shows a move as `revision <old> -> <new>`, followed by `(branch main)` or `(tag v1.4)`
for one followed; a move is a change, so the checkout's triggers fire.

A new checkout is fetched beside its path and moved there once checked out (an empty directory at
the path is used where it stands); the commit is checked out detached, recorded
as `refs/fettle/revision`, and fetched by its SHA-1, `depth` commits deep when declared (1 or more,
`E0266`); a server that will not give a commit by its SHA-1 is fetched from whole. A changed `repo`
sets `origin`'s URL. fettle never discards work in a checkout: changed tracked files, or commits on
HEAD that no remote-tracking ref, tag or fettle's record holds, cannot be planned; untracked files
stay. `present = false` removes a checkout only when it holds no changed or untracked file, no
commit of its own on any branch and no stash. A path holding anything else — files, a file, a
symlink — cannot be planned. With `owner` (and a root login), git runs as the owner, and `group` is
given to the whole tree after every change. A host without `git` cannot be planned unless a package
still to apply comes before the checkout; a checkout comes after a `package "git"` by itself, and
after the directory of its path or above it. git never prompts: a private repository uses the
owner's own SSH key and `known_hosts` (declare them as `file`s, the key a `secret`), and fettle
forwards no agent.

A scheduled job is a `cron`, known by its name, so applying it again changes that one job and never
adds a second:

```fettle
cron "backup"
  schedule = "0 3 * * *"
  user = "deploy"
  command = sh"/usr/local/bin/backup --all >/dev/null 2>&1"
  environment = { "PATH": "/usr/local/bin:/usr/bin:/bin", "BACKUP_TARGET": "/srv/backup" }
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
and start (`package "cron"`, `service "cron"`), and a host without one fails the job saying so.

`environment` gives the job variables, for this job only, each exactly as written: no `$` in a value
is expanded. A name is a shell variable's (`[A-Za-z_][A-Za-z0-9_]*`), not `LOGNAME` or `USER` (cron
sets those to the job's user); a value is one line, does not end in a blank (Debian's cron drops
those), and may not hold both `'` and `"` (cron has no escape for its quotes). In a job file they are `NAME="value"` lines before the job's line, in name
order, so `MAILTO`, `SHELL`, `HOME` and `PATH` work as cron documents them. In a BusyBox crontab a
variable line would reach the user's other jobs too, so there the job's own line exports them
(`export NAME='value'; <command>`), and `MAILTO` and `SHELL`, which are BusyBox crond's own, are a
plan error on such a host; so is a `#` in the command or a value, since BusyBox crond reads one
anywhere in a line as a comment's start. A changed, added or removed variable is a change, with a diff in the plan.

A host's packages are probed in one command and those next to each other install in one
transaction; the package index is refreshed at most once a run. Packages come after every
`aptRepository` and `rpmRepository`, and a changed apt repository refreshes the index itself. When another process holds
the package manager's lock (unattended-upgrades on a freshly booted Ubuntu holds it for minutes),
each install, removal and refresh waits for it for half the resource's `timeout`, five minutes by
default (`timeout = 30m` waits up to 15 minutes); a lock still held then fails with the manager's
own message. apt waits through `-o DPkg::Lock::Timeout` (apt 1.9.11 and later: Debian 11, Ubuntu
20.04), apk through `--wait`, and dnf waits for its own lock. A restart asked for in the same
run as a reload or a start does both.

On dnf a name another package provides is that package. `package "dnf-automatic"` on Fedora 41 or
later is installed once `dnf5-plugin-automatic`, which provides it, is, and is in sync from then on;
the plan shows the providing package's version. `present = false` on such a name removes the package
that provides it, and the plan says which: ``remove 5.2.1-1.fc41 (`dnf-automatic` is provided by
`dnf5-plugin-automatic`, which is removed)``. An exact `version` of a provided name is compared with
the providing package's version once it is installed; dnf installs `name-version` only for a real
package name.

A package the host's repositories do not hold cannot be planned, and the plan says so before
anything is applied: `package "epel-release"` on a Fedora host is `x`, with ``there is no package
`epel-release` in the host's repositories``. The same goes for `version = "latest"` of such a
package, for an exact `version` they do not hold (`there is no version ...`; dnf takes a version
without its release, as it installs one), and for an apt virtual package, which no version
installs. Something before the package in the order
may still add it: an `aptRepository` or `rpmRepository`, another `package` (`epel-release` adds EPEL), a `command`,
or a `file`, `download`, `lineInFile` or `blockInFile` under `/etc/apt/`, `/etc/yum.repos.d/` or
`/etc/apk/repositories`. While one of those is still to apply, the package plans as
`install (not in the repositories yet)`, installs in its own transaction after them, and is
probed again first: a package still missing then fails with the same reason. On apt and apk, an
index older than `refresh` is refreshed before the install, so a package it lacks plans as
`install (not in the index yet; it is refreshed first)`, and the manager has the last word; the
index is refreshed again before such a package once a resource that may add a repository has
changed since.

### Package repositories

A vendor's repository is an `aptRepository` on Debian and Ubuntu and an `rpmRepository` on the
RHEL family and Fedora. Each names its signing key by URL and pins it by SHA-256; the key is
fetched on the host and refused unless it matches, before anything is written. A repository of
the other family is a plan error naming the host's manager, so a program for both declares each
under a test of `host.distro` (`if host.distro is Rhel(_)`).

```fettle
rpmRepository "docker-ce"
  description = "Docker CE Stable"
  baseurl =
    "https://download.docker.com/linux/rhel/$$releasever/$$basearch/stable"
  key = "https://download.docker.com/linux/rhel/gpg"
  keySha256 =
    "e6c650e0700b1bf4868b693b30761b926844befc8a0acb7ac0dd9b1faf1b7423"

package "docker-ce"
```

The title is the repository's id: its file is `/etc/yum.repos.d/<id>.repo`, its section `[<id>]`.
`baseurl`, `metalink` or `mirrorlist` says where its packages are (`metalink` and `mirrorlist`
not both; dnf reads only the metalink); `description` is the `name=` dnf shows, the id unless
set. `enabled` and `gpgcheck` are on unless set false, `repoGpgcheck` (signed metadata) off unless
set true. dnf's own variables are written with `$$`, fettle's literal `$`: `$$releasever` reaches
the file as `$releasever`, for dnf to expand on each host. A `$releasever` written alone is
`E0201` at `fettle check`, with that help.

The key is kept as `/etc/pki/rpm-gpg/RPM-GPG-KEY-<id>`, which the file's `gpgkey=` names, and is
imported with `rpm --import` when the repository is written, so dnf trusts it before it first
reads the repository, even with `repoGpgcheck`. It must be ASCII-armored, as rpm imports no other
kind; a `file:///` URL serves a host that cannot reach the vendor. A repository that checks no
signatures (`gpgcheck = false`, `repoGpgcheck` off) needs no key. The plan shows a new
repository's URL, a changed file as a diff, and a changed key as `key <old> -> <new>`.

dnf reads a new repository's metadata, and a changed one's, the next time it runs, so nothing is
refreshed: a `package` the repository holds plans as `install (not in the repositories yet)` and
installs in the same run. `present = false` removes the file and the key file; a key rpm imported
stays, since another repository or an installed package may be checked against it (`rpm -e
gpg-pubkey-<keyid>` in a `command` removes it). Module streams are not managed.

### Keeping a host upgraded

`upgrade` upgrades every installed package that has a newer version, in one transaction. Its title
is the mode:

```fettle
upgrade "safe"
```

| Mode | apt | dnf | apk |
|---|---|---|---|
| `safe`: nothing is removed | `apt-get upgrade` | `dnf upgrade` without obsoletes | `apk upgrade` |
| `full`: what the upgrade needs may be installed, replaced or removed | `apt-get dist-upgrade` | `dnf upgrade` with obsoletes and `--allowerasing` | `apk upgrade --available` |

apt's `safe` installs no new package either, and keeps back an upgrade that needs one; dnf and apk
may install a new dependency in either mode. apt runs with `DEBIAN_FRONTEND=noninteractive` and keeps
a configuration file the administrator changed (`--force-confdef --force-confold`). Like a package,
it waits for the manager's lock, here for half its `timeout`, which is an hour by default: 30
minutes. Any other title is `E0295` at `fettle check`.

The probe asks the manager to simulate the upgrade (`apt-get -s`, `dnf check-update`, `apk upgrade
--simulate`), and the plan lists every package it would touch under the resource:

```
web1 (debian 12, amd64)
  ~ upgrade full                                    2 to upgrade, 1 to install
      ~ libssl3 3.0.14-1~deb12u2 -> 3.0.15-1~deb12u1
      ~ openssl 3.0.14-1~deb12u2 -> 3.0.15-1~deb12u1
      + linux-image-6.1.0-28-amd64 6.1.119-1
```

Nothing to upgrade is no change. The package index is shared with `package`: it is refreshed at
most once a run, by whichever of them comes first, when it is older than the resource's `refresh`
(one hour unless set); the plan says `the index (older than 1h) is refreshed first`, and with nothing
pending on a stale index it plans `refresh the index (older than 1h) for newer versions`. dnf keeps
its own metadata and is never refreshed. A host whose index a daily job refreshes (unattended-upgrades)
plans quietly with `refresh = 1d`.

An `upgrade` comes after every `aptRepository` and `rpmRepository`; next to `package` resources it goes where the
program declares it (`after` orders it otherwise). Declared before them, the packages install the
newest versions on an upgraded host; after them, it upgrades what they installed too. It may take
an hour unless its `timeout` says otherwise, since a package manager cut off midway leaves its work
half done.

fettle never reboots. When the host says it needs one, the apply's ending says so, whether or not
the upgrade had anything to do:

```
note: web1 upgrade safe: a reboot is required (/var/run/reboot-required,
  for libc6, linux-image-6.1.0-28-amd64)
```

(printed as one line). Debian and Ubuntu say so in `/var/run/reboot-required`; the RHEL family through `needs-restarting -r`
when it is installed (dnf-utils); on Alpine, a running kernel whose modules are gone from
`/lib/modules` has been upgraded.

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
moved into place. The file is never created or removed: a line for a file that is not there cannot
be planned (``there is no file `…` on the host, and a `lineInFile` does not create one``), unless
something applied before the line may still make it in the same run — a `file` of that path, or a
`package`, `command` or `archive` the plan finds still to apply, before the line in the order apply
follows (declared before it, or put before it by `after` or a reference). Then the line plans as
`1 line added (no such file yet)` and fails at apply, in the same words, if the file is still not there. `present = false`
with no file is as declared. A symlink is not edited through, and a directory or special file at
the path cannot be planned.

`replaces` is a pattern for the lines the line takes the place of:

```
lineInFile "/etc/ssh/sshd_config"
  line = "PermitRootLogin no"
  replaces = "#?PermitRootLogin .*"
```

It is a POSIX extended regular expression, read by the host's `awk` and matched against whole lines
(fettle writes it as `^(…)$`), with no capture groups put back. With it, a line counts when it
matches the pattern or is the line: the first such line becomes the line and the others are
removed; with none, the line is added at the end; the line there once and nothing else matching is
no change. With `present = false`, every line that is the line or matches the pattern is removed.
`fettle check` refuses a pattern that is empty or whose parentheses, brackets or backslashes are not
complete (`E0256`); one the host's `awk` refuses cannot be planned, saying what `awk` said.

A line that is added goes where `insertAfter`, `insertBefore` or `atStart` puts it, as for a block
below: after the last line matching `insertAfter`, before the last line matching `insertBefore`, at
the start with `atStart = true`, and otherwise, or when no line matches, at the end. One of them at
most (`E0262`); the patterns are `replaces`' kind. A line already in the file, or a line `replaces`
matches, stays where it is:

```
lineInFile "/etc/default/grub"
  line = "GRUB_DISABLE_OS_PROBER=true"
  insertAfter = "GRUB_CMDLINE_LINUX=.*"
```

A `lineInFile` is its path and its line, so a path takes several with different lines; the same
line twice with different fields is an error (`E0218` in a role, `E0401` across roles). They apply in
the order declared, those with `present = false` after the rest and in the reverse of it, as every
removal runs, and the plan shows each one's changes to the file as the ones before it leave it. One whose `replaces`, as written with no special character, is another's line is an error
(`E0404`): the two would undo each other on every run. A `lineInFile` whose path a `file` with
`content` or `source`, a `download`, a `symlink`, a `directory` or an `archive` (its kept file)
declares is an error (`E0403`); a `file` that declares only attributes may share its path, and the
line comes after it.

A `blockInFile` is a block of lines between two marker lines, Ansible's `blockinfile`:

```
val sftp = blockInFile "/etc/ssh/sshd_config"
  name = "sftp"
  block = "Match Group sftp\n  ChrootDirectory %h\n  ForceCommand internal-sftp\n"
  validate = cmd("sshd", "-t", "-f", staged)

service "ssh"
  on sftp -> reload
```

Its markers are `# BEGIN fettle sftp` and `# END fettle sftp`: `comment` (`"#"`) begins them and
`commentEnd`, when given, ends them after a space (`comment = "<!--"`, `commentEnd = "-->"` in an
XML file). A marker is a whole line, compared as a line is. `block` is a string, so `render(…)` makes
one from a template; a line break at its end ends its last line, and `""` is the markers alone. The
first block of the markers takes `block`'s lines and any later one is removed; with none, the markers
and lines are put after the last line matching `insertAfter`, before the last line matching
`insertBefore`, at the start with `atStart = true`, or (by default, or when no line matches) at the
end. A block already there is never moved. The patterns are `replaces`' kind (`E0256`), and one
placement at most is given (`E0262`). `present = false` removes every block of the markers with its
markers. A file whose markers do not pair up (a begin marker with no end marker after it, an end
marker with none before it, two begin markers in a row) cannot be planned. `name` and `comment` are
not empty, and no marker part holds a line break or carriage return (`E0261`). A block is its path
and its name, so a path holds several blocks, which apply with its `lineInFile`s in the order
declared; a `lineInFile` that would undo a present block's line or marker on every run is `E0404`, and
a block of a path declared whole `E0403`. The rest is a `lineInFile`'s: the host compares the lines
with `awk`, a missing file cannot be planned unless something before the block may make it, the
plan shows the hunks of a diff (`block added`, `block changed`, `block removed`), and `validate`
checks the staged file.

A `replaceInFile` replaces every match of a pattern in a file, Ansible's `replace`; it is also how
fettle writes `lineinfile` with `backrefs`:

```
replaceInFile "/etc/ssh/sshd_config"
  pattern = re"^(\s*)#?PermitRootLogin .*$"
  replacement = indent -> "${indent}PermitRootLogin no"
```

`pattern` is a regex as `re"…"` and `replaceAll` read it (`\s`, `\d`, `\b`, `(?i)`), run on the
control machine over the whole file, with `^` and `$` at each line's edges and `.` matching no line
break, so a pattern may also span lines (`a\nb`). `replacement` is a string, written as it is, or a
function given each group of the pattern, in order (one parameter for the whole match where there
is no group; a group that took no part is `""`), whose parameters are only put into its text
(`E0330`); a function needs a `re"…"` pattern, whose groups `check` counts (`E0326`, `E0328`).
`onlyAfter` and `onlyBefore` limit the search to after the first match of one and before the first
match of the other; a bound that matches nothing, like a pattern that does, changes nothing. A match
whose replacement is its own text is no change, so a pattern may match what it writes. The plan
says `2 matches replaced` and shows the lines each touches. The file's text is sent to the control
machine and back, so a file over 16 MiB, or one that is not UTF-8 text, cannot be planned; the step
writes only while the file's `cksum` is the one the plan read, so what it writes is what the plan
showed. A `replaceInFile` is its path and its pattern. It comes after the `lineInFile`s and
`blockInFile`s of its path, which the host's `awk` edits first, so one of those declared after it
is an error (`E0331`). The rest is a line's: the file is never created, `validate` checks the
staged file, and a path declared whole is `E0403`.

An `iniSetting` is one option of one section of an INI file, Ansible's `ini_file`: `my.cnf`,
`php.ini`, `dnf.conf`, a systemd unit's drop-in, a `.gitconfig`:

```
iniSetting "/etc/mysql/my.cnf"
  section = "mysqld"
  option = "bind-address"
  value = "127.0.0.1"

iniSetting "/etc/mysql/my.cnf"
  section = "mysqld"
  option = "skip-name-resolve"
```

With no `value` the option is written bare (`skip-name-resolve`); with no `section` it is one of
the options before the file's first section header. The first line of the option in its section is
the setting's: a different value is replaced in place, the line keeping its indent and its own
spacing (`a=b` stays `a=b`), and any later line of the option in that section is removed. An option
the section lacks goes after the section's last option, with that option's indent (after the header
and the comments right below it in a section with none); a section the file lacks is added at its
end after a blank line. `separator` (`"="`, `" = "`) writes the setting's line with it whatever the
file has; a line added uses `" = "` without it. `present = false` removes every line of the option
in its section and leaves the section, even emptied. Comments (`;` and `#` lines) are never edited,
so `# port = 3306` is not uncommented: the setting's line is added beside it. Section and option
names are compared exactly, case and all; an option's name ends at its line's first `=`, so a value
may hold `=`; a value is read trimmed of spaces and tabs. A CRLF file gets CRLF lines and a last line
with no line break keeps having none. `check` refuses a section, option or value that would not read
back as written (`E0391` to `E0393`) and a separator that is not `=` with spaces or tabs around it
(`E0390`). An `iniSetting` is its path, its section and its option (`iniSetting /etc/mysql/my.cnf
"[mysqld] bind-address"`), so one option in two sections is two settings. It edits as a
`replaceInFile` does, on the control machine with the file's `cksum` guarding the step, and joins
the same chain: the settings and replacements of a path apply in the order declared, each planned on
the text the ones before it leave, after its `lineInFile`s and `blockInFile`s (`E0331`). The file
is never created: a `file` with only a `mode` before it makes an empty one, which the setting fills.

An `authorizedKey` is one SSH key in a user's `~/.ssh/authorized_keys`, Ansible's
`authorized_key`, for a user the program may not declare (`root`, a cloud image's `ubuntu`, a
package's account), without owning the rest of the file:

```
authorizedKey "deploy"
  key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGJ5… ci@build"
  options = """from="10.0.0.0/8",no-pty"""
```

The title is the user; the home comes from the host's `getent`. `key` is one public key line, the
`.pub` file's: a private key is `E0461`, and anything else that is not a key line (an unknown type,
base64 that is not a key of its type, options written before it, more than one line) is `E0460`.
`options` is what the line holds before the key, as sshd reads it, one word with spaces only inside
double quotes (`E0462`). `path` is another file than `~/.ssh/authorized_keys`, absolute
(`/etc/ssh/authorized_keys/deploy`) or from the home (`.ssh/authorized_keys2`); `%u` and sshd's
other tokens are not expanded (`E0463`). The key is its user and its fingerprint, and the plan names
it as `ssh-keygen -l` and sshd's log do, by the fingerprint whole, then the comment:
`authorizedKey deploy SHA256:Cb8JLjGLBnK0fP0Xkpke2tZbgLMEMTvNSnO6b9PKhuA (ci@build)`. A changed
comment or `options` rewrites its line in place, a later copy of the key is removed, and a new key
is added at the end of the file. Other keys, comments and blank lines are never touched, and a CRLF
file gets CRLF lines. `present = false` removes every line of the key. A missing `~/.ssh` and file
are made, owned by the user, modes 0700 and 0600, as a `user`'s keys are; any other directory of
`path` must exist. A user the host lacks cannot be planned, unless a `user` before the key makes it
(`key added (no user deploy yet)`); the key comes after the `user` of its name. A `user` that
declares `authorizedKeys` owns the whole file, so an `authorizedKey` for it is `E0464`: use one or
the other.

`+` creates, `~` changes (a line diff for text under 256 KiB), `-` removes (`present = false`), `>`
runs an action a trigger asked for or a command its guards say will run, `!` a command that runs
every time, `x` is a resource that cannot be planned. A secret is shown as
`(secret)`, never its content. `plan` exits 0 when nothing would change, 2 when something would, 1 on
an error, a host not reached or not planned among them, whatever the other hosts would change.
`plan` takes `--parallel n` and `--host-timeout d` as `apply` does: up to `n` hosts (32 by default)
are planned at once, each host's text printed whole in the inventory's order, identical at every
`n`, and a host not planned within the timeout is reported as timed out. `--max-failures` and
`--stop-on-failure` are `apply`'s alone: a plan applies nothing, so `plan` refuses them as unknown
arguments (exit status 2).

A `file`, `directory`, `symlink`, `download` or `archive` creates its own path and nothing above it:
the directory it is created in (and an `archive`'s `into`, when that is to be made) must already be a
directory on the host or be declared by a `directory` of the same host, which the path then comes
after, or be left to a resource that applies before the path and may make it. Otherwise the resource
cannot be planned, its `x` line naming the directory and where the resource is declared, so `apply`
changes nothing on that host, and a mistyped `/etc/cady` is caught before anything changes:

```
  x file /srv/app/site/index.html                   cannot be planned: its directory /srv/app/site does not exist on the host and is not declared (main.fettle:4:3); declare it with `directory "/srv/app/site"`
```

A resource that may make a directory fettle cannot see in advance is a `package`, a `command`, an
`archive`, a `gitCheckout` at, under or above the directory, a `user` whose home it is, and a
resource of a kind the program declares whose `makes` names the directory or one below it. When one of them comes before the path in the host's order
and the plan finds it still to apply, the missing directory is left to it, and the path's line says
so. On a fresh host, `package "caddy"` followed by `file "/etc/caddy/Caddyfile"` plans as:

```
  + package caddy                                   install
  + file /etc/caddy/Caddyfile                       3 lines (its directory /etc/caddy is to be made by `package caddy`)
```

The line names the likely makers only. A package or command is likely when its name (an archive:
the file name of its path) is a component of the directory's path, or such a component followed by a
digit, `-` or `.`: `nginx` and `nginx-extras` for `/etc/nginx/sites-available`, `php8.3-fpm` for
`/etc/php/8.3/fpm`, `postgresql` for `/etc/postgresql/16/main`. A `gitCheckout`, a `user` and a
resource whose `makes` names the directory always are. When none is likely, all of them are named
if there are at most three, else the first and the last with a count:

```
  + file /etc/letsencrypt/renewal-hooks/deploy/reload-nginx  2 lines (its directory /etc/letsencrypt/renewal-hooks/deploy is to be made by `package unzip` … `command certbot-app.example.com` (9 earlier resources))
```

Only the wording narrows: the path still waits for every earlier resource that may make its
directory. Just before the path is made, `apply` checks the directory again, whichever of them made
it; if it is still missing, the path fails with `its directory /etc/caddy does not exist, though
`package caddy`, applied before it, was to make it` and the host stops there, every resource after
it skipped. A resource that comes after the path, or that is already as declared and so will not
run, leaves nothing to wait for.

Every resource that cannot be planned gets its own line. A directory declared `present = false` above
a path that is kept, or a directory that is a file on the host or is declared as one, is refused the
same way. A resource being removed, or already there, needs nothing of its directory. The
directories are probed in the plan's one round trip.

`fettle apply <targets>` (or `fettle apply --local`) prints the plan of every host, asks once for the
whole run at a terminal (`--yes` skips the question; away from a terminal it is required), then
applies the hosts; a host not reached, or whose plan has a resource that cannot be planned, is not
applied, and the others are. Hosts are planned, and then applied, up to `--parallel` (32) at once,
each on a thread of its own with its own SSH session, started in the inventory's order; what each
prints comes out whole and in that order, never interleaved, exactly as `--parallel 1` (one host
after another) prints it. Each host's line ends the run, `unreachable` or `not applied` in
place of the counts for one that was not, and one summary names every host:

```
web1  [3/3]  changed 3
db1   unreachable
web1, db1: done in 4 s. 3 changed, 0 failed, 1 unreachable.
```

On each host, every resource is applied in order: probed again, changed, and probed once
more to verify it. The order puts each resource after what it needs (a path after its directory, a
user after its groups, a job after its user, an owner after its user and group, whatever `after`
names), and otherwise keeps the program's order. What is declared `present = false` is removed after
everything else, in the reverse of that order: whatever must exist before a resource to create it is
removed after it, so a user goes before its groups, a file before its directory, a service stopped
before its package goes. The plan lists the resources in the order they run. A resource that fails
skips only what depends on it.

A trigger, `on a, b -> action`, orders only its action, as an Ansible handler: the resource's own
state (`running`, `enabled`, its fields) applies where the order puts it, and the action runs once,
right after the last of its sources, and only if one of them changed. A role that installs and
starts nginx can come first, so nginx serves certbot's challenge, and the site's reload follow the
configuration written after the certificate:

```
role site()
  // `server()` installs nginx and starts it.
  server()
  val root = "/usr/share/nginx/html"
  val cert = command "cert"
    run = cmd"certbot certonly --webroot -w $root -d a.example.com"
    creates = "/etc/letsencrypt/live/a.example.com/fullchain.pem"
  val conf = file "/etc/nginx/conf.d/a.conf"
    content = "server {}\n"
    after cert
  service "nginx"
    running = true
    on conf -> reload
```

The plan shows the reload where it runs, after the file's line:
`> service nginx  reload (file /etc/nginx/conf.d/a.conf)`. A source of `on` may also be a value the
role binds later, in the resource's block or one around it, so a service may be declared with its
trigger before its configuration. A reload and a restart of one service run as one restart after
the sources of both. An action whose source failed is skipped and stays pending for the next run.

A file's content travels on
standard input to a temporary file beside the target, is checked by `validate` (`%s` names the staged
file) and moved into place, so a file that does not validate never replaces a working one. Before a
change that triggers an action, the action is written to the host's pending record
(`/var/lib/fettle/pending`, or `~/.local/state/fettle/pending` for a non-root login), and it is
cleared once the action has run, so an action a failed run left behind runs on the next one. `apply`
exits 0 when everything applied and 1 when anything failed or a host was not reached, not applied,
timed out or not run.

### The host's base settings

Five kinds set what every base role sets, each in its one-line form where it has one:

```fettle
sysctl "net.ipv4.ip_forward"
  value = "1"

hostname "web1"

timezone "Europe/Paris"

locale "en_CA.UTF-8"
  default = true

mount "/data"
  src = "/dev/vdb"
  fstype = "ext4"
  options = "noatime,nofail"
```

- `sysctl` sets a kernel setting now and at boot: its file under `/proc/sys`, written as `sysctl -w`
  writes it (so the host needs no `sysctl` program), and the drop-in
  `/etc/sysctl.d/99-fettle-<key>.conf` holding `key = value`, which systemd-sysctl and OpenRC's
  `sysctl` service read at boot. The running value is set first, so a value the kernel refuses is
  never kept for the next boot. The plan shows `~ sysctl vm.swappiness  60 -> 10`, or `10 at boot`
  when only the drop-in differs; a setting of several values (`net.ipv4.tcp_rmem`) compares with
  single spaces between them. `present = false` removes the drop-in, and the running value stays
  until the next boot. A key the running kernel does not have cannot be planned, unless a
  `package`, `command` or `archive` before it may still load what makes it (a `modprobe`): it
  plans `(not in the running kernel yet)`.
- `hostname` sets the running name and `/etc/hostname`, with `hostnamectl set-hostname` on
  systemd. Elsewhere, and where `/etc/hostname` is a mount point (a container's), it writes the
  file where it stands and runs `hostname`. It leaves `/etc/hosts` alone, as Ansible's does; a
  `lineInFile` declares the line the name needs there. `host.hostname` is a fact gathered when the
  run connects, so it keeps the old name for the rest of that run.
- `timezone` links `/etc/localtime` to the zone's file under `/usr/share/zoneinfo`, with
  `timedatectl set-timezone` on systemd and `ln -sf` elsewhere, and writes Debian's
  `/etc/timezone` where the host has one. A copy of the zone's file at `/etc/localtime` is in
  sync. A zone that is not there cannot be planned. A host with no zone data (Alpine's images have
  no `tzdata`) needs `package "tzdata"` before the zone, which then plans `(tzdata is not
  installed yet)` and is set in the same run.
- `mount` keeps the mount point's line in `/etc/fstab`, `src path fstype options dump passno`, and
  keeps it mounted. It makes the mount point and never formats anything. New `options` remount it
  (`mount -o remount`), and a new `src` or `fstype` unmounts it and mounts it again. Every line
  mounting at its path is replaced by its one line; the other lines stay as they are. `mounted =
  false` keeps the line and unmounts it; `present = false` removes the line and unmounts it. What
  is on the mounted file system (a path below it, a directory at it, a mount below it) comes after
  the mount in the order. Swap has no mount point: its line is a `lineInFile "/etc/fstab"`.
- `locale` makes a locale available, and with `default = true` makes it the host's `LANG`. It is
  there when `locale -a` lists it (`en_CA.UTF-8` as `en_CA.utf8`). On Debian and Ubuntu it is
  listed in `/etc/locale.gen`, with the character set `/usr/share/i18n/SUPPORTED` gives it, and
  made by `locale-gen`; these come from the package `locales`, which the images lack, so
  `package "locales"` comes before it and the locale plans `(locales is not installed yet)`. On
  the RHEL family a locale comes with its language's package, `glibc-langpack-en` for every `en_*`
  locale: a `package` declares it, and the locale before it plans `(glibc-langpack-en is not
  installed yet)`. Alpine's musl needs no locale data and takes every name, so there the locale
  has only its default to set. The default is the `LANG=` line of `/etc/default/locale` (Debian,
  Ubuntu, where it links to `/etc/locale.conf`), of `/etc/locale.conf` (the RHEL family), or of
  `/etc/profile.d/10-fettle-locale.sh` (Alpine, read before Alpine's own `20locale.sh`); the
  file's other lines (`LC_TIME=`) stay. It takes effect at the next login. The plan shows `+
  locale en_CA.UTF-8  LANG C.UTF-8 -> en_CA.UTF-8`. One locale of a host is its default.
  `present = false` comments its line out of `/etc/locale.gen` and runs `locale-gen`; on the
  RHEL family it cannot be planned while the langpack holds it, as removing the package removes
  every locale of the language. The C library's own `C`, `POSIX` and `C.UTF-8` are always there.

The checker refuses a key or a `value` the kernel cannot take (`E0299`), a host name that is not
one (`E0300`), a zone's name that is not one (`E0301`), and a mount point or a word of the fstab
line holding white space, a negative `dump` or `passno`, or `mounted = true` with `present =
false` (`E0302`); a locale's name that is not one (`E0350`), `default = true` with `present =
false` (`E0351`), and `present = false` on `C`, `POSIX` or `C.UTF-8` (`E0352`). A value computed
by the program is checked when the host is planned, in the same words.

### Waiting and retrying

`waitFor` waits for a condition on the host, a port, a URL or a path, before what follows it runs.
It changes nothing. Its title says what to wait for:

```fettle
service "postgresql"
  running = true

waitFor "port 5432"

waitFor "http://localhost:8000/health"
  contains = "ok"
  timeout = 2m

waitFor "/run/app/app.sock"
```

A port must take a TCP connection at `address` (`127.0.0.1` when not given). A URL must answer
with a 2xx status (or the `status` given). A path must exist. With `contains`, the URL's body or the
path's file must hold that text. A condition that already holds is in sync. One that does not
plans a wait, counted apart from the changes:

```
web1 (debian 12, amd64)
  ~ service postgresql                              start
  ~ waitFor port 5432                               (wait up to 5m)

Plan: 1 host; 0 to create, 1 to change, 0 to remove, 0 actions. 1 condition to wait for.
```

At apply the condition is probed every `delay` (`1s`) until it holds, `waited` in the progress
lines, or until `timeout` (`5m`) has passed. A wait that times out fails with what the last probe
saw, for example `it did not hold within 5m: status 503`, and stops that host, since what follows
it expects the condition met. A port is tested with `bash`'s `/dev/tcp`, else, on a BusyBox host,
by finding it listening in `/proc/net/tcp`, else with `nc -z`. A URL is fetched with `curl` or
`wget`, following redirects. The title is checked at `fettle check` (`E0296`), and so are the
fields each form takes (`E0297`, `E0298`).

Any resource can be tried again when its change fails, with `retries` and `delay`:

```fettle
command "migrate"
  run = cmd"/srv/app/bin/migrate"
  unless = cmd"/srv/app/bin/migrate --check"
  retries = 3
  delay = 10s
```

A failed try is followed, after `delay` (`5s` when not given), by a fresh probe. A resource the
probe finds as declared counts as changed. One that still differs is tried again, up to `retries`
more times (`0` by default). The actions a trigger runs are retried the same way. `timeout` bounds
each try, and a try that runs past it is not tried again. The plan does not mention retries. The
apply prints each failed try, and a resource that fails every time reports the last error:

```
web1  retry   command migrate: try 1 of 4 failed (a command failed, exited with
status 1); again in 10s
web1  changed command migrate
```

### Rollouts, failure limits and timeouts

An inventory's `rollout = Batches(size = 2, maxFailures = 0)` (on a group, a host or a `connect`)
applies the run's hosts a batch at a time: the selected hosts are cut into batches of `size` in the
inventory's order, and a batch starts only once every host of the one before has ended. Planning is
not batched. Where the selected hosts ask for different rollouts, the run takes the smallest batch
and the smallest `maxFailures` among them. Once more hosts have failed than `maxFailures` (or
`apply --max-failures n`) allows, no further host starts, even within a batch; hosts at work finish,
and those left are `not run`. A host not reached, not planned or timed out counts as failed. A
host's line then says `not run`, and the summary counts it only when there are any:

```
web1  [1/2]  changed 0, failed 1
web2  [2/2]  changed 2
db1   not run
web1, web2, db1: done in 6 s. 2 changed, 1 failed, 0 unreachable. 1 host not run.
```

`apply --stop-on-failure` stops a host at its first failed resource: everything after it on that
host is skipped. `--host-timeout 30s` (on `plan` and `apply`; units `ms`, `s`, `m`, `h`, `d`) bounds
a host's planning and, separately, its applying; a host past it is `timed out`, its session closed.
Every resource has a `timeout` field (`timeout = 30m`, ten minutes by default) bounding its change
and each action on it; one that runs longer is `timed out`, and as its session cannot be trusted,
the rest of that host is skipped.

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

Comments, `//` and `/* … */`, and blank lines may stand in it, kept as written.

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

## Packages

A package is a git repository of fettle source, its versions its tags (`v1.2.0`); there is no
registry server. A project names the packages it uses in `fettle.hocon` at its root:

```hocon
dependencies {
  ufw { git = "github.com/fettleops/ufw", version = "1.2.0" }
  pg { git = "github.com/fettleops/postgresql", version = "2.0.1", name = "postgresql" }
}
```

A package is a top-level module named by its URL's last segment, or its `name`, and its directories
are modules under it:

```fettle
import ufw.{allow, firewall}
import postgresql.kinds.{pgRole}
```

- `fettle get <url>[@<version>]` adds a dependency, or sets its version (the newest tag when none is
  given), then records the chosen packages in `fettle.sum`; `fettle get` alone records what
  `fettle.hocon` names. `fettle update [<package>]` moves the dependencies, or one, to their newest
  tags. `fettle vendor` copies the recorded packages into `vendor/`.
- Versions are chosen by minimum version selection, as Go chooses them: a package's own
  `fettle.hocon` names what it needs, and of each package the latest version anything asks for is
  used, never a newer one. A project holds one version of each package.
- `fettle.sum` records each package's version, commit and the SHA-256 of its tree, and every load
  checks the tree against it: a changed tree is an error, and so is a dependency the sum does not
  record (run `fettle get`). Commit both files.
- Packages are fetched with the system's `git` into `~/Library/Caches/fettle/pkg` on macOS
  (`$XDG_CACHE_HOME/fettle/pkg` elsewhere) and kept read-only. With a `vendor/`, loads read the
  packages from there and fetch nothing, for offline machines and CI.
- A package's templates, `local(…)` files and `source` paths (relative to the package) are read
  inside it, and a path that leaves it is refused; `private` declarations stay in their module. A
  package declares no hosts and reads no vault: those are the project's, and secrets reach its roles
  as parameters. A package is checked by the same checker as the project, and nothing in it runs on
  the operator's machine.

## Editor support

`grammars/` holds TextMate grammars for syntax highlighting: `fettle.tmLanguage.json` (scope
`source.fettle`) for `.fettle` files and `fettle-template.tmLanguage.json` (scope
`text.fettle-template`) for templates, whose `${…}` holes and directive lines embed `source.fettle`.
Any editor or highlighter that reads TextMate grammars takes them as they are; the documentation site
copies them for its ```` ```fettle ```` and ```` ```fettle-template ```` blocks. `tests/grammar_tests.avin`
holds their keyword, resource-kind and directive lists equal to the lexer's, parser's and checker's,
and their comments (`//`, and `/* … */` nesting) equal to the lexer's.

## Tests and examples

`tests/examples/site` holds the design's examples 2.1, 2.2, 2.3 and 2.5 as one project, and
`tests/golden` the graphs they evaluate to on Debian and Alpine. `examples/ubuntu-vps` is a whole
Ubuntu VPS — an operator account, hardened SSH, ufw and fail2ban, swap, unattended upgrades,
PostgreSQL with nightly dumps, a Python app under systemd, nginx with a Let's Encrypt certificate —
applied to a real machine; the documentation site walks through it file by file. `examples/rhel-vps`
is the same machine on RHEL 9 and 10, Rocky Linux, AlmaLinux and Fedora, with EPEL, firewalld and
SELinux, and has its own page on the site. Each database password is in the example's
`secrets.vault`, whose passphrase is not in the repository: make your own with `fettle vault
create`.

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

`scripts/release.sh <version> --out <dir>` builds the release tarball
`fettle-<version>-darwin-arm64.tar.gz`. It refuses unless the tree is clean and both avin.hocon's
package version and `val version` in `dev/avinlang/fettle/cli/cli.avin` are `<version>`; it checks
that the built `fettle --version` prints `fettle <version>`, that `otool -L` lists only `/usr/lib/`
libraries and that `fettle check examples/ubuntu-vps` passes, then prints the tarball's sha256 and,
as text, the `gh release create` and Homebrew commands that come next. It tags, releases and edits
nothing, and runs no marshal itself: run it under marshal. `sh scripts/release_test.sh` tests it with
a stub in place of the compiler.

fettle depends on [avin-lang/parsing](https://github.com/avin-lang/parsing) 0.6.0 for its parsing
of token streams.
