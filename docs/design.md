# Fettle: agentless configuration management

Design, 2026-11-18. "Fettle" is the name of both the tool and its language (section 9); files end in
`.fettle`. The decisions taken on this design are in section 10.

Fettle reads a program that describes the state a set of machines should be in, checks it, connects
to every machine over SSH, works out what differs, shows that as a plan, and changes only what
differs. It is one native executable, written in Avin. The operator's machine needs nothing else;
each target needs only `sshd` and a POSIX shell.

---

## 1. Goals and non-goals

**Goals**

1. **Self-contained.** One executable parses, checks and evaluates the language and drives the
   hosts. No Avin compiler, Python, Ruby or Homebrew on the operator's machine; no agent, daemon,
   interpreter or pre-installed package on a target beyond `sshd` and `/bin/sh`.
2. **Idempotent by construction.** Every resource kind reads the current state before acting, so a
   second `apply` of an unchanged program reports zero changes. The test harness asserts this.
3. **Nothing touches a host until the whole program is valid.** Syntax, types, names, exhaustiveness,
   resource conflicts and ordering cycles are found before the first connection.
4. **A real language, small enough to learn in an afternoon.** Records, enums, lists, maps, functions,
   `if`, `match`, `for`; static types; total evaluation (section 3.4).
5. **Plan, then apply.** `plan` shows exactly what `apply` would do, per host, as diffs.
6. **First-class tooling from the first release:** checker with exact spans, formatter, language
   server, plan/apply, a test command.
7. **Many hosts at once**, with per-host timeouts, live output and a failure summary.
8. **Safe shell.** Commands are built from typed values; the engine quotes. Secrets never reach a
   terminal, a log, a plan or a process's argument list.

**Non-goals (v1)**

- Windows targets, network devices, anything without a POSIX shell.
- Provisioning cloud infrastructure (creating VMs, DNS records, load balancers). That is Terraform's
  job; Fettle configures machines that already exist.
- A state file. The hosts are the state; Fettle reads them every time (section 4.6 on removal).
- A pull mode, a central server, or continuous enforcement (mgmt's reactive model).
- Turing-complete computation in the language (section 3.4).
- A secrets server. Secrets come from the environment, a file, a local command, or a vault file
  encrypted with a passphrase and kept in the repository beside the program (decision 16 in
  section 10).
- A package registry server. A package is a git repository, versioned by its tags and recorded with
  its hash in `fettle.sum` (decision 212).
- Container orchestration and image building (Kamal's territory), though section 2.7 shows a deploy.

---

## 2. Examples

A project is a directory. `inventory.fettle` names the hosts; other `.fettle` files hold roles, types
and templates, organised in modules by directory as Avin's are. Indentation is two spaces.

### 2.1 A web server: nginx, a TLS certificate, a reload on change

```fettle
// roles/web.fettle
module roles

data Site(domain: string, root: path = "/srv/www", port: int = 443)

role webServer(site: Site, certificate: string, key: secret)
  package "nginx"

  val tls = directory "/etc/nginx/tls"
    mode = 0o750

  val crt = file "${tls.path}/${site.domain}.crt"
    content = certificate
    mode = 0o644

  val k = file "${tls.path}/${site.domain}.key"
    content = key
    mode = 0o600

  val conf = file "/etc/nginx/conf.d/${site.domain}.conf"
    content = render("site.conf.tmpl", site = site, crt = crt.path, key = k.path)

  directory site.root
    owner = "www-data"

  service "nginx"
    running = true
    enabled = true
    on conf, crt, k -> reload
```

```fettle
// roles/site.conf.tmpl
@params(site: Site, crt: path, key: path)
server {
@if site.port == 443
  listen ${site.port} ssl;
@else
  listen ${site.port};
@end
  server_name ${site.domain};
  root ${site.root};
  ssl_certificate $crt;
  ssl_certificate_key $key;
}
```

What the reader should see:

- `package`, `directory`, `file` and `service` are resource **kinds**; the string after the kind is the
  resource's **title** (its identity on the host).
- Order: `crt` and `k` refer to `tls`, so they come after it; everything else runs in the order
  written. The engine needs no `after` here.
- `key` is a `secret`: the plan prints `content: (secret) changed`, never the bytes, and it travels on
  standard input, never in an argument list.
- `on conf, crt, k -> reload` reloads nginx once, after all three, only if any of them changed.
- The template declares its parameters, so using `site.prot` in it, or passing a `string` for
  `site`, is an error at `fettle check` with the template's line.

### 2.2 Users and their SSH keys across a group

```fettle
// roles/people.fettle
module roles

data Person(name: string, keys: [string], admin: bool = false)

role people(members: [Person], departed: [string])
  group "admins"

  for p in members
    user p.name
      shell = "/bin/bash"
      groups = if p.admin then ["admins"] else []
      authorizedKeys = p.keys

  for name in departed
    user name
      present = false

  file "/etc/sudoers.d/admins"
    content = "%admins ALL=(ALL) NOPASSWD: ALL\n"
    mode = 0o440
    validate = cmd("visudo", "-cf", staged)
```

```fettle
// team.fettle
val team = [
  Person("ana", ["ssh-ed25519 AAAAC3Nz…Qk ana@laptop"], admin = true),
  Person("bo", ["ssh-ed25519 AAAAC3Nz…7f bo@desk", "ssh-ed25519 AAAAC3Nz…a1 bo@phone"]),
]
```

`authorizedKeys` is exclusive: the user's `authorized_keys` holds exactly these lines afterwards. A
user with `groups = ["admins"]` depends on `group "admins"` because the engine knows a user's groups
name group resources (section 4.4). `staged` is the path of the uploaded file before it is moved into
place; it is a value of type `path` that exists only inside `validate`.

### 2.3 A per-distribution difference

```fettle
// roles/time.fettle
module roles

role timeSync(servers: [string])
  val (unit, config) = match host.distro
    Debian(_) | Ubuntu(_) -> ("chrony", "/etc/chrony/chrony.conf")
    Fedora(_) | Rhel(_) -> ("chronyd", "/etc/chrony.conf")
    Alpine(_) -> ("chronyd", "/etc/chrony/chrony.conf")
    other -> fail "timeSync does not support $other"

  package "chrony"

  val conf = file config
    content = lines(for s in servers yield "server $s iburst")

  service unit
    running = true
    enabled = true
    on conf -> restart
```

`host.distro` is a typed fact (section 5.1), an enum, so the `match` must be exhaustive: leaving out
the last arm is a checker error naming the variants not covered (`Arch`, `Macos`, `Other(_)`, …). The
package manager (apt, dnf, apk) and the service manager (systemd, openrc) are picked from facts; the
program says `package "chrony"` once. `fail` stops evaluation for that host only, with this
position, and that host is reported as failed before anything is applied to it. A role written for
one distribution says so in one line, `assert host.distro is Ubuntu(_) else "…"`, which stops the
host the same way (decision 218).

### 2.4 A reusable module

```fettle
// modules/postgres/postgres.fettle
module postgres

data Database(name: string, owner: string)

data Config(version: int = 16, listen: [string] = ["127.0.0.1"], databases: [Database] = [])

role server(config: Config)
  package "postgresql-${config.version}"

  val conf = file "/etc/postgresql/${config.version}/main/conf.d/fettle.conf"
    content = render("fettle.conf.tmpl", config = config)

  val svc = service "postgresql"
    running = true
    enabled = true
    on conf -> restart

  as "postgres"
    for db in config.databases
      database(db) after svc

private role database(db: Database)
  pgRole db.owner
  pgDatabase db.name
    owner = db.owner

// psql reads its query on standard input, where `:'v'` quotes the variable set by `-v`,
// so no name is ever spliced into SQL text.
private kind pgRole(name: string)
  probe = cmd("psql", "-tA", "-v", "r=$name").stdin("SELECT 1 FROM pg_roles WHERE rolname = :'r'")
  ok = probe.stdout.trim() == "1"
  apply = cmd("psql", "-v", "r=$name").stdin("CREATE ROLE :\"r\" LOGIN")
  show = "role $name"

private kind pgDatabase(name: string, owner: string)
  probe = cmd("psql", "-tA", "-v", "d=$name")
    .stdin("SELECT pg_get_userbyid(datdba) FROM pg_database WHERE datname = :'d'")
  ok = probe.stdout.trim() == owner
  apply = cmd("createdb", "-O", owner, name)
  show = "database $name owned by $owner"
```

and its use:

```fettle
import postgres.{Config, Database, server}

apply db -> server(Config(databases = [Database("app", "app")]))
```

A module is a directory; `private` keeps a declaration inside it; `as "postgres"` runs the resources
it contains as that user (a lexical block, never a mode left switched on). A role used inside a role
(`database(db) after svc`) is a group of resources: `after` orders all of them. The module ships its
own kinds (2.6) for what no built-in kind covers. A database that exists with another owner is a
change `createdb` cannot make; its `apply` fails, and the verify step reports that it did not converge
rather than claiming success.

### 2.5 An inventory with per-host variables

```fettle
// inventory.fettle
import roles.{Site, people, timeSync, webServer}

data WebVars(domain: string, workers: int = 4, canary: bool = false)

connect all
  user = "deploy"
  become = Sudo
  key = "~/.ssh/deploy_ed25519"

group web: WebVars
  workers = 8
  host web1 at "10.0.0.11"
    domain = "a.example.com"
  host web2 at "10.0.0.12"
    domain = "b.example.com"
    canary = true
  rollout = Batches(size = 1, maxFailures = 0)

group db
  host db1 at "10.0.0.21"
    hostKey = "SHA256:Xo4kJtq1…"

apply all -> people(team, departed = ["carl"])
apply all -> timeSync(["0.pool.ntp.org", "1.pool.ntp.org"])
apply web as h ->
  webServer(
    Site(h.vars.domain),
    certificate = local("certs/${h.vars.domain}.crt"),
    key = secret.file("~/secrets/${h.vars.domain}.key")
  )
```

- A group declares the type of its hosts' variables; the group gives defaults, each host gives the
  rest. A host missing `domain` is a checker error at the host's line.
- `apply <group> [as h] -> <roles>` binds roles to hosts. Inside, `h: Host[WebVars]`, so
  `h.vars.domain` is typed. A host may be in several groups; each `apply` sees that group's vars.
- `local("…")` reads a file next to the program at check time (it is part of what the program means;
  section 3.3). `secret.file` reads at run time and is never printed.
- `connect` sets connection defaults for a group (`all` is every host); a group or host overrides.

### 2.6 A custom resource kind

```fettle
// kinds/git.fettle
module kinds

kind gitConfig(key: string, value: string)
  probe = cmd"git config --system --get $key"
  ok = probe.stdout.trim() == value
  apply = cmd"git config --system $key $value"
  show = "$key = ${probe.stdout.trim()} -> $value"

role tools(settings: {string: string})
  for (k, v) in settings
    gitConfig k
      value = v
```

A `kind` is a new primitive whose first parameter is its title: `probe` reads the current state, `ok` is a pure expression over the
probe's result (`stdout`, `stderr`, `exit`), `apply` makes the change, and `show` is the line the plan
prints. The engine runs `apply` only when `ok` is false, then probes again and fails the resource if
`ok` is still false. A kind has no way to run a command without a probe, so it cannot be
non-idempotent by accident. A group of existing resources is a `role`, not a `kind`.

A kind whose `apply` makes directories says which with `makes`, a `[path]` over its parameters, so
a path the program puts in one may leave it to the kind's resource (decisions 220 and 222):

```fettle
kind appSetup(name: string)
  probe = cmd("test", "-d", "/etc/$name")
  ok = probe.exit == 0
  apply = cmd("app-setup", name)
  show = "set up $name"
  makes = ["/etc/$name"]
```

Every kind's resource has `present`, as a built-in's has. A kind that says whether its resource
exists, with `exists`, plans a missing one `+` and one that differs `~`; with `remove` as well, a
resource declared `present = false` is removed where it exists (decision 277):

```fettle
kind dockerNetwork(name: string)
  probe = cmd"docker network inspect $name"
  ok = probe.exit == 0
  exists = probe.exit == 0
  apply = cmd"docker network create $name"
  remove = cmd"docker network rm $name"
  show = "create"
```

A kind whose probe can tell nothing until a service runs names it with `needs`; where the plan
starts that service, the kind's resources wait for it and are probed once it runs (decision 296):

```fettle
kind dockerVolume(name: string)
  needs = service "docker"
  probe = cmd"docker volume inspect $name"
  ok = probe.exit == 0
  apply = cmd"docker volume create $name"
  show = "create"
```

A kind may also declare actions, which run only when a trigger fires them (section 4.6), never on a
plain apply:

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

An action is a command over the kind's parameters, a secret only on its standard input, and the
trigger is a built-in's in every respect, its pending record included (decision 214).

### 2.7 What the commands print

```
$ fettle plan web
web1 (debian 12, amd64)
  + package nginx                                   install 1.22.1-9
  + directory /etc/nginx/tls                        mode 0750, owner root:root
  + file /etc/nginx/tls/a.example.com.crt           1.8 KiB
  + file /etc/nginx/tls/a.example.com.key           (secret)
  + file /etc/nginx/conf.d/a.example.com.conf       9 lines
  > service nginx                                   start, enable; reload if triggered
web2 (debian 12, amd64)
  ~ file /etc/nginx/conf.d/b.example.com.conf
      @@ -2 +2 @@
      -  listen 80 ssl;
      +  listen 443 ssl;
  > service nginx                                   reload (file /etc/nginx/conf.d/b.example.com.conf)

Plan: 2 hosts; 5 to create, 1 to change, 0 to remove, 2 actions.
```

```
$ fettle apply web
web1  [6/6]  changed 6
web2  [2/2]  changed 2
web1, web2: done in 41 s. 8 changed, 0 failed, 0 unreachable.
```

```
error[E0207]: the field `mode` of `file` is a `mode`, but this is a `string`
  --> roles/web.fettle:17:12
   |
17 |     mode = "0600"
   |            ^^^^^^ a string
   |
help: a mode is written as an octal literal: `mode = 0o600`
```

---

## 3. The language

### 3.1 Syntax sketch

Light and indentation-based, two spaces a level, in the family of Avin's syntax so the user's
projects read alike. Comments are `//` to the line end and `/* … */`, which nests and runs over
lines (decision 199). A file may begin with `module a.b`; files in one directory
share a module.

```
file      = [module] {import} {decl}
decl      = data | val | role | fn | kind | apply | group | connect | test
data      = "data" Name ["(" params ")"] [NEWLINE INDENT {variant} DEDENT]
val       = ["private"] "val" pattern "=" expr
fn        = ["private"] Name "(" params ")" "->" type "=" expr
role      = ["private"] "role" name "(" params ")" block
kind      = ["private"] "kind" name "(" kparam {"," kparam} ")" NEWLINE INDENT {part} DEDENT
kparam    = ["key"] param                                // decision 268
part      = ("probe" | "ok" | "apply" | "show") "=" expr   // each once
block     = INDENT {stmt} DEDENT
stmt      = resource | "val" pattern "=" expr | if | for | match | call [after]
          | "as" expr block | "on" refs "->" action | "after" refs | field
resource  = kindName expr [block]                      // title, then fields
field     = name "=" expr
expr      = literal | name | expr "." name | call | "if" … "then" … "else" …
          | "match" expr arms | "for" pattern "in" expr ["if" expr] "yield" expr
          | "[" … "]" | "{" key ":" expr … "}" | "(" exprs ")" | operator forms
string    = "…" with $name and ${expr} interpolation, $$ a $; """…""" over lines  // 227
          | sh"…" | sh"""…""" | cmd"…" | cmd"""…"""     // decisions 213, 217
          | re"…"                                       // a regex: decision 238
```

`val x = <resource>` binds a reference to the resource (its fields are readable: `tls.path`). A role
call in statement position adds its resources; in `val` position it binds the group.

### 3.2 Types

- **Scalars:** `string`, `int` (64-bit, overflow is an error), `bool`, `path` (absolute, normalised),
  `mode` (`0o640`, range checked), `duration` (`30s`, `10m`), `size` (`512MiB`), `version` (made by
  `version("1.24.0-2ubuntu7")`, ordered as dpkg orders versions; decision 219).
- **Literal types are checked where the value is known.** `path "etc/x"` and `mode 0o1777777` are
  errors at `fettle check`; a computed path that is not absolute is an evaluation error at the
  expression's span, for that host. No regex validation of strings anywhere.
- **`data`**: nominal records with defaults (`data Site(domain: string, port: int = 443)`) and
  algebraic types (variants indented under the name, as Avin writes them). Construction by position
  or by name; `with` copies with changes (`site with { port = 8443 }`).
- **Collections:** a list `[T]` and a map `{K: V}` (keys `string` or `int`), each written as its
  literal is (`["a"]`, `{ "a": 1 }`), and `Set[T]` (decision 216); a tuple `(A, B)`, written as
  its value is (`("a", 1)`, decision 293); optional values `T?`
  with `none`, taken apart by `orElse` or by `match`: after a `none` arm a binding arm binds the `T`,
  and the pattern `Some(x)` matches a present value anywhere (decision 207).
- **`json`**: any JSON value, a string, int, bool, `none`, or a list or map of them, nested; a
  literal is one where one is expected, its items each of any JSON type (decision 273).
- **Facts and hosts:** `Host[V]`, `Distro`, `Arch`, `Os`, `Init` (section 5.1), all enums.
- **Resource references:** `File`, `Service`, `User`, …, each a subtype of `Resource`. Only a
  reference can appear in `on` and `after`.
- **`ref K`**, a kind's parameter naming a resource of the kind `K` by its title, alone, in a list
  (`[ref network]`) or optional (`ref network?`): written and read as a `string`, it orders the two
  resources as a built-in reference does (decision 276).
- **`secret`**: opaque. It cannot be compared, interpolated into a `string`, or converted; it can be
  a resource field whose kind declares it secret-capable (`file.content`, `user.password`), or joined
  with text by `secret.concat`, which is again a `secret`.
- **`Command`**: built by `cmd(program, args…)`; by the `cmd"…"` form, the same command written as
  one string, its literal text split into words at white space and each interpolation one word, no
  shell run (decision 213); or by the `sh"…"` form, whose literal text is shell (pipes,
  redirections) and whose interpolations are each quoted as one word, a list standing as a whole
  word outside quotes giving each element a word of its own (decision 267). Never a string.
- **`regex`**: made by `re"…"`, a pattern the regex functions take (section 3.6), with the number
  of its groups known to the checker. Never a string, and never interpolated (decision 238).
  `.stdin(text)` gives it input, a `string` or a `secret`; standard input is the only way a secret
  reaches a command.
- **No user-defined generics, classes, traits or subtyping** beyond resources. Built-in generic
  collections and functions (`map`, `filter`, `sortBy`, `groupBy`, `keys`, …) cover configuration.
- **Inference** is local. Parameters and the results of top-level `fn`s are written; `val`s are
  inferred. Records are checked against the expected type, so `{ … }` literals are rare.

### 3.3 Evaluation model

For each host, in this order:

1. **Parse and check every file** (no network). Positions on every node.
2. **Gather facts** for the hosts selected: one read-only shell script per host (5.1).
3. **Evaluate** the program for each host, with `host` bound to its facts and vars. Evaluation is
   **pure and deterministic**: no clock, no randomness, no environment variables, no network. The
   only inputs are the source files, files read with `local(…)` (read relative to the project, at
   check time, so they are part of the program), the inventory and the facts. Secrets are handles,
   resolved only by the engine when it needs the bytes.
4. The result is a **desired-state graph** of typed resources and trigger edges. It is checked:
   duplicate titles with conflicting fields, ordering cycles (reported with the cycle's path through
   source spans), and resource kinds no provider on this host can serve.
5. Only now does the **engine** read state (probes), diff, plan and apply.

Because evaluation is pure, `fettle check` can evaluate every host against cached facts
(`.fettle/facts/`) or fixtures with no connection, and the language server can do the same as you type.

### 3.4 How far computation goes: total

**Proposal: the language is total.** Every program terminates, by construction:

- No recursion: the call graph of `fn`s and roles must be acyclic; a cycle is a checker error that
  names it.
- No `while`, no unbounded loops. `for` ranges over a finite value (a list, a map, a set, a range of
  literal-bounded or computed `int`s).
- No higher-order recursion in disguise: a function value cannot be stored in a record and applied to
  itself, because functions are not first-class values beyond lambdas passed directly to the built-in
  collection functions.

Why total: configuration computes small things (names, lists, file contents). Starlark (Bazel)
dropped recursion and `while` for the same reason and is pleasant to use; Dhall and CUE show that
total configuration languages scale to large configurations; Nickel and Pkl chose general recursion
and in exchange cannot promise that `check` or the language server finishes. Totality buys:
`fettle check` over 500 hosts always finishes; the language server can evaluate on every keystroke; no
evaluation is ever a hang during a deploy. It costs: tree walks of arbitrary depth, which a
configuration does not need. Anything genuinely algorithmic happens on the host, through a command or
a custom kind. A size budget (evaluation steps, output bytes) stops a pathological program with a
clear error rather than a slow one.

### 3.5 What the checker refuses

Unknown names and fields (with the nearest spelling), type mismatches, non-exhaustive `match`,
unreachable arms, missing record fields, a group host missing vars, a `secret` in a `Command`'s
argument list or in a `string`, a `local(…)` file that does not exist, `staged` outside `validate`,
`on` naming something that is not a resource reference, an action the target kind does not have
(`on conf -> reload` on a `file`), call cycles, unused values and imports (warnings), duplicate
literal titles in one role (error unless identical, section 4.5), a name declared or imported twice,
and a binding that would shadow another name (decisions 75 and 76).

### 3.6 Built-in functions

A function of a value is called on it, with parentheses even when it takes nothing:
`"a,b".split(",")`, `xs.length()`. The free functions are those that make a value from parts of
equal standing or from outside the program: `cmd`, `lines`, `local`, `render`, `secret.…`,
`pathJoin` (decision 177) and `version` (decision 219). Every one is total: it walks its finite arguments once, and the only
functions it takes are lambdas written in place (section 3.4). A wrong number of arguments, an
argument of the wrong type or one given by name is E0267; a function the type does not have is
E0202, naming fettle's name where a Jinja filter's was written (`lower` → `toLower`).

| Function | Of | Gives | What it does |
|---|---|---|---|
| `split(sep)` | `string` | `[string]` | The pieces between each `sep`, empty pieces kept; `""` splits into characters (178) |
| `replace(old, new)` | `string` | `string` | Every occurrence of the literal `old`, left to right; an empty `old` changes nothing (178) |
| `startsWith(p)`, `endsWith(p)`, `contains(t)` | `string` | `bool` | Whether the literal text is there; the empty text always is |
| `trim()`, `toLower()`, `toUpper()` | `string` | `string` | Without leading and trailing spaces and control characters; in lower or upper case |
| `length()` | `string`, list, set, map | `int` | Characters, elements or entries |
| `toInt()` | `string` | `int` | An optional sign and decimal digits, in 64 bits; anything else is E0268 (179) |
| `toString()` | scalar | `string` | What `${…}` writes: a mode `0o640`, a duration `30s`, a size `512MiB` (180) |
| `orElse(d)` | `T?` | `T` | The value, or `d` where it is `none`; `T?` again when `d` is optional (181) |
| `get(k)` | `{K: V}` | `V?` | The value at `k`, or `none` (181) |
| `contains(k)`, `keys()`, `values()` | `{K: V}` | `bool`, `[K]`, `[V]` | Whether `k` is a key; the keys and values in the map's order |
| `merge(m)` | `{K: V}` | `{K: V}` | `m`'s entries over this map's: a shared key keeps its place and takes `m`'s value (182) |
| `contains(x)` | list, set | `bool` | Whether `x` is an element |
| `get(i)` | `[T]` | `T?` | The element at index `i` from 0, a negative `i` from the end (`-1` the last); `none` past either end (262) |
| `+` | `[T]`, `[T]` | `[T]` | The two lists joined, the left one's elements first (262) |
| `map(f)`, `filter(f)` | `[T]` | list | Each element through `f`; the elements for which `f` holds |
| `sort()` | `[T]`, `Set[T]` | `[T]` | In order: strings, ints, paths, modes, durations, sizes (E0269 otherwise) (182) |
| `sortBy(f)` | `[T]` | `[T]` | In the order of `f`'s key, one of those types; stable |
| `groupBy(f)` | `[T]` | `{K: [T]}` | Each key `f` gives (`string` or `int`) to its elements, keys in first-seen order (182) |
| `unique()` | `[T]` | `[T]` | Each element at its first place only |
| `flatten()` | `[[T]]` | `[T]` | The lists joined, one level |
| `mkString(sep)` | `[string]` | `string` | The strings with `sep` between (Jinja's `join`) |
| `cmd(program, args…)` | free | `Command` | Each argument a `string`, `path` or `int`, or a list of them whose elements are spliced in as separate words, in order; an empty list adds none (208). `cmd"prog ${a} ${xs}"` is the same command written as one string (213) |
| `pathJoin(a, b, …)` | free | `path` | The parts joined by `/` as Go's `path.Join` does and normalised; the first absolute (183) |
| `version(s)` | free | `version` | A Debian package version, `[epoch:]upstream[-revision]`, which `<`, `<=`, `>`, `>=`, `==` and `!=` compare as dpkg does; anything else is E0292 (219) |
| `basename()`, `dirname()` | `string`, `path` | `string`, same type | As the shell's `basename` and `dirname` (184) |
| `matches(p)` | `string` | `bool` | Whether the pattern `p`, a `re"…"` or a `string`, matches anywhere; `^…$` asks for the whole (238) |
| `find(p)`, `findAll(p)` | `string` | `string?`, `[string]` | The first match, or `none`; every match, left to right, not overlapping (238) |
| `groups(p)` | `string` | `string?`, `(string, …)?` | The first match's one group, or a tuple of its groups; a group that took no part is `""`; a pattern with none is E0327, one in a `string` E0326 (238) |
| `replaceAll(p, r)` | `string` | `string` | Every match replaced by the string `r` as it is, or by what the function `r` answers given the match's groups, or the match where there are none (E0328 on a wrong count) (238) |

**Encoders** write typed data as a config file's text, so a `file`'s `content` or a template's
`${…}` can be a structured file built from records, maps and lists (decisions 188–195). They take no
arguments and give a `string`:

| Function | Of | What it does |
|---|---|---|
| `toJson()` | any data | Compact JSON, no trailing newline, for a line or an interpolation (188) |
| `toPrettyJson()` | any data | JSON with each element on its own line, two spaces per level, ending with a newline (188) |
| `toYaml()` | any data | Block YAML, two spaces per level, lists indented under their key, ending with a newline; a string YAML could read as another type is double-quoted (190) |
| `toToml()` | map, record | A TOML document: plain keys, then `[tables]` and `[[arrays of tables]]`; a `none` left out (191) |
| `toIni()` | map, record | `key = value` lines, then `[sections]` of them; a `none` left out (192) |
| `toBase64()`, `fromBase64()` | `string` | The UTF-8 bytes in base64, padded, on one line; and back, line breaks left out (193) |
| `sha256()` | `string` | The SHA-256 digest of the UTF-8 bytes in lower-case hex, as `sha256sum` writes it (193) |

Every encoder writes the same value as the same text, so a plan never churns: a record's fields in
declaration order, a map's and a set's entries in their own order (189). A string, an int and a bool
are the format's own; a path, a mode, a duration and a size are strings as `${…}` writes them
(`"0o640"`, `"30s"`, `"512MiB"`); a variant with no fields is its name, one with fields a table of one
entry, its name to its fields (`{"Http": {"path": "/"}}`); a list, a set and a tuple are lists; an
int key is a string in JSON and TOML and an int in YAML; `none` is `null` in JSON and YAML. Text
other than the format's escapes is written as it is, UTF-8. No encoder writes a secret or a value
holding one (E0210, decision 194), nor a command, a resource or a host (E0271).

---

## 4. Resources and the engine

### 4.1 The contract

Each kind is a value in the engine with:

| Part | What it is |
|---|---|
| **schema** | fields, types, defaults, documentation, which fields may hold a secret, the actions it offers (`service`: `start`, `stop`, `restart`, `reload`; `command`: `run`; `reboot`: `restart`) |
| **providers** | per provider (apt, dnf, apk…): the probe, the diff, and the steps |
| **probe** | a POSIX shell fragment that prints the current state as `key=value` lines; the probes of every resource on a host are joined into **one script, one round trip** |
| **diff** | desired vs current → a list of typed changes; empty means `ok` |
| **steps** | changes → commands and uploads, run in order |
| **verify** | the probe again after the steps; still different means `failed: did not converge` |

A probe never changes anything. Once apply has changed the host it probes each later resource again
before acting on it, because an earlier resource may have changed it (a package creates
`/etc/nginx`), and nothing changes the host between that probe and the resource's turn (decision
253); the plan's batch probe is the preview, the probe at apply is the truth.

### 4.2 The vocabulary (v1)

| Kind | Title | Main fields |
|---|---|---|
| `package` | name | `present`, `version` (exact or `latest`), `refresh` (index age), `hold` (298) |
| `upgrade` | mode: `safe` or `full` | `refresh` (index age); every installed package upgraded (228) |
| `debconf` | question (`tzdata/Areas`) | `type`, `value` (secret-capable), `package`; before that package (297) |
| `reboot` | `if needed` or `on change` | action `restart`; `timeout` (`10m`) and `delay` (`5s`) bound and pace the wait for the host to come back (255) |
| `service` | name (and `user`) | `running`, `enabled`, `masked`, `user` (243); actions `start`, `stop`, `restart`, `reload` |
| `user` | name | `present`, `uid`, `group`, `groups` (exclusive), `shell`, `home`, `system`, `authorizedKeys`, `password` (secret hash) |
| `group` | name | `present`, `gid`, `system` |
| `groupMember` | group and user | `user`, `present`; one user in one group, the group's other members and the user's other groups not the program's (266) |
| `authorizedKey` | user and key | `key` (one public key line), `options`, `path` (another file), `present`; one key of `authorized_keys`, the rest not the program's (245) |
| `knownHost` | host (and `user`, `port`) | `key` (one host key, a list, or `ssh-keyscan`'s lines; required unless absent), `port` (`22`), `user` (that user's `~/.ssh/known_hosts`; none: `/etc/ssh/ssh_known_hosts`), `present`; the server's keys whole, the file's other lines not the program's (285) |
| `file` | path | `content` (string or secret), `source` (local file), `owner`, `group`, `mode`, `validate`, `present`; with neither `content` nor `source`, made empty when missing and its content never changed, Ansible's `touch` (287) |
| `directory` | path | `owner`, `group`, `mode`, `present`, `source` (copy a local tree, 163–165) with `fileMode`, `purge` (remove undeclared entries, off by default, 166–168), `recurse` (hand `owner`, `group`, `mode` and `fileMode` down to all it holds, off by default, 252) |
| `symlink` | path | `target`, `present` |
| `lineInFile` | path and line | `line`, `replaces` (anchored regex), `insertAfter`/`insertBefore` or `atStart` (239), `validate`, `present` |
| `blockInFile` | path and name | `name`, `block`, `comment`, `commentEnd`, `insertAfter`/`insertBefore` (anchored regex) or `atStart`, `validate`, `present` |
| `replaceInFile` | path and pattern | `pattern` (Avin regex), `replacement` (a string or a function of the groups), `onlyAfter`, `onlyBefore`, `validate` (239) |
| `iniSetting` | path, section and option | `option`, `section` (none: before the first header), `value` (none: a bare option), `separator`, `validate`, `present` (242) |
| `archive` | path | `url` or `source`, `sha256` (required), `into`, `creates`, `owner`, `group`, `stripComponents` |
| `aptRepository` | name | `uris`, `suites`, `components`, `architectures`, `key`, `keySha256`, `present`; a deb822 `.sources` file and its key (53) |
| `rpmRepository` | id | `description`, `baseurl`/`metalink`/`mirrorlist`, `enabled`, `gpgcheck`, `repoGpgcheck`, `key`, `keySha256`, `present`; a `.repo` file and its imported key (241) |
| `cron` | name | `schedule`, `user`, `command`, `environment`; one file in `/etc/cron.d` per job |
| `gitCheckout` | path | `repo` (required); one of `revision` (a full commit SHA-1), `branch`, `tag`; `update`, `owner`, `group`, `depth`, `present` (169–174, 244) |
| `venv` | path | `packages` (names for pip), `requirements` (a file on the host), `python`, `owner`, `group`, `present` (256) |
| `nodeModules` | a Node.js project's directory | `dev`, `owner`, `present`; `npm ci` from the lock file (256) |
| `npmPackage` | name | `version` (exact or `latest`), `present`; installed for the whole host (256) |
| `command` | name | `run`, and one of `creates`, `removes`, `unless`, `onlyIf`, or `on … -> run`; `always = true` says so; `okStatus` (`[0]`), `failIfOutputHas` |
| `waitFor` | `port <n>`, an `http(s)://` URL, or a path | `address` (a port's host, `127.0.0.1`), `status` (a URL's, one or a list; any 2xx), `contains`, `insecure` (an `https` URL's certificate unverified, 286); `timeout` (`5m`) and `delay` (`1s`) bound and pace the wait (235) |
| `sysctl` | key | `value`, `present`; the running value and a drop-in in `/etc/sysctl.d` (236) |
| `hostname` | the name | the running name and `/etc/hostname` (236) |
| `timezone` | the zone | `/etc/localtime` and Debian's `/etc/timezone` (236) |
| `mount` | mount point | `src`, `fstype`, `options`, `dump`, `passno`, `mounted`, `present`; its `/etc/fstab` line and the mount (236) |
| `locale` | the locale | `default`, `present`; made by `locale-gen` (Debian, Ubuntu) or a langpack (RHEL), and `LANG` (240) |
| `kernelModule` | module name | `params`, `persistent`, `present`; loaded by `modprobe`, and at boot by `/etc/modules-load.d` and `/etc/modprobe.d` (300) |
| `selinux` | mode | `policy`; `/etc/selinux/config` and `setenforce` (301) |
| `seboolean` | boolean | `value`, `persistent`; `setsebool` (301) |
| `sefcontext` | path expression | `type`, `restore`, `present`; `semanage fcontext`, then `restorecon -R` (301) |

Every kind also has `timeout`, `retries` (`0`) and `delay` (`5s`): a change or an action that fails
is tried again `retries` more times, `delay` apart (decision 235).

`render(template, args…)` makes a `file`'s `content`. Templates are text files whose first line
declares typed parameters (`@params(site: Site)`); the body uses `${expr}` and `@for`/`@if` lines.
The same checker checks them, so a typo in a template is found at `fettle check` with the template's
line, which is the whole difference from Jinja.

```
@for site in sites
server ${site.name};
@end
@if tls
listen 443 ssl;
@else if redirect
return 301 https://$host$request_uri;
@else
listen 80;
@end
```

A directive line is one whose first non-blank characters are `@for p in xs`, `@if cond`,
`@else if cond`, `@else` or `@end`; the whole line — its indentation, the directive and its line
end — writes nothing, and the lines between are written exactly as they stand. `@for` takes the
binding forms and collections of the language's `for`, its names in scope in its block only; `@if`
and `@else if` take a `bool`. `@else if` chains, `@else` comes at most once and last, and every
block closes with `@end`; blocks nest. `@@` at the start of a line writes one `@`; any other line
beginning with `@` is text. `@/* … */` is a template comment (decision 209): it runs over lines, nests,
and writes nothing, and a line holding only comments writes no line.

A `command` with no guard and no trigger is a checker error; `always = true` makes it legal and the
plan shows it as `! runs every time`. A command succeeds when it exits with a status `okStatus`
lists (`[0]` when not given) and, with `failIfOutputHas`, neither its standard output nor its
standard error holds that text (decision 226).

### 4.3 Files

Content goes to the host over the command channel's standard input, never SFTP and never an argument:
the engine writes it to a temporary file in the destination's directory, sets owner and mode, runs
`validate` on it (`staged`), and `mv`s it into place, so a reader never sees half a file and a config
that does not validate never replaces a working one. Comparison is by SHA-256 on the host
(`sha256sum`, `shasum -a 256` or `openssl dgst`, chosen from facts). The plan shows a unified diff for
text files under 256 KiB whose content is not a secret; otherwise sizes and `changed`.

### 4.4 Ordering

1. **References.** A field that names a resource (`tls.path`, `on conf`, `after svc`) orders after it.
2. **Known relationships** (Puppet's autorequire): a path after its parent `directory`; a file's
   or an archive's `owner`/`group` after the `user`/`group` of that name; a user after the groups it lists; a
   `symlink` after its target if managed; a `gitCheckout` after the `directory` of its path or the
   nearest one above it, its `owner`/`group`, a `package "git"` (decision 173), and the SSH and git
   files of its account (decision 259). A custom kind's parameter of a type `ref K` orders its
   resource after every resource of the kind `K` whose title it names (decision 276).
3. **Declaration order** for everything else, as Puppet does since 3.3: the program runs in the order a
   reader sees it. This removes almost every `after` from real programs and makes output stable.
4. **`after a, b`** where nothing above says it.
5. **Removals run in reverse.** A resource declared `present = false` is removed after everything that
   is created or changed, and the removals run in the reverse of the order above: whatever must exist
   before X to create it is removed after X (a user before its groups, a file before its directory, a
   cron job before its user, a service stopped before its package goes) (decision 135).

A trigger is no ordering: it orders only its action, never the resource the action runs on (4.6,
decision 233).

A cycle is a checker error (or an evaluation error when it depends on host values) printing each edge
with its source span and why it exists.

### 4.5 Identity and duplicates

A resource's identity is kind plus title per host (`package nginx`); a `lineInFile`'s is its path
plus its line, so one path holds several (decision 133), and a `blockInFile`'s its path plus its
name (decision 157). Two declarations of one identity
with **identical** fields merge (two roles may both want `package "git"`); with any difference they
are an error that shows both positions and the differing fields.

### 4.6 Triggers

`on a, b -> action` adds a trigger edge, naming an action of the resource whose block holds it: a
built-in kind's (a service's `reload` or `restart`, a command's `run`) or one a declared kind declares
with `action name = …` (2.6). The action runs at most once per run, right after the last of its
sources and the resource it runs on, and only if a source changed; a source that failed or was
skipped leaves it pending. The trigger orders nothing else: the resource's own state (`running`,
`enabled`, its fields) applies where 4.4 puts it, as Ansible's handler leaves its task where it
stands (decision 233). So a service a role installs and starts early, whose site configuration is
written later, starts before it and reloads after it:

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

`server()` declares the service first, so nginx is running when certbot asks it to serve the
challenge, and the reload follows the site's file. A source of `on` may also be a value its role
binds later, in the block that holds the resource or one around it, so the service could be
declared with its trigger before `val conf`.

Ansible's handlers have a known hole: a run that changes the config and then fails before the
handler leaves the service on the old config, and the next run sees no change. Fettle closes it:
before applying a change that triggers an action, the engine records the pending action on the host
(`/var/lib/fettle/pending`, or `~/.local/state/fettle/pending` for a non-root login), and clears it when
the action has run. The next run starts by running anything still pending, which the plan shows.
One apply at a time works on a host: an apply holds a lock beside the record for its whole run,
and a second one waits for it (decision 294).

**Removal** is explicit: `present = false`. There is no state file, so a resource deleted from the
program is no longer managed, not removed (section 10, decision 4).

### 4.7 Providers

Chosen from facts per host; a program can force one (`package "x"` with `provider = Apt`).

| Kind | v1 providers | later |
|---|---|---|
| `package` | apt, dnf, apk | pacman, zypper, brew |
| `upgrade` | apt, dnf, apk | pacman, zypper |
| `debconf` | debconf (Debian, Ubuntu) | |
| `service` | systemd, openrc | launchd |
| `user`/`group` | shadow utils (`useradd`…), busybox (`adduser`) | macOS `dscl` |
| `kernelModule` | kmod's or BusyBox's `modprobe`; `modules-load.d` (systemd, OpenRC) | |
| `selinux`/`seboolean`/`sefcontext` | libselinux-utils, policycoreutils, `semanage` (RHEL family, Fedora) | |

Adjacent `package` resources with no ordering edge between them install in one command. A provider's
index refresh (`apt-get update`) happens once per run, only when something will be installed or
upgraded (by a `package` or an `upgrade`), and only if older than `refresh` (1 h by default). Every
command that takes the package manager's lock waits for it for half the resource's `timeout`
(decision 231).

---

## 5. Execution

### 5.1 Facts

One script, one round trip, read-only, POSIX `sh` plus `uname`, `id` and `/etc/os-release`; it
checks which tools exist with `command -v`. The result is typed:

```fettle
data Host[V](name: string, address: string, vars: V, os: Os, distro: Distro, arch: Arch,
             init: Init, cpus: int, memory: size, hostname: string, user: string, login: string,
             root: bool, codename: string?, kernel: string, swap: size, vm: string?,
             container: string?,
             defaultInterface: string?, ipv4: string?, ipv6: string?, allIpv4: [string],
             allIpv6: [string], interfaces: {string: HostInterface}, mounts: {string: HostMount})
data HostInterface(name: string, mac: string?, ipv4: string?, ipv6: string?,
                   ipv4Addresses: [HostAddress], ipv6Addresses: [HostAddress])
data HostAddress(ip: string, prefix: int)
data HostMount(path: path, device: string, fstype: string, size: size, free: size)
data Distro
  Debian(version: int)
  Ubuntu(version: string)
  Fedora(version: int)
  Rhel(version: int)
  Alpine(version: string)
  Arch
  Macos(version: string)
  Other(id: string)
```

`user` and `root` are the account resources are applied as (root under `become`, decision 68);
`login` is the account fettle logs in as, which is not a fact the script gathers but the
connection's: the inventory's `user`, else the SSH configuration's `User`, else the local user. On
`--local`, and on a host with no `become`, `login` is `user` (decision 187).

`host.interface(name)` and `host.mount(path)` give one entry of the two maps, or stop the host's
plan (decision 249).

`fettle facts <targets>` prints and caches them in `.fettle/facts/` (git-ignored), which `fettle check`
and the language server use. Custom facts (a typed probe) come later.

### 5.2 Plan

Text as in section 2.7: per host, one line per resource that is not `ok` (`+` create, `~` change,
`-` remove, `>` action, `!` command that always runs, `*` a resource or action that may change or run
by what is applied before it, decision 260), unified diffs under changed text, secrets as
`(secret)`, then a summary line. `--json` writes the same plan for machines. `fettle plan -o plan.fettle-plan`
saves it; `fettle apply plan.fettle-plan` applies exactly that, refusing any host whose probes no longer
match what the plan saw (Terraform's saved plan). Exit status: 0 no changes, 2 changes, 1 error.

### 5.3 Apply and reporting

`apply` plans first and, at a terminal, asks before changing anything (`--yes` skips the question).
Each resource ends `ok`, `changed`, `failed` or `skipped` (a dependency failed); each host ends
`done`, `failed` or `unreachable`. The summary lists every failure with the host, the resource's
source span, the command (secrets elided), the exit status and the last 20 lines of its standard
error. `-v` streams every command's output, each line prefixed with its host.

### 5.4 Parallelism and fan-out

One lightweight thread per host (Avin's threads; libssh2 sessions run non-blocking on the runtime's
poller, so hundreds cost no worker each), at most `--parallel` (32) connected at once. Per host:
`--host-timeout` (default none) and a per-resource `timeout` (default 10 min) through `withTimeout`.
At a terminal, a live view (avin-lang/tui) shows one row per host: state, current resource, counts;
elsewhere, plain prefixed lines. A group's `rollout = Batches(size, maxFailures)` applies hosts in
batches and stops starting batches past `maxFailures`; Ctrl-C stops starting new resources, lets
running ones finish, records pending triggers and prints the summary. `plan` fans out through the
same code as `apply`, with the same `--parallel` default and validation and `--host-timeout`
bounding a host's planning; what it prints is the same at any `--parallel` (decisions 175, 176).

### 5.5 Failure policy

- **Within a host:** a failed resource skips everything that depends on it (by any edge in 4.4,
  including triggers), and independent resources continue (Puppet's behaviour).
  `--stop-on-failure` stops the host at its first failure.
- **Across hosts:** other hosts continue; `--max-failures N` stops starting new hosts.
- **Unreachable** (connection, handshake, host key, authentication) is its own outcome, so a summary
  separates "the network is wrong" from "the program is wrong".

### 5.6 Become

The login user is `connect.user`. `become = Sudo | SudoPassword(secret) | Doas | NoBecome` sets how a
resource runs as another user, `root` by default; `as "postgres"` changes the user for a lexical block.
`Sudo` runs `sudo -n` (no password, failing at once rather than hanging on a prompt);
`SudoPassword` passes the secret on standard input with `sudo -S -p ''`. A file's content reaches a
root-owned path through the same channel (4.3), so no SFTP permission question arises.

### 5.7 Connection and authentication

- Through avin-lang/ssh (libssh2): agent first (`SSH_AUTH_SOCK`), then `key` files (passphrase a
  secret), then `password` (a secret, never a command-line option).
- **Host keys** are strict by default against `~/.ssh/known_hosts`. `hostKey = "SHA256:…"` pins one
  in the inventory. `fettle trust <targets>` connects, prints each fingerprint and adds it on
  confirmation; `--accept-new` does that during a run, for throwaway machines.
- One session per host per run, with keepalives; every command is an exec on it.

---

## 6. Tooling

### 6.1 The CLI

```
fettle check [path]              parse, check, evaluate every host against cached facts
fettle fmt [--check] [path…]     format in place
fettle lsp                       language server on standard input and output
fettle facts <targets>           gather, print and cache facts
fettle roles [dir]               the roles the program applies (decision 248)
fettle plan <targets> [--only names] [--skip names] [-o file] [--json] [--parallel n] [--host-timeout d]
                                 plans hosts concurrently as apply does (decisions 113, 175, 176)
fettle apply <targets> | <plan file> [--only names] [--skip names] [--yes] [--parallel n] [--stop-on-failure] [--max-failures n]
fettle run <targets> [--become] [--parallel n] [--max-failures n] -- <command> [args…]
                                 one command on every host, not a resource (decisions 151-156)
fettle test [filter] [--integration]
fettle trust <targets>
fettle graph <host>              the ordered graph as DOT
fettle explain <code>            the long form of a diagnostic
```

Targets: groups and hosts by name, `web,db`, `web:!web2`.

### 6.2 Checker and diagnostics

Every node has a span. The parser recovers (the parsing library's `recover`) and reports every
syntax error in a file; the checker reports every type error. Diagnostics carry a code, a primary
span, secondary labels, notes and a suggested edit where one is certain (the language server offers
it as a quick fix). Evaluation errors name the host and the span. Each code has an `explain` page.

### 6.3 Formatter

One style, no options: two spaces, one blank line between top-level declarations, aligned nothing,
comments kept (a block comment as written, decision 199), lines over 80 characters broken at list
items or before the operators of a chain, and a list written with a comma after its last item kept
broken (decision 215). It parses its own output and compares syntax trees before writing, as
`avin fmt` does.

### 6.4 Language server (scope)

v1: diagnostics (including evaluation errors against cached facts), hover (types, a field's
documentation, a host's facts), go to definition (roles, types, templates, inventory hosts),
document symbols (resources as an outline), formatting, completion of field names, enum variants,
resource kinds and host names. Later: rename, references, semantic tokens, code actions beyond fixes.

### 6.5 Tests

Three levels, all through `fettle test`:

```fettle
// tests/web.test.fettle
import roles.{Site, webServer}

test "the key is private and nginx reloads when it changes"
  val g = evaluate(webServer(Site("x.test"), "CERT", secret.literal("KEY")), facts.debian(12))
  expect g.file("/etc/nginx/tls/x.test.key").mode == 0o600
  expect g.triggers(g.file("/etc/nginx/tls/x.test.key"), g.service("nginx"), Reload)

test "alpine uses openrc"
  val g = evaluate(timeSync(["pool.ntp.org"]), facts.alpine("3.20"))
  expect g.service("chronyd").provider == OpenRc

target debian12 = container("debian:12-systemd")
target alpine = container("alpine:3.20")
```

1. **Pure tests**: evaluate roles against fact fixtures and assert on the graph. No hosts, milliseconds.
2. **Snapshots**: `fettle test --snapshot` writes each role's from-scratch plan per fixture to
   `tests/snapshots/` and compares later runs with them.
3. **Integration**: `--integration` starts each `target` (a container with `sshd` through docker or
   podman, if present on the operator machine, or a local unprivileged `sshd` as avin-lang/ssh's tests
   do), applies the program, **applies it again and fails unless the second run changes nothing**,
   runs the program's `verify` commands, and removes the target. Docker is needed only for this
   level and only by whoever runs it.

---

## 7. How it is built in Avin

One package, `dev.avinlang.fettle` (renamed with the tool), one executable.

| Module | Holds | Rough size |
|---|---|---|
| `syntax` | lexer (indentation, interpolation, templates), parser with recovery, syntax tree with spans | 3,000 |
| `check` | name resolution, modules and imports, types, exhaustiveness, call-graph acyclicity, secret flow | 4,500 |
| `eval` | the interpreter: values, roles, `for`/`match`, templates; builds the graph | 2,000 |
| `graph` | identities, merging, ordering edges, cycles, triggers | 1,000 |
| `kinds` | schema and providers of each kind; custom kinds | 3,500 |
| `shell` | `Command`, POSIX quoting, script assembly, probe output parsing | 800 |
| `facts` | the facts script and its parser | 500 |
| `engine` | plan, apply, verify, pending triggers, failure policy | 2,000 |
| `transport` | sessions, become, uploads over stdin, a local transport for tests | 800 |
| `runner` | fan-out, timeouts, batches, live and plain output | 1,000 |
| `report` | plan text, line diffs, JSON, diagnostics rendering | 1,200 |
| `fmt` | formatter | 1,000 |
| `lsp` | protocol, the requests in 6.4 | 2,000 |
| `testing` | `test` blocks, fixtures, snapshots, targets | 1,200 |
| `cli` | commands and options | 600 |

About 25,000 lines with tests double that. Dependencies: avin-lang/ssh, avin-lang/parsing,
avin-lang/json, avin-lang/tui. The standard library supplies threads and timeouts, SHA-256, hex,
processes (for test targets), `glob`, signals.

The parser: a hand-written lexer that emits `INDENT`/`DEDENT`/`NEWLINE` and string-interpolation
tokens, with the grammar in the parsing library over those tokens. The checker and the evaluator are a
tree-walking front end on the Kite pattern in avin-lang/parsing's examples, which already shows a
checker that reports every mistake and a tree-walking evaluator in Avin.

---

## 8. Phased plan and what Avin needs

### 8.1 Phases

**Phase 1, the MVP: one real web server and its users, from a clean machine, twice.**
Syntax, checker, evaluator, templates; `check`, `fmt`, `facts`, `plan`, `apply`, `trust`, `test`
(pure and integration with the idempotence check); inventory with typed vars; kinds `package` (apt,
dnf, apk), `file`, `directory`, `symlink`, `user`, `group`, `service` (systemd, openrc), `command`
with guards; triggers with the pending record; secrets from env, file and command; `Sudo` and
`SudoPassword`; strict host keys and pins; fan-out with `--parallel`, timeouts and plain output;
language server: diagnostics, hover, definition, symbols, formatting. Examples 2.1, 2.2, 2.3 and 2.5
run end to end against containers.

**Phase 2.** Custom kinds (2.6), `lineInFile`, `archive`, `cron`; modules across directories with
`private` (2.4); saved plans and `--json`; the live terminal view; rollout batches; completion and
rename in the language server; snapshots; `graph`, `explain`; launchd, brew, pacman, `Doas`.

**Phase 3.** Packages from git with a lock file (done: decision 212); reading `~/.ssh/config`; jump hosts; facts of other
hosts in a program (a two-pass run); custom facts; an opt-in managed set for pruning removed
resources; a dynamic inventory read from a command's typed JSON.

### 8.2 Avin features and libraries it needs

| Need | Status |
|---|---|
| Linking libssh2 and its crypto library **statically** into an Avin executable, so the binary needs no Homebrew at run time. | Present (avin 0.0.35: the manifest's `c-linking` block, static or dynamic per library) |
| Avin building and running on **Linux** (x86_64, arm64) for operators and CI on Linux. | **Planned** (avin's `docs/content/compiler/linux.md`; waits on Sysl's Linux builds) |
| avin-lang/ssh: requesting a **PTY** (for hosts whose sudoers say `requiretty`). | Present (ssh 0.0.1: `exec(…, pty = Some(Pty(…)))`) |
| avin-lang/ssh: **direct-tcpip channels** for jump hosts (phase 3). | Present (ssh 0.0.1: `tunnel(host, port)`, `ProxyJump`) |
| Reading `~/.ssh/config` (phase 3). | Present (ssh 0.0.1: `SshConfig.load()`, `connect(alias)`) |
| A **language server protocol library in Avin** (framing over stdio, the protocol's types). | Present (avin-lang/lsp; its `--stdio` transport is in progress) |
| A **line diff** (Myers) for plan output. | Present (avin 0.0.35: `avin.diff`, unified output) |
| The parsing library over a **token stream with indentation**. | Present (parsing 0.6.0: `Tokens`, `TokenParsers`); an offside-rule helper is in progress |
| Reading a **password or passphrase from the terminal without echo** (`SudoPassword`, key passphrases when not in env). | Present (avin 0.0.35: `avin.io.readSecret`) |
| Threads, `withTimeout`, SHA-256, hex, `glob`, processes, signals, TUI, JSON, parser error recovery. | Present |

---

## 9. Names

The name serves the tool, the language and the file extension, and is typed hundreds of times a day.

**fettle, chosen by the user 2026-11-18**: to fettle is to put a thing in good order, and "in fine
fettle" is the state the hosts are kept in; `fettle plan`, `fettle apply` read as commands; files end
in `.fettle`; the repository is fettleops/fettle, and the site is fettleops.sh. The names weighed
before it:

| Name | For it | Against it |
|---|---|---|
| tend | a verb for the job ("tend the web hosts"); four letters | a common English word, hard to search for |
| rig | short; "rig the servers" | many projects named rig |
| bosun | the ship's officer who keeps the gear in order; distinctive | harder to type and spell; an existing alerting tool was named Bosun |
| steward | clear meaning | long, and a common product name |
| muster | gathers hosts | says "gather", not "configure" |
| ward | to keep watch | reads as security tooling |

## Prior art: what is taken from each

| System | Taken | Left |
|---|---|---|
| **Ansible** | agentless over SSH, facts gathered first, idempotent modules, handlers, `validate` on files, `serial`/`max_fail_percentage` as rollout batches | YAML with Jinja (untyped, stringly, evaluated mid-run); per-task round trips; a Python dependency on the target; handlers lost on failure |
| **Puppet** | a typed resource graph; autorequire; manifest order as the default; a resource's identity and duplicate detection; skipping only dependents on failure; refresh (notify/subscribe) | an agent and a master; a language that grew ad hoc |
| **Chef** | resources with actions (`reload`, `restart`); `only_if`/`not_if` guards | a general-purpose host language, so specs are programs with side effects |
| **pyinfra** | two phases, compute operations then execute; a plain POSIX shell target | operations as Python with no static checking |
| **Nix / NixOS** | pure evaluation into a configuration, activation separate; deterministic inputs | the store, generations and the learning curve |
| **Terraform / HCL** | `plan`/`apply`, saved plans, the summary line and exit codes, the dependency graph from references, providers | a state file, which Fettle replaces with probing hosts that are themselves the state |
| **CUE, Dhall, Pkl, Nickel** | a typed configuration language with a formatter and language server from the start; Dhall's and CUE's totality, against Nickel's and Pkl's generality (3.4) | CUE's unification lattice and Dhall's lambda-calculus surface, both harder to read than records and functions |
| **Starlark** | no recursion, no `while`, deterministic, an interpreter embedded in one binary | Python's syntax and dynamic typing |
| **mgmt** | the idea that resources are a graph with typed edges | reactive, continuously running enforcement (a non-goal) |
| **Kamal** | rolling batches and a single command a person can run from a laptop; the deploy as an ordinary use of the tool | Docker as the unit of everything |
| **edadma/provision (2022)** | agentless single binary over libssh2; validate before touching a host; a small fixed vocabulary; terse specs | see the fixes below |

The 2022 prototype's problems, each answered: not idempotent (4.1, probe/diff/verify on every kind);
strings checked by regexes (3.2, typed literals checked by the checker); no abstraction (roles,
functions, `if`, `for`, `match`, typed vars); `become` and `def` as hidden global state (`as` blocks,
`val`, no mutation); no handlers (4.6); one host, a password on the command line, apt only (5.4,
5.7, 4.7); shell by concatenation (3.2 `Command`, `sh"…"`).

---

## 10. Decisions (2026-11-18)

1. **The name** is **fettle**, chosen by the user; files end in `.fettle`, and the repository is
   fettleops/fettle.
2. **The syntax is indentation-based**, two spaces a level, in Avin's family, so one person's
   languages read alike and programs stay terse.
3. **The language is total**: no recursion, no `while` (section 3.4); this is revisited only for a
   real program that needs more.
4. **Removal is explicit** (`present = false`) in v1. An opt-in managed set (`prune = true` per kind)
   comes in phase 3, since silent removal is the most dangerous thing a configuration tool can do.
5. **Identical duplicate declarations merge**; any difference is an error showing both positions.
6. **The pending-trigger record** (`/var/lib/fettle/pending`) is kept on the target. It closes the
   lost-restart hole and is the only thing Fettle leaves on a host.
7. **Cross-host data:** inventory values of every host are visible to every host in v1; facts of
   other hosts come in phase 3.
8. **Files travel over the command's standard input**, never SFTP: it works with `become`, works
   where the SFTP subsystem is disabled, and is one code path.
9. **Integration targets are containers first** (docker or podman with systemd images), a local
   unprivileged `sshd` for the kinds that need no root, and VMs later only if systemd in containers
   proves unreliable.
10. **Static linking** of libssh2 and its crypto library becomes Avin's own item in its C bindings,
    done before phase 1 ships; until then development builds link dynamically.
11. **Operator platforms for the first release** are macOS arm64 and Linux x86_64, subject to the
    Linux unknown in 8.2.
12. **Package versions** are exact or `latest` in v1, never ranges, which would change plans with no
    program change.
13. **`apply` asks for confirmation at a terminal** after printing the plan; `--yes` skips it for
    scripts and CI.
14. **`become` defaults to root through `Sudo` when the inventory sets `become`**, since nearly every
    resource needs it; a host with no `become` runs as the login user.
15. **The inventory is static in v1**; phase 3 reads a local command's JSON against a declared type,
    so it stays checked.

### Decided 2026-11-19, for the first real use (a VPS)

The user's goal: *"get fettle to a point where i can use it to set up a vps"*, with Caddy as the web
server, and Fettle staying generally useful. These were decided on the user's delegation. Review with
the user.

16. **A vault is in phase 1** (the user asked for one, after Ansible's Vault). A vault file
    (`*.vault`) holds named secrets encrypted with a passphrase, and is meant to be committed beside
    the program.
    - **Plaintext:** one `name = "text"` or `name = """…"""` a line, in Fettle's own string syntax.
    - **Reading:** `secret.vault("secrets.vault", "dbPassword")` reads a secret from it, relative
      to the file that names it. `fettle check` checks the names when a passphrase is available, and
      `plan` always does.
    - **Commands:** `fettle vault create | edit | view | encrypt | decrypt | rekey <file>`.
    - **The passphrase comes from**, in order: `--vault-password-file`, `--vault-password-command`,
      `FETTLE_VAULT_PASSWORD`, else a prompt at the terminal without echo. There is one passphrase
      a run in v1; several vault ids come later if needed.
    - **Crypto is libsodium, bound directly** (the user: any C library may be bound), and linked
      statically through the manifest's `c-linking` block, so the binary still stands alone.
      - Argon2id (`crypto_pwhash`) derives the key from the passphrase and a fresh salt, with its
        ops and memory limits stored in the header.
      - The cipher is XChaCha20-Poly1305 IETF with a random 24-byte nonce and the header as
        associated data.
      - Adding scrypt and XChaCha20-Poly1305 to `avin.crypto` was the alternative. It was left
        because a reviewed C library was at hand and Avin has no other user for them yet.
    - **The file is text:** a header line `$FETTLE_VAULT;1;XCHACHA20-POLY1305;ARGON2ID;<ops>;<mem>`,
      then base64 lines of 76 characters, so git sees a text file.
    - **`edit`** decrypts into a fresh `0700` directory, runs `$VISUAL`/`$EDITOR`, re-encrypts with a
      new salt and nonce, and removes the plaintext. A file that does not parse after editing is
      offered for re-editing, never saved.
17. **Caddy needs no Caddy-specific kind.** It is a `package`, a `file` for the Caddyfile (with
    `validate = cmd("caddy", "validate", "--config", "%s", "--adapter", "caddyfile")` style
    validation), and a `service` reloaded on change; Caddy obtains its own certificates.
    - **`aptRepository` joins phase 1's kinds**, since every vendor repository (Caddy, Docker,
      Node, PostgreSQL) needs one. Its fields are name, URIs, suites, components, and a signing
      key fetched from a URL and pinned by its SHA-256, written to `/etc/apt/keyrings/` and named by
      `signed-by` in a deb822 `.sources` file. A changed repository refreshes the package index
      before any package is applied.
    - **A `download` kind** (url, sha256, path, owner, mode) joins too, for single binaries and
      keys that come from no repository.
18. **A worked VPS example**: one Debian or Ubuntu host. It sets up an admin user with SSH keys,
    hardens sshd (no passwords, no root login, validated with `sshd -t` and reloaded), enables the
    firewall with `ufw` through guarded `command`s, turns on unattended upgrades, and runs Caddy
    serving a site. It ships in `examples/vps` and is run end to end against the test containers.
19. **The vault's details**, settling what 16 leaves open:
    - **The body** is base64 of the 16-byte salt, the 24-byte nonce, then the ciphertext and its
      16-byte tag. The associated data is the header line without its line end. A header's limits
      must lie within 1–16 passes and 8 KiB–4 GiB, checked before any key is derived, so a changed
      header cannot make opening take minutes or exhaust memory; new vaults use libsodium's moderate
      limits (3 passes, 256 MiB). Reading accepts CRLF line ends.
    - **The plaintext** allows `//` and `/* … */` comments and blank lines, kept as written since the text is sealed
      as it is; a line is not indented, and a string holds no `$name` or `${…}` (`$$` writes a dollar). Its errors
      are `E05xx` (`E0501` a line that is no secret, `E0502` a name given twice, `E0503` an
      interpolation); `secret.vault`'s are `E0250`–`E0253` in the checker and `E0322`–`E0323` in
      evaluation.
    - **Passphrase sources:** a file's or a command's text loses one line end; the command runs under
      `/bin/sh -c`; a source that fails or gives an empty passphrase is an error, never a fall to the
      next source. `rekey` takes the new passphrase from `--new-vault-password-file`, otherwise
      prompts twice; `encrypt` confirms a typed passphrase as `create` does.
    - **`check` never prompts**: it checks a vault's names only with a file, a command or
      `FETTLE_VAULT_PASSWORD`, and otherwise leaves them to the run that opens the vault. `graph` (and
      later `plan`) asks, once a run, and only when the program names a vault; each vault is opened
      once.
    - **Commands:** `encrypt` and `decrypt` work in place; `encrypt` refuses a file that is already a
      vault or whose secrets do not read. Every write goes to `<file>.fettle-new` and is renamed over
      the file. The editor is run as `/bin/sh -c '<editor> "$1"'`, so `$EDITOR` may carry arguments
      (`code --wait`), on `<name>.txt`; an editor that fails saves nothing, and text left unchanged
      leaves the file unchanged rather than resealing it. `create` refuses an existing file; an empty
      vault is a vault.
    - **A secret's bytes never enter the graph:** `secret.vault` evaluates to a secret recording its
      vault and name, and the bytes are read where a host needs them. Keys and passphrases live in
      `ByteBlock`s outside the collected heap and are wiped with `sodium_memzero`; plaintext that
      passes through Avin strings cannot be wiped.

    Review with the user.

### Decided during phase 1a

Each of these settles something the sections above leave open, in their direction. Review with the
user.

1. **A line continues the one above only when it is indented further and begins with `.`** (a call
   chain, as `pgDatabase`'s `probe` in 2.4), **or with a binary operator spaced from what follows**
   (decision 215). Inside `(`, `[` and `{` line ends are white space. Review with the user.
2. **Indentation errors:** a tab, a block indented other than two spaces past its opener, and a
   line that lines up with no open block are each an error at the line, and lexing carries on.
   Review with the user.
3. **Duration and size units** are `ms`, `s`, `m`, `h`, `d`, and `B`, `kB`, `MB`, `GB`, `TB`,
   `KiB`, `MiB`, `GiB`, `TiB`, written right after the digits; any other letters there are an
   error. Digits may be grouped with `_` (`1_000`). Review with the user.
4. **String escapes** are `\n \t \r \0 \\ \"` and `\u{…}` (one to six hex digits, not a
   surrogate); a `$` is written `$$` (decision 227), and `\$` is no escape (E0112). A one-line
   string, and an interpolation in it, ends with its line. Review with the user.
5. **`"""…"""` text** drops a line end right after the opening quotes; the closing quotes alone on
   their line set a margin, which is taken off every line, and the line end before them is dropped.
   Review with the user.
6. **`sh"…"`** is one token only when `sh` touches the quote; `sh "…"` is the name `sh` and a
   string. `cmd"…"` (decision 213) is read the same way. Review with the user.
7. **Ordering ties**: resources with no ordering between them keep declaration order, by a stable
   topological sort; declaration order is the tie-break, not an edge, so an `after` against it never
   makes a cycle. A cycle is reported once, starting at its earliest declared resource. Review with
   the user.
8. **Known relationships** use the nearest managed directory above a path, the `owner` and `group`
   fields of files and directories, a user's `group` and `groups`, and a symlink's `target` when a
   `file` or `directory` of that path is declared. Review with the user.
9. **A duplicate declaration that runs as another user (`as`) conflicts**, as a field difference
   does. Review with the user.
10. **The architecture fact's type is `Cpu`** (`Amd64`, `Arm64`), since `Arch` is already a variant
    of `Distro`; `Init` is `Systemd | OpenRc | Launchd | NoInit`, `Os` is `Linux | Darwin | FreeBsd`,
    and `Become` is `Sudo | SudoPassword(secret) | Doas | NoBecome`, so no variant is named `None`
    beside the value `none`. Review with the user.
11. **A computed `string` may stand where a `path` is wanted**; the checker checks literals (absolute)
    and evaluation checks computed values, normalising `//`, `.` and `..`. The other way, a `path`
    widens to a `string` wherever a string is wanted (decision 267). Review with the user.
12. **A trigger orders its action, not its target** (decision 233): the action runs after its
    sources, the target's state applies where the order puts it. `on` names references only, and a
    name bound nowhere in its role (233's scope) is an unknown name, so a trigger on an undeclared
    resource is refused at `fettle check`. Review with the user.
13. **Diagnostic codes**: `E01xx` lexical and syntax (`E0150` a syntax error, `E0151` a `module`
    line naming another directory's module, `E0152` a name written with `-`, `E0153`–`E0155` a
    template's block structure, decision 145, `E0156` a host declared outside a group, decision
    197, `E0115` a block comment never closed and `E0116` a `*/` outside one, decision 199, `E0117` a template comment never closed, decision 209, `E0118` a `$` that begins no interpolation, decision 227), `E02xx` checker (`W02xx` warnings), `E03xx`
    evaluation, `E04xx` the graph. Review with the user.
14. **The parser reads tokens by predicate** (avin-lang/parsing's `token(what, p)` and `tokenMatch`),
    not by `==` (decided 2026-11-19). A `Span` keeps its real equality: the graph's duplicate check,
    the diagnostics and the tests compare spans, and an equality under which all spans are equal
    would make two declarations at different places look like one. Review with the user.
15. **A file's module is its directory's**: the directory's path relative to the project with `.`
    for `/`, the root's being the root module. A file may omit its `module` line; one naming another
    module is an error (`E0151`). Review with the user.
16. **`val g = r(…)` where `r` is a role binds the role's group** (a role call); with a function it
    binds a value. The parser cannot tell the two apart, so the project resolves it once every file
    is parsed. Review with the user.
17. **Templates** are `*.tmpl` files. The first line is `@params(name: Type, …)`; the rest is text in
    which `$name` and `${expr}` are interpolations and `$$` writes `$` (decision 227), and nothing
    else is an escape, so a
    configuration file's backslashes stay as written. A template's module is its directory's.
    `render("name.tmpl", arg = …)` reads the template relative to the file that renders it, checks
    its arguments against the parameters as a call's, and checks the template's interpolations
    against its parameters, so `site.prot` is an error at the template's line. Its `@for`/`@if`
    block lines are decisions 142–146. Review with the user.
18. **A trailing comma** is allowed before the closing bracket of a list, a map, a call's arguments,
    a parameter list, a `with` and an import's names. Review with the user.
19. **`;` separates the arms of a one-line `match e { p -> x; q -> y }`**, the form the formatter
    writes for a `match` inside another expression; a `match` standing as a value is written with
    its arms on the lines under it. Review with the user.
20. **The formatter's layout** (width, trailing commas and operator chains revised by decision 215):
    two spaces a level and lines of at most 80 characters. A longer line breaks at its outermost
    call, list or map, one item a line; every item ends with a comma, and the closing bracket
    stands on its own line, as
    examples 2.2 and 2.5 write them. One blank line stands between top-level declarations, except
    that a one-line declaration directly under one of its sort (`apply` under `apply`, `val` under
    `val`) stays with it; inside a block, one blank line stands where the source had any. Comments
    are kept, on their own lines at the level of what follows, or at the end of the line they ended.
    A group's settings and hosts keep their order. `else` holding only an `if` is written
    `else if`; `(x) -> e` is written `x -> e`; ranges are spaced like the other operators
    (`1 ..< 4`). Review with the user.
21. **A line indented between a block's indentation and the one outside it** is an error (`E0103`)
    and stays in the block it is misaligned in, so its statements are still checked there.
    Review with the user.
22. **A secret interpolated into `sh"…"`** is refused as a secret in a command's argument list
    (`E0209`), since each interpolation of shell text is one word of the arguments. Review with the
    user.
23. **A resource's kind may be the word `group`** (`group "admins"` in a role), which is also the
    inventory's declaration; at the top level `group` declares an inventory group, in a block it is
    the kind. Review with the user.
24. **Example 2.2's `team.fettle` imports `Person`** (`import roles.{Person}`), since `Person` is
    declared in the module `roles`; the examples as the tests hold them (`tests/examples/site`) add
    that line and are otherwise as written here. Review with the user.
25. **The parser reads `kind` declarations (2.4, 2.6; decisions 200–206) and no `test`
    declaration**; a `test` line is a syntax error. Review with the user.
26. **Integration targets run in their own colima profile `fettle`** (docker runtime, addressed as
    `docker --context colima-fettle`, never the `default` context), as three images under
    `tests/integration/images`: `debian12` and `ubuntu2404` (systemd as PID 1, run `--privileged` on
    cgroup v2) and `alpine3` (OpenRC), each with `sshd`, `sudo`, key-only login for `fettle`
    (passwordless sudo) and `fettlepw` (sudo needs the password `fettlepw`). `targets.zsh` brings
    them up on dynamic `127.0.0.1` ports and prints an ssh config; the test keypair is generated
    into a git-ignored `.state/`. Review with the user.
27. **Shell quoting**: a word of ASCII letters, digits and `_ @ % + : , . / -` is written as it is;
    any other word, the empty one included, goes in single quotes with each `'` written `'\''`.
    `=` and `~` are not plain, so a quoted first word is never an assignment or a home directory.
    A NUL is refused: by `render` for a command, and as `E0320` for an `sh"…"` interpolation, each
    of which is quoted as one word as 3.2 says (it had been pasted in unquoted). The quoting of an
    `sh"…"` interpolation follows the shell quoting of the literal text before it (outside quotes,
    inside `'…'`, inside `"…"`, a backslash escaping outside single quotes): outside quotes it is one
    word as above; inside `"…"` the value gets a backslash before each `"`, `\`, `$` and backtick and
    lands verbatim, so `sh"echo \"hello ${name}\""` is right; inside `'…'`, or straight after a
    backslash, no quoting can land it exactly, and the checker refuses it as `E0244`, at the
    interpolation. Command substitutions and comments in the literal text are not tracked. Review
    with the user.
28. **One probe script, many commands**: each command runs in a subshell with standard input from
    `/dev/null` (shell text through `/bin/sh -c`, so a syntax error fails only that command), its
    output and error output go to files in a `mktemp -d` scratch directory, and the script prints a
    header `<marker> <index> <code> <out bytes> <err bytes>` and then exactly those bytes. Output is
    counted, never searched, so nothing a command prints can pass for a header; `<marker> begin` and
    `<marker> end` lines, with a random marker per script, find the start past any banner and catch a
    cut-off run. Review with the user.
29. **The transport** is `run(script, input bytes) -> Ran(ending, stdout bytes, stderr bytes)` and
    `close()`; a script that ran and failed is a `Ran`, and only not reaching the host is an error.
    The script is run by `/bin/sh`, never the login shell, which may not be POSIX. Review with the
    user.
30. **Distributions**: `rocky`, `almalinux` and `centos` are `Rhel` by major version; Alpine's
    version is its release branch (`3.20` from `3.20.3`); Ubuntu keeps `24.04`. A Debian or Ubuntu
    without `VERSION_ID` (testing, unstable) and a Linux without `os-release` are refused with a
    message; any other `ID` is `Other(id)`, and FreeBSD without `os-release` is `Other("freebsd")`.
    Review with the user.
31. **`init` is the init system running**, not the one installed: `/run/systemd/system` for systemd,
    `/run/openrc` for OpenRC, launchd on Darwin, otherwise `NoInit`, so a container started without
    an init is `NoInit`. Fact fixtures are checked against the same variant names. Review with the
    user.
32. **`Facts` and `readFacts` live in the `facts` module**, beside the script and its parser, and the
    evaluator imports them. `fettle facts` without `--local` is refused until the ssh transport
    exists. Review with the user.
33. **A provider** is a trait per kind: `probes` (commands, run in the batch), `delta` (what the
    probe found against what is declared: `InSync`, `Create`, `Modify` with field changes, `Remove`,
    the plan line's text, and the current and declared text where a diff is shown), `steps` (scripts
    with their standard input) and `action`. Verify is the probe and the delta again. The engine
    takes a lookup from kind to provider, so later kinds slot in, and a kind with no provider is a
    resource that cannot be planned, not a failed run. Review with the user.
34. **One round trip plans a host**: the pending record is read as the first command of the batch
    probe. Apply probes a resource again before its turn only once something on the host has changed
    in this run, so an apply with nothing to do costs no more round trips; those probes share round
    trips too (decision 253). Review with the user.
35. **Files**: the probe reads type, mode, owner and group with GNU `stat -c` falling back to BSD
    `stat -f`, and the hash with whichever of `sha256sum`, `shasum -a 256` and `openssl dgst` the
    host has, chosen by the probe itself rather than from facts; a symlink's target travels in
    hexadecimal. A write is `mktemp` beside the target, content on standard input, `chown`, `chmod`,
    `validate`, `mv -f`. A mode not declared keeps the replaced file's, else 0644 (directories 0755);
    an owner not declared keeps the replaced file's when the login is root. A change of only mode or
    owner is made in place. A file with neither `content` nor `source` manages its attributes only
    and is created empty. A file replaces a symlink at its path; a directory or special file there
    is an error. Review with the user.
36. **`validate` names the staged file as `%s`** (anywhere in a word, or in shell text, where it is
    passed as `"$1"`), and one without `%s` cannot be planned, as with Ansible; it takes no standard
    input. Review with the user.
37. **A symlink is set with `ln -sfn`**, which is not atomic but is the portable way to replace a
    link to a directory; it replaces a regular file, refuses a directory. Removal (`present = false`)
    is `rm -f` for a file or symlink and `rmdir` for a directory, so a directory that is not empty
    fails rather than being emptied; `directory.purge` is decisions 166–168. Review with the user.
38. **The plan's lines**: a resource's text starts at column 48 past its mark (two spaces after a
    longer name); a title that is empty or holds a control character is shown quoted. A new file shows
    `N lines` for text under 256 KiB, its size otherwise, `(secret)` for a secret; a changed one a
    line diff with no context lines (as 2.7 prints it), or `content changed (a -> b)` past 256 KiB or
    for binary content, or `content: (secret) changed`. A resource that cannot be planned is an `x`
    line, and makes `plan` exit 1. Review with the user.
39. **Pending actions run where the action stands in the order** (233): right after the last of its
    resource and its trigger's sources, or right after the resource when no trigger names it,
    together with any trigger of this run so the action runs once; the plan shows a pending action
    there though nothing changes. The record is JSON lines of kind, title and action; one whose
    resource the program does not declare stays as it is (247). A change whose steps fail leaves
    its actions pending, since it may have changed part of the file. A failed action fails its
    resource, so its dependents not yet applied are skipped. Review with the user.
40. **Secrets are read when a run needs them**, not at evaluation: a `SecretV` keeps its source
    (`env NAME`, `file PATH`, `command TEXT`, `vault FILE NAME`), or for `literal` and `concat` the
    values it is made of. `secret.command` drops one final line end; `secret.file` expands `~/`
    and reads a relative path relative to the project, as `local(…)` does, wherever fettle is run
    from; `secret.command` runs with the project's directory as its working directory (a package's
    too, the project's being the one that reads it); an inventory's `key` that is a relative path
    is the project's file likewise, an absolute path and `~/` standing as written.
    A vault is opened, and its passphrase asked for, only when a secret from it is actually read,
    so a run that reads none of its secrets never opens it. A step that carries a secret never shows its error output, and no secret's hash is put in a
    probe. Review with the user.
41. **`plan --local` and `apply --local`** apply to this machine the program of the inventory host
    `--host` names, or of the inventory's only host. `apply` away from a terminal without `--yes`
    refuses rather than proceeding; `apply` exits 0 when everything applied and 1 when anything
    failed. Each changed, failed or skipped resource and each action prints a progress line
    `host  changed  kind title` as it ends. Review with the user.
42. **Account tools are chosen by the probe, not by facts**: `useradd` on the `PATH` or in
    `/usr/sbin` or `/sbin` means the shadow utilities (Debian, Ubuntu, the RHEL family, and Alpine
    with `shadow` installed), otherwise busybox's `adduser`/`addgroup`/`deluser`/`delgroup`, as decision
    35 chose the hash tool. busybox has no `usermod` or `groupmod`, so on it a change of a user's
    `uid`, `group`, `shell` or `home`, or of a group's `gid`, cannot be planned and names the
    `shadow` package; groups are joined and left with `addgroup`/`delgroup`. Entries come from
    `getent`, else `awk` over `/etc/passwd` and `/etc/group`; groups from `id -Gn`. Review with the user.
43. **A user's fields**: names are 1–32 ASCII characters, a letter or `_` first, then letters,
    digits, `_ . -`, with an optional final `$`. `groups` is exclusive and compared as a set, the
    primary group left out of both sides. `system` and a group's `system` act only at creation; a
    new user gets a home directory (`useradd -m`) unless it is a system user declaring neither a
    `home` nor keys; one a `gitCheckout` is made at is left empty (259). A changed `home` is `usermod -d` without moving the files. Removal is
    `userdel`/`deluser` and never removes the home directory. Review with the user.
44. **`authorizedKeys`** is exclusive and compared as a set of lines (order, repeats, blank lines and
    a CRLF make no difference); `[]` with no file is in sync. The file is written staged beside
    itself in `~/.ssh` (0700) at 0600, both owned by the user and its primary group; a `~/.ssh`
    that is a symlink is refused, not written through. Review with the user.
45. **`password`** is a crypt(3) hash (`$…`, or a locked `!…`/`*`), refused otherwise, so a plain
    password is never set by mistake. The probe prints the SHA-256 of the hash in `/etc/shadow`,
    never the hash, and the comparison is against the SHA-256 of the declared one; it is set by
    `chpasswd -e` with `name:hash` on standard input, never in an argument. An unreadable
    `/etc/shadow` makes a declared password unplannable. Review with the user.
46. **A command runs when every guard it has says so** (`creates` absent, `removes` present (225),
    `unless` failing, `onlyIf` succeeding); with no guard it runs every time when `always`,
    otherwise only as its `run` action.
    `always` beside a guard changes nothing. A guard is run in the batch probe with no standard
    input and its output ignored; status 126 or 127 (it could not be run) makes the command
    unplannable rather than read as an answer. A command to run is the operation `Run`, marked `!`
    (always) or `>` (guards), counted among the plan's actions, and not probed again after it
    runs: its exit status (and, with `failIfOutputHas`, its output) is its outcome (226). The `run`
    action checks the guards first and exits with the first status `okStatus` lists (0 by default)
    when they say no, so a command its own guards just ran is not run again by a trigger. `run` is
    required (`E0245`, the code for any required field). Review with the user.
47. **`as` runs a command, and its guards, through `su -s /bin/sh <user> -c <line>`**, which needs a
    root login (anything else cannot be planned until `become` exists). Review with the user.
48. **`download`** is titled by its path, with `url` (`https`, `http`, `ftp` or `file`, one line) and
    `sha256` (64 hex digits, any case) required, and `owner`, `group`, `mode` as a file's (mode
    0644 when not declared and nothing is replaced). The probe is the file's plus which of `curl`
    and `wget` the host has; the fetch goes to `mktemp` beside the target, is hashed, and a mismatch
    exits before the move, so the target is untouched. A file that matches needs no fetcher.
    Review with the user.
49. **A field may be named `group`** although `group` is the inventory's word, as a resource's kind
    may (decision 23); `user`'s `group = "staff"` had been a syntax error. Review with the user.
50. **Probes are shared, and resources of a batching kind apply together.** A probe command that
    another resource's probe already runs runs once and both read its output: every `package` of a
    host probes all of the host's packages in one command. Within an apply, a probe is answered from
    the last run of the same commands until a step runs. A provider that batches (`package`,
    `aptRepository`) applies the resources of its kind that stand next to each other in the order,
    with no edge into one from another or from a resource that failed, with one set of steps; each is
    still verified, reported and fires its triggers on its own, and the triggers of all of them are
    recorded as pending before the steps run. Providers see the host's facts and graph, the
    resources changed so far in the run, and marks such as "the index was refreshed" through the
    `Context`. Review with the user.
51. **The package index is refreshed at most once a run**, by the first step that installs or
    upgrades something when the index is older than the smallest `refresh` of those packages (one
    hour by default) or of unknown age: `apt-get update` (age from the newest of
    `/var/lib/apt/periodic/update-success-stamp`, which a hook some images install touches,
    `/var/lib/apt/lists/partial`, which every update touches, and `/var/lib/apt/lists`; the index
    files keep their servers' times, so an update that found nothing new changes no other file),
    `apk update` (the newest `/var/cache/apk/APKINDEX.*`). dnf keeps its
    metadata fresh itself, so it is never refreshed and `refresh` does nothing there. `latest` is the
    candidate in the host's index; a `latest` package that is current in an index older than
    `refresh` plans as a change (`2.8.4; refresh the index (older than 1h) for a newer version`), so
    `latest` keeps looking without the plan inventing a version. An index already refreshed in the
    run is taken as it stands. Review with the user.
52. **Package commands.** apt: `dpkg-query -W -f '${Package}=${db:Status-Status} ${Version}'` and
    `apt-cache policy` (under `LC_ALL=C`) probe; one `DEBIAN_FRONTEND=noninteractive apt-get install
    -y --no-install-recommends -o Dpkg::Options::=--force-confold` installs and upgrades (with
    `--allow-downgrades` when an installed package is pinned to an exact version, `name=version`);
    `apt-get remove` removes (not `purge`: configuration stays, as `config-files` reads as not
    installed). dnf: `rpm -q --qf` and `dnf repoquery` (251) probe; `dnf install -y`
    (`name-version`) and `dnf upgrade -y` for `latest`, `dnf remove -y`; a declared version matches
    the installed one with or without its release. apk: apk's database `/lib/apk/db/installed` and
    `apk version -l '<'` probe (a newer version is keyed by the installed one, so no version
    comparison is done in Fettle); `apk add` (`name=version`, which pins it in `world`), `apk add -u`
    for `latest`, `apk del`. Removals run before installs. Package names are ASCII letters, digits and
    `. + _ -`, not starting with a symbol; versions add `~ :`. The manager comes from the `Distro`
    fact; `provider =` is not read yet. Review with the user.
53. **`aptRepository`'s fields** are `uris`, `suites`, `components`, `architectures` (lists of
    strings), `key` (an `https://`, `http://` or `file:///` URL) and `keySha256` (64 lowercase hex
    digits), and `present`. Its file is `/etc/apt/sources.list.d/<name>.sources` in deb822 form
    (`Types: deb`, then the fields given, then `Signed-By:`); a repository with no `components` names
    each suite as an exact path ending in `/`. The key is fetched on the host with `curl -fsSL`, else
    `wget`, to a temporary file in `/etc/apt/keyrings`, and refused unless its SHA-256 is the pin,
    before anything is written. It is **kept as fetched, not dearmored**: `<name>.asc` when it starts
    with `-----BEGIN PGP PUBLIC KEY BLOCK-----`, `<name>.gpg` otherwise. apt reads an armored key
    named `.asc` in `Signed-By` since 1.4, so Debian 12 (apt 2.6) and Ubuntu 24.04 (apt 2.7) need no
    `gpg`, which minimal images lack; Docker's own instructions for both write `docker.asc` the same
    way. A key already matching its pin is not fetched again. The repositories written in one step
    run `apt-get update` once after; a removed one (`rm -f` of its file and keys) does not refresh.
    Every `package` is ordered after every `aptRepository` (a known relationship, shown as "packages
    and upgrades come after package repositories", 241). Review with the user.
54. **Services.** systemd's probe reads `LoadState`, `is-enabled`, `is-active` and
    `NeedDaemonReload`. `enabled`, `enabled-runtime`, `linked` and `linked-runtime` are enabled.
    `is-enabled` answers `alias` for another name of a unit whether or not the unit is enabled
    (Fedora's `dnf-automatic.timer` is `dnf5-automatic.timer`), so the probe then asks about the
    unit itself, by its `Id`; `enable` and `disable` follow an alias themselves. `static`, `indirect`, `generated` and `transient` units are as declared whichever way
    (systemd decides them); a masked unit declared running or enabled cannot be planned unless it
    is declared `masked = false` (243). A unit not
    installed yet (its package comes in the same run) plans as `start, enable (not installed yet)`.
    Steps are `systemctl enable --now` or `disable --now` when both change, one command each
    otherwise, after `systemctl daemon-reload` when systemd reports the unit changed on disk or a
    unit file changed in this run since the last reload (243); an action reloads first under the
    same rule. On OpenRC, enabled means
    in the `default` runlevel (`rc-update add|del <name> default`), running is `rc-service <name>
    status`, and existence `rc-service --exists`. A host whose `init` is `NoInit` or `Launchd` cannot
    plan a service, and says so. Actions run as named (`systemctl reload`, `rc-service <name>
    reload`), so a reload of a stopped service fails. Review with the user.
55. **A restart does what a reload or a start would**: when one run asks for a restart and a reload
    of one service (from triggers or the pending record), the plan shows one restart with the
    sources of both, the apply runs it once, and it clears both from the pending record. A provider
    says which of its actions subsume which. Review with the user.
56. **`staged` stands for the staged file wherever it lands in `validate`**: the evaluator makes it
    the path `${staged}`, which the `file` provider reads as `%s` (decision 36) as an argument,
    inside a word (`--config=${staged}`) and in shell text, quoted or not. Until now only a literal
    `%s` was read, so example 2.2's `cmd("visudo", "-cf", staged)` could not be planned. Review with
    the user.
57. **A `TransportError` has a kind** (`failure`, defaulting to `Broken`): `Unreachable`,
    `HostKeyRefused`, `LoginRefused`, `BecomeRefused`, `Broken`, so a report can tell "the network is
    wrong" (5.5) from the rest. The trait is unchanged. Review with the user.
58. **The SSH transport runs `exec /bin/sh -c '<script>'`**: `exec` makes the shell the session's own
    process, so a signal that kills the script is reported as one (`KilledBy`), Linux's numbering
    for SSH's signal names. The script travels as one argument, so a single script is bounded by the
    host's argument length (128 KiB on Linux); files go over standard input. A script reads its input
    before printing more than the channel window (2 MiB). Review with the user.
59. **Host keys**: strict by default; `hostKey` pins and reads no file; `--accept-new` and the SSH
    configuration's `StrictHostKeyChecking accept-new` record a new key and never take a changed
    one. `fettle trust` records a key by connecting again with accept-new into a scratch file and
    copying that line only when its fingerprint is the one shown, so a key that changed in between is
    never recorded; a changed key is refused, its old line to be removed with `ssh-keygen -R`. Review
    with the user.
60. **Logging in**: agent, then the inventory's `key` (a relative path is the project's file, as
    for `secret.file`, decision 40), then the configuration's identity files (or
    ssh's defaults), a key under a passphrase retried with `FETTLE_SSH_PASSPHRASE` or one typed at the
    terminal, then `password`. A named key that is missing is the error reported. Through a
    `ProxyJump` the session is made by `SshConfig.connect` over a generated configuration (the
    target's block, then the user's configuration for every other host), whose login is the agent and
    key files without a passphrase. Review with the user.
61. **`become` wraps the script**: `sudo -n` / `sudo -k -S -p ''` / `doas -n`, `-u <user> -- /bin/sh -c`
    an inner script that prints a random marker line on standard error and then `exec`s the script,
    passed as `$1`. No marker means the script never ran: that is a `BecomeRefused` error naming why
    (password wanted, password refused, terminal wanted, not permitted, not installed), never a
    `Ran`. `-k` makes sudo read the password every time, so the password line can never reach the
    script. `SudoPassword` checks the password once, alone, before the first script, so a wrong one
    never has the script's input read as further attempts. Review with the user.
62. **`requiretty`**: once sudo says it wants a terminal, every later run of that `BecomeTransport`
    goes through a pseudo-terminal for sudo alone, the script's input, output and error output through
    files in a private `mktemp -d` directory made and removed by plain runs, the password over the
    terminal (echo off), never a file. Over SSH it needs avin-lang/ssh 0.0.2, whose `Exec.wait`
    waits for the server's close before sending its own: on a terminal, output ends before the
    command exits, and an earlier close would hang it up. Review with the user.
63. **`fettle facts <host>`** takes an inventory host (from `--dir`, the current directory by
    default) when the inventory holds one by that name, else `[user@]host[:port]`, `host` possibly an
    SSH configuration alias. Facts are gathered as the login user. A host with no `become` runs as
    the login user (10, decision 14). A connection's secrets are read by the engine's `reveal` (40),
    one final line end dropped; `facts` and `trust` take no vault options yet, so a `secret.vault`
    password is refused there. Review with the user.
64. **libssh2 is linked statically** (`c-linking { static = ["sodium", "ssh/libssh2"] }`, one block,
    since a second `c-linking` replaces the first's list), with OpenSSL's `libssl`/`libcrypto`
    archives; `libz` and the system's libraries stay dynamic. Review with the user.
65. **Integration tests skip, not fail, without targets**; `tests/integration/run.zsh` brings the
    targets up and runs only them with `FETTLE_INTEGRATION=required`, under which a skip fails. Tests
    that need special users or tools (requiretty users, doas) set them up themselves on the target.
    Review with the user.
66. **`fettle plan <targets>` and `fettle apply <targets>`** take the targets of 6.1 as their words
    (67), and the project's directory from `--dir` (the current directory by default);
    `--ssh-config`, `--known-hosts` and `--accept-new` are those of `facts` and apply to every host
    of the run. A host is a host of the inventory by name, never an address: the program is
    evaluated for a host the inventory declares. With `--local` the word stays the directory and
    `--host` says which host this machine is (41); `--host` without `--local`, and the SSH options
    with it, are usage errors. Review with the user.
67. **A run's hosts are a target selection** (6.1): one or more words, each a comma list of hosts
    and groups by name (`all` is every host), where a name written `!name`, or after a `:` as
    `web:!web2`, is an exclusion (92). The hosts run one after another in the inventory's order, each
    once (93). A bare `plan` or `apply` is a usage error asking for hosts or groups or `--local`,
    never every host; `all` says every host. Review with the user.
68. **A remote run's scripts all go through the host's `become`**, the facts script among them, so
    the `user` and `root` facts describe the user the resources are applied as, and the pending record
    is root's (`/var/lib/fettle/pending`) under `Sudo`, `SudoPassword` and `Doas` and the login
    user's under `NoBecome`. `fettle facts <host>` still gathers as the login user (63). sudo is
    given a terminal when it asks for one (62). Review with the user.
69. **A host is checked before its facts are asked for**: once connected, an empty script is run
    through `become`, so a refusal is reported as the host's, in one line by its kind under its
    heading, and nothing else runs on that host (95): `unreachable`, `its host key is not trusted`,
    `the login was refused`, `its scripts cannot run as root`, `the connection failed`, each
    followed by the transport's reason. The project is checked before any connection is made, and a
    connection's `secret.vault` secrets are read through the run's vault options. Review with the
    user.
70. **A project's directory is read however it is written**: absolute, relative, `.`, `..`, with a
    trailing slash, through a symbolic link, and the current directory where none is given, for
    `check`, `graph`, `plan`, `apply`, `fmt` and `--dir`. A directory that holds no `.fettle` file is
    an error that names it (the current directory by its absolute path), exit status 1, for every
    command that reads a project; `facts` and `trust` without `--dir` still reach a host named ad
    hoc from a directory that is no project. A project that declares no host still checks (its line
    says `0 hosts`); `plan` and `apply` refuse it, naming the directory. Review with the user.
71. **`fettle --help`, `-h` and `fettle help` print every command's forms on standard output and exit
    0; `fettle <command> --help` (or `-h`, anywhere among its arguments) and `fettle help <command>`
    print that command's forms and a few lines on what it does; `fettle --version` prints `fettle
    <version>`**, the version a constant a test holds equal to the package manifest's. A bare
    `fettle` prints the forms on standard error and exits 2. Review with the user.
72. **A usage error is two lines on standard error**, `fettle: <the mistake>` and `` run `fettle
    <command> --help` for its usage `` (`` run `fettle --help` for the commands `` for a command there
    is none of), exit status 2. `check`, `fmt` and `graph` refuse an option they do not know and a
    second directory rather than reading them as a directory or a file. Review with the user.
73. **A clean `fettle check` ends with one line on standard output**: `checked <dir as given>: <n>
    files, <n> templates, <n> hosts`, the templates left out where there are none, the hosts those
    the inventory declares. Diagnostics, warnings among them, stay on standard error; with an error
    there is no line and the exit status is 1. Review with the user.
74. **`fettle fmt` takes directories as well as files**: a directory stands for every `.fettle` file
    under it (names starting with `.` skipped, as a project's are), each named by the directory as
    given and its path under it; a directory that holds none is an error, the other arguments still
    formatted. `--check` likewise. Review with the user.
75. **A module's top-level names are one namespace**: its types, functions, roles, values, groups
    and the hosts of its groups, with the names each file imports. A name stands for one thing, so a
    second declaration of it as any kind is an error (`E0230`) where the second is written, naming
    what the first is and its line: ``` `web` is already an imported role (line 1) ```. An import
    and a declaration of one file are reported at the declaration; an import of a name another
    file of the module declares, and a second import of a name, at the import. A host named in
    several groups is one host, not a second declaration. The clash is the only diagnostic: each
    use of the name still finds whichever of the two is the kind of thing it asks for, and the
    import counts as used. Variants are not yet part of this namespace. Review with the user.
76. **Nothing shadows**: a parameter, a `val`, a pattern's binding, a lambda's parameter or an
    `apply`'s alias named as a binding around it, or as a top-level name its file sees, is an error
    (`E0246`) where it is bound, naming the other and its line. Bindings of blocks side by side
    share no scope and may repeat a name. Review with the user.
77. **A name written with `-`** where a line names something (`host`, `group`, `role`, `data`,
    `val`, `apply`, `connect`) is one error (`E0152`) spanning the whole name, saying a name is
    letters, digits and `_` and offering the name with `_`; a file that writes it several times is
    told once. The grammar is unchanged: the name is read as one only so that the rest of the file
    is read as it stands. A host line that does not parse is likewise reported once and skipped,
    and the group's other lines are still read. Whether a host's name may hold `-` is open.
    Review with the user.
78. **A suggestion is never the name asked for**: "did you mean" offers only a different name.
    Review with the user.
79. **`lineInFile` as built: `line` (required), `validate`, `present`; no `match` yet.** The title is
    the path, as 4.2 has it. The file is as declared when any of its lines is `line`, compared whole
    and as bytes (never as a pattern, never as a number); otherwise the line is added at the end.
    `present = false` removes every line that is `line`. Lines already there, repeats among them,
    are left where they are. `match` is not built, for two reasons that are the user's to settle:
    `match` is a reserved word, so `match = "…"` in a resource's body is a syntax error (`E0150`),
    and 4.2 does not say which regular expressions it is written in or what happens to a second
    matching line. The user settled both on 2026-12-12: the field is `replaces` (130–132). Review
    with the user.
80. **`lineInFile` has `validate`**, which 4.2's row does not list: it is what makes editing
    `sshd_config` or `sudoers` safe, and it is `file`'s (36), `staged` and `%s` naming the staged
    file. Review with the user.
81. **The host compares the lines**: one POSIX `awk` program, run under `LC_ALL=C`, both reports the
    changes (the probe) and writes the changed file (the step), so a file of any size is never sent
    and a plan cannot differ from its apply. The line travels as one quoted word of `awk`'s
    environment (`ENVIRON`, which no `awk` rewrites, unlike `-v`), so it is at most 64 KiB; a longer
    one, one holding a line break, or one ending in a carriage return cannot be planned. No `sed`.
    The plan shows the hunks of a unified diff with the file's real line numbers, which the provider
    writes from the probe's records (`Delta.hunks`), since the content never leaves the host. Review
    with the user.
82. **Line ends**: a carriage return at a line's end is set aside when comparing, so a CRLF file is
    matched, and the line added ends as the file's last line does. A last line with no end is a
    line, and a file that is rewritten ends with a line end. An unchanged file is never rewritten.
    Review with the user.
83. **A `lineInFile` never creates or removes its file.** The changed file is staged beside it
    (`mktemp`), given the file's owner and group (when root) and mode (`stat`), validated and moved
    into place. A file that is not there plans as `1 line added (no such file yet)`, as a service
    whose package comes in the same run does (54), and fails at apply if it is still missing;
    `present = false` with no file is as declared. A symlink at the path is not edited through (as
    44) and cannot be planned; a directory or special file is an error. Superseded in part by 148:
    a missing file plans as `no such file yet` only when something before the line may make it.
    Review with the user.
84. **One `lineInFile` a path, and no line of a path declared whole.** Identity is kind plus title
    (4.5), so two different lines for one path are one resource declared twice (`E0218` in a role,
    `E0401` across roles). A `lineInFile` whose path a `file` with `content`, `source` or
    `present = false`, a `download`, a `symlink` or a `directory` also declares is an error
    (`E0403`), whichever is declared first. A `file` that declares only attributes may share the
    path, and the line is ordered after it, and after its nearest managed directory. Superseded in
    part by 133: identity is now path plus line, so one path holds several lines. Review with the
    user.
85. **`cron`'s fields** are those of 4.2, `schedule`, `user` (`root` when unset) and `command`, and
    `present` (4.6). `command` is a `Command` like every other command of the language: the text of
    an `sh"…"`, or a `cmd(…)` written as its quoted words; it is one line and takes no standard
    input. The job is the file `/etc/cron.d/<name>`, mode 0644, written to a temporary file beside it
    and moved into place: a comment saying fettle manages it and one line, `<schedule> <user>
    <command>`. The whole file is fettle's, so anything else in it is overwritten; no other file of
    the directory is read or written. A job declared `present = false` needs no `schedule` and no
    `command`, so the schema requires neither and the checker asks for both (`E0245`) only where
    `present` is not set. Review with the user.
86. **A cron job's name** is letters, digits, `_` and `-`, not starting with `-`: Debian's cron
    passes over a file of `/etc/cron.d` whose name holds anything else (a `.` among them), so a job
    named otherwise would be written and never run. A name written out is checked by `fettle check`
    (`E0254`), a computed one when the host is planned. Review with the user.
87. **A schedule** is five fields (minute 0–59, hour 0–23, day of the month 1–31, month 1–12 or
    `jan`–`dec`, weekday 0–7 or `sun`–`sat`), each a list between commas of `*`, a value or a range
    `a-b` (not backwards), with a step `/n` after `*` or a range only; or one of `@reboot`,
    `@yearly`, `@annually`, `@monthly`, `@weekly`, `@daily`, `@midnight`, `@hourly`. That is what
    Vixie cron, cronie and BusyBox crond all read, so a schedule one of them takes and another does
    not is refused. A schedule written out is checked by `fettle check` (`E0255`), a computed one
    when the host is planned; it is written with one space between its fields. Review with the user.
88. **A `%` in a cron job's command is the character itself.** Vixie cron and cronie read a bare `%`
    as a line end, so in a job file it is written `\%`; BusyBox crond does not, so in a crontab it is
    written bare. A program therefore never writes `\%` itself. Review with the user.
89. **BusyBox crond, which 4.2 does not speak of, reads no `/etc/cron.d`** (Alpine as installed), so
    there a job is two lines of its user's crontab: the comment `# fettle: cron <name>` and under it
    `<schedule> <command>`. They are changed where they stand, added at the end when new, and every
    other line is kept in its order; a job whose `user` changes is taken out of the crontab it was
    in. The crontab is read from `/var/spool/cron/crontabs` and written with `crontab -u <user> -`.
    Which of the two a host has is the probe's to say, not the facts': crontabs where `crond`
    resolves to `busybox`, job files otherwise (Alpine with cronie installed among them), as account
    tools are chosen (42). A BusyBox host with no `crontab` command cannot be planned, and says so.
    The other choice was to refuse `cron` on such a host until cronie is installed. Review with the
    user.
90. **What a cron job needs of the host is said, not provided.** A host with no `crond` or `cron`
    plans the job with `(cron is not installed yet)`, since the package may install in the same run,
    and applying it without one fails saying to install it; the same for a `user` the host does not
    have (`(no user … yet)`). fettle neither installs nor starts the daemon: that is a `package` and
    a `service` of the program. A cron job is ordered after the `user` resource its `user` names
    (4.4's known relationships), and after nothing else. Review with the user.
91. **A job's environment** (`PATH`, `MAILTO`) is the field `environment`, decided by the user:
    see 140 and 141.
92. **A target selection's form**: a word is names separated by commas; a name written `!name` is an
    exclusion, as its own word, in a list (`web,!web2`) or after a `:` (`web:!web2`). Every exclusion
    applies after every inclusion, wherever it is written (`!web1 web` is `web` without `web1`). A
    `:` followed by anything but an exclusion is refused, saying a list is written with commas: 6.1
    shows only `,` and `:!`, so Ansible's `:` as a union and `:&` as an intersection are not taken.
    An empty name (`web,`, `,web`, `web,,db`, `web:`, `!`) is refused. A name that is both a host and
    a group means the host. Review with the user.
93. **A selection's hosts are taken in the inventory's order**, a host where it is first declared,
    each host once however many words or groups name it; a group's own order and the order of the
    words do not matter, so the same selection always runs the same hosts in the same order. Review
    with the user.
94. **A selection the inventory cannot satisfy is a usage error (exit status 2)** that names the
    word: a host or group the inventory lacks (with 70's `--dir` hint for a name that is a directory
    here), a selection of exclusions only, groups that hold no host, or the exclusion that leaves no
    host. It is found once the project is checked and before any host is reached. Its form (92) is
    refused while the arguments are read. An inventory with no host stays 70's error (exit status 1).
    Review with the user.
95. **A host that cannot be used is its own outcome, and the others still run.** `unreachable`
    counts a host not connected, its key not trusted, its login refused or its session broken (5.5);
    `not planned` counts a host whose scripts cannot run as root, whose facts cannot be gathered, for
    which the program has errors, or whose plan cannot be made. Either is printed under the host's
    name, in its place among the plans, with why in one line (69's words), counted in the summary,
    and makes the exit status 1. What concerns the whole run is still refused before any host is
    reached: the project's errors, a missing SSH configuration file, and a connection's
    `secret.vault` secret that cannot be read for one of the selected hosts. Review with the user.
96. **A run's summary covers every host**: `Plan: 3 hosts; … 1 host unreachable. 1 host not
    planned.`, the last two only when nonzero; apply's line per host says `unreachable` or `not
    applied` in place of the counts, and its summary names every host and ends `… n unreachable.`,
    then `k hosts not applied.` when there are any. Review with the user.
97. **`apply` asks once for the whole run**, after every host's plan is printed. A host whose plan
    holds a resource that cannot be planned is not applied (`not applied`), nor is one with no plan;
    the other hosts are applied, several at once (112), each started in the selection's order. When
    no host that may be applied has work, nothing is asked: the run ends with exit status 1 if any
    host had trouble, else `Nothing to apply.` and 0. Review with the user.
98. **Each reached host keeps its one session from its plan to the end of the run** (5.7), on the
    host's own thread (112): every host is planned, then every host is applied, up to `--parallel` of
    them at work at once, the applying in `rollout` batches where the inventory asks for them (117,
    120). Review with the user.
99. **`plan`'s exit status is 1 when any host was not reached or not planned, or a resource cannot be
    planned**, even when other hosts have changes: 5.2's error outranks its 2, so a script never takes
    a partly unreachable run for a complete one. Review with the user.

100. **An `archive`'s title is where the archive is kept on the host, and `into` is required.** 4.2
    gives the title as a path beside a field `into`, so the path is the archive file (as a
    `download`'s) and `into` the directory it is unpacked into. 4.2 marks only `sha256` required;
    `into` is required too (`E0245`), since the only default (the kept archive's directory) would
    spill a tree beside a file nobody asked to unpack there. `url` is checked as a `download`'s
    (`https`, `http`, `ftp`, `file`, one line); `source` is a local file uploaded on the command
    channel's standard input, as a `file`'s `source`. Exactly one of them: neither is `E0245` at
    `fettle check`, both an error when the host is planned. Review with the user.
101. **The kept archive is the record of the unpacking.** It is fetched (or uploaded) into a
    `mktemp` file beside its path, its SHA-256 checked, unpacked, and only then moved to its path, so
    a file at the path with the pinned SHA-256 says this archive was unpacked, and a failure at any
    point leaves the next apply to start over. A `source` whose SHA-256 differs is refused when the
    host is planned, before anything is sent; a fetched file is checked on the host, before anything
    is unpacked. No marker of fettle's own is written but the one a `stripComponents` other than 0
    needs (138): the design names the kept archive and `creates`, and they suffice. The kept archive is mode 0644 when new (a `download`'s default) and
    keeps the owner and mode of a file it replaces. Review with the user.
102. **Without fetching, an archive is unpacked again when its tree is gone**: when `into` is
    missing or holds nothing, or when a declared `creates` path is missing. The probe reads only
    `into`'s first entry and the `creates` path, never the archive's listing (which would read the
    whole archive on every plan). A tree edited inside, or an `into` changed to a directory that
    already holds something, is not seen unless `creates` names a path the archive makes; a
    `creates` the archive does not make fails the apply as not converged. Review with the user.
103. **A new SHA-256 unpacks over what is there; files the old archive left that the new one does
    not hold stay**, as Ansible's `unarchive` leaves them. Removing them would need the old listing
    (gone with the old archive) or an empty `into` (which would take files fettle did not put there).
    A program that wants a clean tree unpacks each version into its own directory (`into =
    "/opt/app-${version}"`) and points a `symlink` at it. Review with the user.
104. **The format is the kept path's suffix**, in any case: `.tar.gz`/`.tgz`, `.tar.xz`/`.txz`,
    `.tar.bz2`/`.tbz2`/`.tbz`, `.tar`, `.zip`; any other is an error when the host is planned. A
    compressed tarball is decompressed by `gzip -dc`, `xzcat` or `bzip2 -dc` into `tar -xf -`, which
    GNU and BusyBox have alike (BusyBox's `xz` is only `unxz`/`xzcat`), with the decompressor's
    status carried out of the pipeline, since POSIX `sh` has no `pipefail`; a zip is `unzip -o -q`.
    `tar` keeps the owners the archive records when it runs as root, as both tars do by default.
    Review with the user.
105. **A missing tool is said, not provided**, as cron's daemon is (90): the plan shows `(xzcat is not
    installed yet)`, since a `package` may install it in the same run, and the apply stops before
    fetching, naming the tool and the package to install (`xz-utils` on Debian and Ubuntu, `xz` on
    Alpine, Fedora and RHEL; `gzip`, `bzip2`, `tar`, `unzip` by their names). A missing fetcher is an
    error when planned, as a `download`'s is. Review with the user.
106. **`into` is made when it is missing, one level** (`mkdir`, its parent must exist, as a `file`
    needs its directory); anything there that is not a directory is an error. An archive is ordered
    after the managed directory its path is in, and after the managed `directory` it unpacks into or
    the nearest managed one above it (4.4's known relationships). Review with the user.
107. **`archive` has no `mode` field**; its `owner`, `group` and `stripComponents` are decisions
    137 and 138 (the user, 2026-12-12). Modes are the archive's (as root) or the login's umask's.
    Review with the user.

108. **The walk that finds a project's files does not go through a symbolic link to a directory.**
    A link to a directory, inside the project or out of it, is not gone into: the walk never leaves
    the project's tree, a link back up it (`ln -s .. loop`) is no loop, and a directory linked beside
    itself gives each file once, under its own name. A link to a file is the file it names, read
    under the link's name, wherever that file is; a link that names nothing is skipped without a
    word. The project's own directory may still be a link (decision 70). `fmt` over a directory
    finds its files the same way. A directory shared between projects is therefore not brought in by
    linking it; whether a link to a directory outside the tree should be followed (with the loop
    guarded) is left for the user. Review with the user.
109. **A directory of the project that cannot be listed is an error, and a hidden name is not looked
    at.** `check`, `graph`, `plan`, `apply` and `fmt` over a directory stop with the file system's
    reason, which names the directory, exit status 1, and `fmt` rewrites nothing: a project is read
    whole or not at all, since a role left out silently would change what a run does. A name that
    starts with `.` (`.git`, an editor's `.draft.fettle`, a hidden link) is passed over, as it was
    before this was written down, so a hidden directory that cannot be read is no error. Review
    with the user.

110. **A fourth integration target, `ubuntu2604`** (`ubuntu:26.04`, systemd 259, OpenSSH 10), stands
    for the Ubuntu servers fettle manages: its `sudo` is sudo-rs, as a 26.04 server installs it, so
    the become transport is tested against both sudos. `systemd-modules-load` is masked in it, which
    cannot load modules in a container and would leave the system `degraded`. The per-target tests
    of facts, become (with and without a password, a wrong one), package, service, files, cron,
    lineInFile and user/group run on it. Review with the user.
111. **sudo-rs's refusals are read beside classic sudo's** (decision 26's become transport): `sudo -n`
    wanting a password says `interactive authentication is required` (needs a password), a wrong
    `-S` password `Authentication failed` (refused the password), and a user with no rule `I'm afraid
    I can't do that` (not permitted). sudo-rs knows no `Defaults requiretty` (it warns about the
    setting and ignores it), so the terminal path is never taken on it. Review with the user.
112. **A run's hosts are planned, and then applied, several at once: `--parallel n`, 32 when left
    out** (5.4, 6.1). Each host has a lightweight thread of its own, which connects, plans, applies
    and closes the host's session: avin-lang/ssh lets a session be used only by the thread that made
    it, and its waits park only that thread. `n` counts hosts at work, not sessions open: a planned
    host keeps its session (98) while it waits for the others and the confirmation, so a limit on
    open sessions would deadlock any run of more than `n` hosts. Hosts start each stage in the
    selection's order as a place frees up, so `--parallel 1` runs them one after another exactly as
    before. Review with the user.
113. **`--parallel` is taken by `plan` as well as `apply`**, though 6.1 lists it for `apply` only:
    planning is where most of a run's time goes (facts and probes), and the two commands take the
    same hosts. Its value is a whole number from 1; anything else, or the option without a value, is
    a usage error (exit status 2). With `--local` it is refused, as the SSH options are: one host
    runs. Review with the user.
114. **Output stays what one host after another prints, byte for byte.** What a host prints (the
    program's diagnostics on standard error while it plans, each resource's line while it is
    applied) goes through the run: the first host still at work in a stage prints as it goes, and a
    later host's text is held until every host before it has ended the stage, then printed whole.
    Hosts are never interleaved, they come in the selection's order whatever finishes first, and
    the plans, the summary and the exit statuses (99) are unchanged. 5.4's live view (one row per
    host at a terminal) is not built. Review with the user.
115. **One confirmation for the whole run, on the main thread, between the stages** (97): every
    host's thread waits after planning; once every plan is in, the plans are printed and the
    question asked, and each host is then told to go on (applied) or to stop (its session closed).
    A host that was not reached or not planned, or has a resource that cannot be planned, is told
    to stop and the others still run (95). Review with the user.
116. **What the hosts share is safe across their threads.** The project's vaults are opened under
    a lock, so the passphrase is asked for once and a vault read once whichever host needs it first;
    an SSH key's passphrase is asked for at the terminal by one host at a time, so prompts never
    share it; a passphrase source and an SSH target's passphrase function are `@sendable`. Review
    with the user.
117. **Where the rest of 5.4 and 5.5 lives.** `rollout` batches and `--max-failures` decide, in the
    loop of `fanOut` (`dev/avinlang/fettle/runner/runner.avin`) that starts the second stage's
    hosts, whether the next host is told to go (`Go`), or that it is not run (`Held`) (120–122);
    `--host-timeout` wraps a host's planning and its applying in `withTimeout` (`hostWork`,
    `cli/run.avin`; 123); a resource's `timeout` wraps the engine's change of the resource and each
    action on it (124); `--stop-on-failure` is the engine's, within one host (125). Review with the
    user.

118. **A FIFO, socket or device named like a project file is an error that names it, and is never
    opened.** The walk of decisions 108–109 reports a regular file (or a link that resolves to one)
    with the `.fettle` or `.tmpl` suffix; any other entry with the suffix — a FIFO left by `mkfifo
    roles/x.fettle`, a socket, a device, or a link to one — stops `check`, `graph`, `plan`, `apply`
    and `fmt` over a directory as an unlistable directory does (109): exit status 1, `fettle: cannot
    read <path>: a FIFO, not a regular file`, and `fmt` rewrites nothing. It is an error and not a
    silent skip because a role that vanishes changes what a run does; it is checked before opening
    because opening a FIFO nobody writes to waits for ever. A directory named like a file
    (`x.fettle/`) is a directory: the suffix picks files, so it is gone into like any other, and its
    files are found; a link to one is a link to a directory and is not gone into (108). A link that
    names nothing is still skipped (108). A project file that may not be read is the file system's
    error naming it (`cannot read <path>: permission denied`). `fmt` given a file by name refuses a
    FIFO the same way. Review with the user.
119. **Every local file fettle reads by a path it is given is a regular file.** What `local(...)`
    reads, a `file`'s and an `archive`'s `source`, a `secret.file`, a vault (in a project and under
    `fettle vault`), the vault passphrase file, `graph --facts`, and the known-hosts file `trust`
    appends to are looked at before they are opened: a directory is `cannot read <path>: is a
    directory`, a FIFO, socket or device `cannot read <path>: a FIFO, not a regular file` (naming
    which), each at the point that read already reported its errors — `local` and `secret.vault` at
    check time (E0211/E0250 now say `which is a FIFO, not a regular file` or `which is a directory`
    where they said only `does not exist`), a source when its resource is planned, a secret or a vault
    when it is opened. The passphrase file loses process substitution (`<(pass show x)` is a pipe);
    `--vault-password-command` covers that use without a pipe that can block. `/dev/null` is a
    device and is refused too. Files fettle makes itself (its scratch files, the file `vault edit`
    hands the editor) and the ssh configuration the ssh package reads are outside this rule. Review
    with the user.

120. **A run's rollout is the strictest its hosts ask for.** `rollout` is a connection setting (a
    `connect`, a group or a host may set it, a later one over an earlier, as `become`), so the hosts
    of one run may ask for different ones; 5.4 says only that "a group's" rollout batches its hosts.
    The run takes the smallest batch size any selected host's `Batches` names and the smallest
    `maxFailures` any of them, or `--max-failures`, names; `AllAtOnce` (the default) asks for
    neither. So `apply all` over the design's example (web batched by 1, db not) applies db1 in a
    batch of one too: a rollout never runs more hosts at once, or tolerates more failures, than one
    of its hosts asked for. A `Batches` size below 1 or a `maxFailures` below 0 stops the run before
    any host is reached, naming the host (`host `web1`: a rollout's batches hold at least 1 host, not
    0`). Planning is not batched: every host is planned, up to `--parallel` at once, as before.
    Review with the user.
121. **Batches are cut from the run's hosts in inventory order, after exclusions, before planning.**
    The selected hosts (decision 114's order) are taken `size` at a time; a host that will not be
    applied (not reached, not planned, a resource that cannot be planned) keeps its place in its
    batch, so which hosts share a batch depends on the inventory and the selection alone, never on
    what a run met, and no batch ever holds more hosts to apply than `size`. Inside a batch,
    `--parallel` still bounds how many hosts work at once. A batch ends when every host of it that
    was started has ended. No percentage form exists: `Batches` takes a count of hosts, as 2.1's
    example and the built-in type say. Review with the user.
122. **"Past `maxFailures`" means more failed hosts than it, and every kind of trouble counts.** No
    host is started once the failed hosts outnumber the limit, `maxFailures = 0` stopping at the
    first; this is checked before each host is started, so a failure stops the rest of its own batch
    too where `--parallel` held them back, and hosts already at work finish. A failed host is one
    not reached, not planned, with a resource that cannot be planned (counted from the start of
    applying, as Ansible counts an unreachable host), one where a resource failed or timed out, and
    one that timed out (123). A host not started is `not run` in its line of the ending, and the
    summary adds ` n hosts not run.` when there are any; the session it opened to plan is closed, and
    the exit status is 1. `--max-failures n` takes a whole number from 0 (anything else is a usage
    error, exit status 2), only on `apply`, and is refused with `--local` (one host). Review with
    the user.
123. **`--host-timeout` bounds a host's planning and, separately, its applying.** The time between
    the two is the person reading the plan, so one budget across both would time out a host while
    the question waits. Reaching and planning a host (connection, facts, probe) is one span; applying
    it is another; each may take at most the value, which is a whole number above 0 and a unit of
    the language's durations (`ms`, `s`, `m`, `h`, `d`: `--host-timeout 30s`), on `plan` and `apply`,
    with `--local` too; anything else is a usage error. A host past it is cancelled where it is
    (`withTimeout`), its session closed, and is its own outcome, `timed out`: under its name in the
    plan (`it did not finish planning in 30s`), in its line of apply's ending, and counted in either
    summary (` n hosts timed out.`) only when there are any. After the summary, where a failed
    resource is explained, the ending says why: for a host cut off while applying, the limit and what
    it was at work on, `timed out: web1: it ran longer than --host-timeout, 8s, while applying reboot
    if needed (site.fettle:4:3), waiting for the host to come back` (the last part only in a reboot's
    wait). An action is named after its resource (`service nginx: restart`), and resources changed
    together by the first and how many others (`package curl and 3 others`). What a host timed out
    while applying had changed is in its progress lines, not in the summary's counts.
124. **A resource's `timeout` is a field every kind has**, a `duration`, `10m` by default (5.4). It
    bounds the change of the resource (its steps and the probe that verifies it) and each action on
    it; resources of a batching kind changed together share the longest of their timeouts. One
    that runs longer fails, its line and its failure saying `timed out` (`it ran longer than its
    timeout, 10m`, with the command at work) and counted among the host's failures. As the session
    it was cut off in cannot be trusted with another command (the ssh package marks it unusable),
    every resource after it on that host is skipped, naming it, whatever `--stop-on-failure` says. A
    `timeout` of `0s` times out at once. Planning (the batch probe) is bounded by `--host-timeout`
    only. Review with the user.
125. **`--stop-on-failure` is the host's, as 5.5 says, not the run's.** 5.5 places it within a host:
    the host's first failed resource or action skips every resource after it (each `skipped`, naming
    the failed one), while other hosts go on; it starts or holds back no host. It is taken by
    `apply` only, with `--local` too. Review with the user.
126. **Without the new options a run's output is what it was, byte for byte.** A host's line in
    apply's ending reads `unreachable`, `not applied`, `timed out` or `not run`; the summary lines
    gain ` n hosts timed out.` and ` n hosts not run.` after the existing counts, each only when it is
    not zero. A resource's progress word `timed out` is longer than the column of eight the others
    fill, so one space follows it. Review with the user.
127. **The reported host outcomes are one type** (`Trouble` in `report/plan.avin`: `Unreached`,
    `NotPlanned`, `TimedOut`, `NotRun`) in place of a flag for "unreachable", so a summary counts each
    kind and the exit status treats each as trouble (exit status 1). Review with the user.
130. **`lineInFile`'s `replaces`** (the user's decision of 2026-12-12; `match` is a reserved word): an
    optional `string`, a pattern for the lines `line` takes the place of. With it, a line counts when
    it matches the pattern or is `line` (compared as 79 and 82 compare). Present: the first line
    that counts becomes `line` (keeping its carriage return, as 82), every later one is removed, and
    with none `line` is added at the end; `line` there once and nothing else matching is no change.
    `present = false`: every line that counts is removed. Lines that are `line` count even when
    they do not match the pattern, so `line` repeated, or `line` after a matching line, ends as one
    `line` where the first of them was. Without `replaces` nothing changes from 79. The plan says
    `1 line replaced, 2 lines removed`, and its hunks show the replaced lines removed and `line` put
    in their place. Review with the user.
131. **The pattern's dialect is the host's `awk`'s POSIX extended regular expressions, matched
    against the whole line**: fettle writes it as `^(…)$` and hands it to `awk` in its environment,
    as it does `line` (81), so nothing in it is rewritten by the shell or by `awk`'s string escapes.
    No capture group is put back into `line`. fettle has no engine of that dialect (`avin.regex` is
    not it, so it is not used), so `check` (`E0256`, for a pattern written out) and the plan (for a
    computed one) refuse only what can be seen without one: an empty pattern (it would match only
    empty lines), a line break, more than 64 KiB, a `(` never closed or a `)` closing none (either
    would move the wrapping's own parentheses: mawk reads `a)b` as `^(a)b)$`, BusyBox reads `a(b`),
    a bracket expression never closed (`[`, `[[:alpha:]`; `]` first or after `^` is a member, `\`
    inside one is itself), and a lone `\` at the end. Not checked locally: repetitions with nothing
    before them, intervals (`a{` is literal to mawk), class names, back-references. The probe
    compiles the pattern with the host's `awk` before it reads the file, and a pattern that `awk`
    refuses cannot be planned, the error naming the resource and quoting `awk`'s first line. Review
    with the user.
132. **The probe's record for a replaced line is `~<number>:<text>`**, beside 81's `-` and `+`. One
    `awk` program still both reports and writes, so a plan cannot differ from its apply. Review with
    the user.
133. **A `lineInFile` is its path plus its line** (supersedes 84's identity): `ResourceId` carries a
    key, empty for every other kind, so a path takes several lines; the same path and line twice
    with different fields is `E0218` in a role (lines compared as written) or `E0401` across roles.
    A line's name in messages, `plan` and `graph`'s edges is `lineInFile <path> "<line>"`, the line
    quoted as strings are and cut to 39 characters and `…` past 40 (`graph`'s numbered list shows
    the whole `line` under it as a field). The lines of one path apply in the order declared: each
    is ordered after the one declared before it (`both edit that file, in the order declared`), and
    each one's probe pipes the file through the writing `awk` of those before it, so its plan, its
    line numbers and its hunks are the file as they leave it. The pending record (4.6) is unchanged:
    a `lineInFile` has no actions. `E0403` keeps its paths and adds an `archive`'s kept file; the
    paths an archive unpacks inside its `into` are not known before it is fetched, so a line of one
    of those is not detected. Review with the user.
134. **Two lines of a path that would undo each other are detected only as written** (`E0404`):
    when one's `replaces` holds none of `\.[]()*+?{}|^$` and equals the other's `line`, and that
    other is present, each run would replace or remove the other's line and the other would put it
    back. A pattern with any special character would need an engine of the host's dialect to
    compare, so such a fight (two lines both matching `x = .*`, say) is not detected and converges
    on neither. Review with the user.
135. **Removals run in the reverse of the order that creates them, after everything else** (the
    user's rule, 2026-12-12; 4.4 item 5). A resource is a removal when it declares `present = false`,
    known when the graph is built, so the graph's order is the run order and the plan lists the
    resources in it. Every edge out of a removal is reversed — whatever must exist before X to create
    it is removed after X — whether the edge is a known relationship (a user's groups, a path's
    directory, a cron job's or an owner's user), a reference or an `after`; resources with no edge
    between them are removed in the reverse of the order that would create them, so a unit file
    declared after its package goes first. Creations and changes come first in their own order, then
    the removals: a service stopped (a change) therefore goes before the package it comes from is
    removed, with or without an `after` between them. A trigger is no edge (233): the action of
    `on a -> action` whose source `a` is removed runs right after that removal, wherever the removals
    put it. A resource that fails skips the resources that run after it because of an edge, in the
    run's direction (a user that cannot be removed skips its group's removal). The reversal never
    makes an ordering circular: nothing that is not removed waits for a removal, and the removals wait
    for each other in the reverse of the creating order, which has no cycle. `fettle graph` marks a
    reversed edge (`; removed, so <a> goes after <b>`). The lines of one path (133)
    are no exception, their edge between each line and the next being one like any other: the
    present ones apply in the order declared, then those declared absent in the reverse of it, and
    each one's probe reads the file as the lines before it in that run order leave it. A line's
    `timeout` (124) is one of its fields, never part of its identity. Review with the user.
136. **A removal never needs to run before a creation for a path to change type, so none does.** A
    path declared absent as one kind and present as another (`directory /x` absent, `file /x`
    present) cannot be planned: the plan probes everything before anything runs, finds a directory
    where the file is wanted, and refuses the host (`the path is a directory, not a file`), as it did
    before this ordering. Replacing one kind with another at a path is a change of one resource
    (`~ replace the symlink with a file`, a file replaced by a symlink, an archive replacing a
    symlink), which runs in the creating order. Review with the user.
137. **An `archive`'s `owner` and `group` are given to every entry it unpacks, and to nothing else**
    (the user, 2026-12-12). They are a `file`'s fields: optional strings, either without the other
    (`chown app`, `chgrp apps`), and an archive is ordered after the `user` and the `group` they name
    (4.4). An archive that declares either (or a `stripComponents`, 138) is unpacked into a
    `mktemp -d` directory beside `into`, given them there with `chown -hR` (a symlink is changed,
    never followed), and only then are its entries moved into `into`, or copied with `cp -a` over an
    entry already there, which unpacks over a tree as tar does (103). So an account the host lacks
    fails the apply with `chown`'s own error before `into` is touched (and nothing is kept), what
    `into` holds that is not the archive's keeps its owner (an `into` of `/usr/local` is not taken
    over), and `into` itself is not given them even when fettle makes it, since a later change could
    not tell whether it did (a `directory` declares `into`'s owner). The kept archive is given them last, after
    the tree, which makes it the record: the probe already prints its owner and group, and one that
    differs from the declared is planned `unpack into /opt/app again (owner root -> app)` and applied
    by unpacking the kept archive again, without fetching. The record is chosen over a recursive
    `find ! -user` probe, which reads the whole tree on every plan and, with an `into` shared with
    other files, sees files that are not the archive's; its cost, as 102 says of a tree's content,
    is that an owner changed by hand inside the tree is not seen. An owner no longer declared changes
    nothing, as with a file. Review with the user.
138. **`stripComponents` (an `int`, 0 by default) removes that many leading path components from
    every entry, as `tar --strip-components` does, for every format alike.** GNU tar and BusyBox tar
    (1.36, alpine3) both have `--strip-components`, but `unzip` has nothing like it, and tar's option
    unpacks nothing, without a word, when the archive is shallower. So the archive is unpacked into
    the directory of 137 and the entries at depth `stripComponents + 1` are moved into `into`; the
    shallower ones are dropped, as tar drops them. One that leaves nothing fails the apply with
    `fettle: <path> holds nothing below its first 3 path components (stripComponents = 3)` before
    `into` is made or touched, keeping nothing. A negative literal is `E0257` at `fettle check`, a
    computed one an error when the host is planned. Since neither the kept archive nor the tree shows
    the strip, a marker beside the kept archive, `<path>.unpacked`, holds it: written when it is
    above 0, removed when it goes back to 0, and absent otherwise, so an archive unpacked before the
    field existed plans in sync and the usual archive has no second file. A recorded strip that
    differs is planned `unpack into /opt/app again (stripComponents 1 -> 2)` and unpacked again from
    the kept archive, without fetching, over what is there (103's rule: the old layout's files stay).
    Review with the user.
139. **A message chooses `a` or `an` by the first sound of the name it puts after it**, for kinds and
    types alike: `an` before `a`, `e`, `i` and `o` (`an `archive``, `an `int``, `an `Option``); before
    `u`, `a` when a consonant and then a vowel follow it, which sound "you" (`a `user``, `a `uri``),
    and `an` otherwise (`an `update``); `a` before anything else. Custom kinds get the same choice.
    Review with the user.
140. **`cron` takes `environment: {string: string}`** (decided by the user 2026-12-12, replacing
    91), unset meaning none; it is the first map-typed field of a kind (the schema's `MapT`), written
    with the language's map literal. A name is `[A-Za-z_][A-Za-z0-9_]*` and not `LOGNAME` or `USER`,
    which Vixie cron and cronie set from the job's user after reading the file, so a value given
    there would be written and never seen. A value is one line with no control characters; it does
    not end in a blank, since Debian's cron drops a value's trailing blanks even between quotes (seen
    on debian12: `A='  x  '` reaches the job as `  x`); and it does not hold both `'` and `"`: cron
    reads a value between quotes of one kind and has no escape for that quote. Such values cannot be
    written, so they are refused on every host, as a schedule one cron cannot read is (87). A name given twice is refused. Names and values written out are checked by
    `fettle check` (`E0258`), computed ones when the host is planned. In `/etc/cron.d/<name>` each
    variable is a line `NAME="value"` (`NAME='value'` where the value holds a `"`) between the
    comment and the job's line, in name order so the file is the same whatever order the map was
    written in; always quoted, since cron keeps a quoted value's leading blanks and expands nothing
    in it, and a `%`, `#` or `=` in it is the character itself. The file is the job's alone,
    so `MAILTO`, `SHELL`, `HOME` and `PATH` do what cron documents for this job only. A changed,
    added or removed variable plans `environment`, and the plan's diff shows the variables
    (`NAME=value`, one a line) above the command; the same variables written in another order or
    quoting rewrite the entry. A job file's variables are read back as cron reads them (blanks
    around `=`, a bare value without its trailing blanks). Values cannot be secrets: the job file is
    mode 0644. Review with the user.
141. **On BusyBox crond a job's variables are exported by its own line**: the crontab line is
    `<schedule> export NAME='value' …; <command>` (each value between single quotes, a `'` written
    `'\''`), so they reach everything the command runs, as cron's environment would, and no other
    line of the user's crontab; a job with none is its command alone, as before. The line is read
    back by undoing exactly that form, and a line fettle did not write that way is all command.
    `MAILTO` and `SHELL` are BusyBox crond's own (where it mails output, the shell it runs a line
    with), which a crontab can only set for every line under it, so a job giving either is a plan
    error on such a host, saying why, rather than exporting a variable that does not do what it
    says. The other choices were `env NAME=value sh -c '<command>'`, which quotes the command a
    second time and looks `sh` up in the job's own `PATH`, and dropping the two silently. Review with
    the user.
142. **A template's block lines** are `@for p in xs`, `@if c`, `@else if c`, `@else` and `@end`, each
    alone on its line after any blanks (spaces or tabs). The whole directive line writes nothing —
    its indentation, the directive and its line end — and every other line is written as it stands,
    its own indentation kept and nothing trimmed or re-indented. A directive line is lexed as
    tokens, so a `//` on it is a comment, as on a `.fettle` line. Review with the user.
143. **A block is the expression it stands for**: the parser reads `@for p in xs` and its body `b`
    as the interpolation `${(for p in xs yield "b").mkString()}`, and `@if c`/`@else if d`/`@else`
    as `${if c then "b" else if d then … else "e"}` (an absent `@else` is `""`). The checker and the
    evaluator see only expressions, so `@for` has exactly the binding forms (a tuple over a map's
    entries, a range of ints), the collections, the scoping and the totality of the language's
    `for`, and a condition's or an iterable's type error is the language's own diagnostic at the
    template's line. Review with the user.
144. **Only the five directive words are special after `@`.** A line beginning with `@` and any
    other word, or `@` alone, is text — crontab's `@reboot` and `@daily`, a zone file's `@ IN SOA`,
    `@endpoint` (a directive word followed by a name character is no directive) — so the formats
    templates write commonly need no escape. `@@` at the start of a line (after any blanks) writes
    one `@`, so `@@end` writes `@end`; elsewhere on a line `@@` is two `@`s. The strict alternative,
    every other `@` line an "unknown template directive" error, would have made every crontab and
    zone-file template escape its lines. Review with the user.
145. **The block structure's mistakes** are reported at `fettle check`, at the directive's line:
    `E0153` an `@end` that closes no block; `E0154` a block never closed (at its opening line);
    `E0155` an `@else` or `@else if` out of place (outside an `@if`, in a `@for`, or after the
    `@if`'s `@else`). A directive line that does not parse is a syntax error (`E0150`, "the end of
    the line" where a `.fettle` error says "the end of the file"); its block is still read up to its
    `@end`, so the one mistake is reported once. Review with the user.
146. **A template's line ends**: a CRLF template's directive lines go whole, CR and LF; its text's
    carriage returns are dropped as they always were, so a CRLF template renders as its LF form.
    `fettle fmt` reads only `.fettle` files and never touches a template. Review with the user.
147. **A `#` cannot stand in a BusyBox crontab line.** BusyBox crond reads a `#` anywhere in a line
    as the start of a comment and runs what comes before it (seen on alpine3: `export A='x # y';
    cmd` ran as `export A='x`, a shell syntax error), so a job whose command or one of whose
    variables holds a `#` is a plan error on such a host, saying so, where it was written before and
    ran cut short. A job file has no such limit (Vixie cron and cronie read a comment only where a
    line begins with one). The other choice was to spell a `#` in the line some other way
    (`$(printf '\043')`), which a value could take but a command, being the program's own shell,
    could not without fettle rewriting it. Review with the user.
148. **A `lineInFile` whose file is not on the host cannot be planned** (the user's decision of
    2026-12-12; supersedes 83's `no such file yet` for every missing file): the plan says `there is
    no file `<path>` on the host, and a `lineInFile` does not create one` under the host's heading,
    at the resource, so host, resource and path are all named, and nothing is created. The one
    exception is a file something in the same run may still make: a resource apply runs before the
    line, in the host's order (4.4: every edge, a reference, `after`, the `file` its lines edit,
    and declaration order between resources no edge orders, as decision 220 counts a directory's
    makers), that is a `file` of exactly that path, or a `package`, `command` or `archive`, none
    declared absent, which the plan found still to apply or could not plan. Those are what can make
    a file fettle cannot see in advance: a `file` makes its path; a package, a command and an
    archive make files no declaration names. A `directory`, `user`, `group`, `download` (whose path
    a line cannot share, 84), `symlink`, `service`, `cron` or another `lineInFile` makes no file a
    line can edit, so it defers nothing, and neither does a resource already as declared, which
    will not run. Only the order apply follows counts: `package "ufw"` declared before
    `lineInFile "/etc/default/ufw"` defers it with no `after`, and one declared after it, or put
    after it by an edge, does not, since it applies after the line. A deferred line
    plans as `1 line added (no such file yet)`; at apply it is probed again once the host has
    changed, and a file still missing fails it in the same words (its edit step says them too,
    should the file go between the probe and the step). `present = false` on a missing file stays
    as declared: the state it declares, the line not being in the file, holds, and a removal that
    failed on hosts lacking the file would make cleanup roles unusable across a mixed inventory.
    A directory or special file at the path stays the error it was, in its own words (`the path is
    a directory, not a file`), present or absent. The error is a plan error, and plan errors carry
    no diagnostic code (13 gives codes to the checker, evaluation and graph, which see only the
    program), so none is given. Review with the user.
149. **Several lines of one missing file each cannot be planned**, one error a line rather than one
    a path: each line is its own resource with its own outcome in the plan and the apply, the count
    `N resources cannot be planned` stays a count of resources, and each line is judged by what is
    ordered before it (a line with `after` a package defers itself and, through the order of a
    path's lines, 133, the lines declared after it, but not those before it). Absent lines
    of the path plan as declared, as in 148; at apply they are skipped once a line ordered before
    them has failed, as any resource is. Review with the user.
151. **`fettle run <targets> -- <command> [args…]` is the ad-hoc command** (Ansible's `ansible
    <pattern> -m command -a …`). It shares `apply`'s machinery and copies none of it: the project is
    loaded and checked, the selection read and the hosts reached by the same `prepared` and
    `transportOf`, and the hosts fanned out by the same `fanOut` (5.4) with the same `rolloutOf`.
    Its first stage reaches each host (connect, log in, run an empty script), its second runs the
    command on the hosts reached. Nothing of the program is evaluated, no facts are gathered, and
    nothing is recorded on a host (no pending record): the command is not a resource, and a run has
    no plan to confirm, so it takes no `--yes`. The project must still check, as the inventory is
    part of it and a host's connection may read a vault. `--local` runs it on this machine as
    `plan --local` names the host. Review with the user.
152. **The command runs as the login user; `--become` runs it as root the way each host's `become`
    says** (Ansible's opt-in `-b`). An inventory `become` is how a host becomes root, which `apply`
    always needs; for a command, whether to is the run's choice, and running as the login user by
    default keeps a read-only look (`uptime`, `df`) from asking sudo for anything. A host with no
    `become` runs the command as its login user either way, as it runs `apply`'s scripts. A sudo that
    refuses is caught in the first stage, by the empty script, and the host's line says `its scripts
    cannot run as root: …`; it counts as failed. `--become` with `--local` is a usage error: this
    machine has no `become` setting (`apply --local` runs as fettle's own user too), so the way is
    to run fettle as root. Only the long flag exists, like every fettle flag. Review with the user.
153. **The words after the first `--` are the program and its arguments, each quoted once for the
    host's `/bin/sh`** (`quote`, so `'` becomes `'\''`), joined by spaces: the host runs exactly that
    program with exactly those arguments, nothing expanded, split, globbed or read as an operator, a
    first word with `=` the program and not an assignment. This is Ansible's `command` module; its
    `shell` module is written `-- sh -c '<text>'`, one argument holding the shell text, so no
    second syntax is needed. No `--` (the words would be read as targets), nothing after it, or a
    word holding a NUL (which no argument can carry) is a usage error. A later `--` belongs to the
    command, and fettle's `--help` and `-h` are read only before the first `--` (for every command),
    so `-- grep --help` asks grep. The command's standard input is empty. Review with the user.
154. **A host's part of the output, its outcome, and the run's summary.** Each host's part is printed
    whole and in the inventory's order, byte for byte as `--parallel 1` prints it (114): a line
    `<host>  exited with status N` (or `killed by signal N`, or why it did not run: `unreachable: …`,
    `its scripts cannot run as root: …`, `timed out: …`, `not run: …`); then each line of its standard
    output after `  | `, on standard output; then each line of its standard error after `  ! `, on
    fettle's standard error, so `2>/dev/null` leaves only the output. The two streams are captured
    apart (as every script fettle runs is), so a command's interleaving of them is not kept; a last
    line without a line end is printed with one, and bytes that are not UTF-8 are each U+FFFD, as a
    script's output is read everywhere. A host's part comes out once its command has ended, never
    line by line, so parallel hosts cannot interleave. Then a blank line and `Run: N hosts; S
    succeeded, F failed, U unreachable.`, with ` N hosts timed out.` and ` N hosts not run.` only when
    there are any (126's rule). Failed counts a non-zero exit, a kill, and a host whose sudo refused.
    No elapsed time is printed, unlike `apply`'s ending, so the whole output is the same on every
    run. Exit status 0 when the command exited with status 0 on every host, 1 otherwise (a non-zero
    exit, a host not reached, timed out or not run) or on an error, 2 for a usage error. Review with
    the user.
155. **`--max-failures` and the inventory's `rollout` apply to `run` as to `apply`; `--stop-on-failure`
    does not.** A command run across a fleet (a restart, a cleanup) is exactly where batches and a
    failure limit matter, and they are connection settings of the hosts, not of `apply`. A host
    counts as failed when it was not reached, its sudo refused, it timed out, or its command did not
    exit with status 0; past the limit, the hosts not yet started print `not run: more hosts failed
    than the run allows`. `--stop-on-failure` stops a host at its first failed resource, and a run
    has one command a host, so it is refused as an unknown argument. Review with the user.
156. **`--host-timeout` bounds reaching a host and, apart, running its command** (as 123 bounds
    planning and applying): a host past it is `timed out: it did not finish connecting in 300ms` or
    `… running the command in …`, its transport closed, and the other hosts go on. With no
    `--host-timeout` a command may run as long as it likes; it has no resource `timeout` (124), as it
    is not a resource. Review with the user.
157. **`blockInFile`, Ansible's `blockinfile`: a block of lines between two marker lines** in a file
    whose other lines are not the program's. The title is the path; the fields are `name` (a
    `string`, required), `block` (a `string`, so `render(…)` makes one from a template; never a
    secret, since the plan shows its lines), `comment` (`"#"`), `commentEnd` (empty), `insertAfter`,
    `insertBefore`, `atStart` (`false`), `validate` and `present`. A block is its path plus its
    `name` (as 133 for a line: the `ResourceId`'s key), so a path holds several blocks; the same
    name twice with different fields is `E0218` in a role or `E0401` across roles, and its name in
    messages is `blockInFile <path> "<name>"`. A present block needs `block` (`E0245` unless
    `present` is written; a computed `present = true` without it cannot be planned); an absent one
    does not. `block`'s lines are its text split at line breaks, one at its very end ending the last
    line rather than beginning another: `"a\n"` and `"a"` are one line, `"\n"` one empty line, and
    `""` none, the markers alone (Ansible removes the block for an empty `block`; here only
    `present = false` removes, so an empty `block` is a block of no lines). Review with the user.
158. **A block's markers are `<comment> BEGIN fettle <name>` and `<comment> END fettle <name>`**, each
    followed by a space and `commentEnd` when it is not empty (`<!--` and `-->` for XML, `//` for a
    C-like file). A marker is a whole line, compared as bytes with a carriage return at its end set
    aside, as a `lineInFile`'s line is (82): an indented marker or one with a space after it is
    another line. So `name` and `comment` are not empty, and no part holds a line break or a
    carriage return; `fettle check` refuses one written out (`E0261`) and the plan a computed one.
    A file's markers must pair up: a begin marker, later its end marker, no begin marker between
    them, and no end marker without a begin marker before it; a file where they do not cannot be
    planned, present or absent (`the markers of this block in the file do not pair up: line 3
    begins the block, and no line after it ends it`), and the step refuses it too, should it change
    after the plan, writing nothing. Ansible takes the last begin and the last end marker, which
    can swallow the lines between two half blocks. Changing `name` or `comment` makes another
    block: the old markers are no longer this block's and stay in the file, as Ansible leaves a
    block whose `marker` changed. Review with the user.
159. **A new block is placed by `insertAfter`, `insertBefore` or `atStart`, at most one of them**: after
    the last line matching `insertAfter`, before the last line matching `insertBefore` (Ansible's
    rule, last match for both), at the start of the file with `atStart = true`, and otherwise, or
    when no line matches, at the end. The patterns are `replaces`' (131): POSIX extended regular
    expressions read by the host's `awk`, matched against whole lines, so `.*Port.*` finds a line
    holding `Port`; `fettle check` refuses one written out that it can see is not whole (`E0256`,
    naming the field), and the probe compiles it with the host's `awk` before it reads the file.
    Two placements written out are `E0262`; computed ones (`atStart = top`) cannot be planned when
    more than one is given. `atStart` stands in for Ansible's `insertbefore: BOF`, since no pattern
    can be a word that is not a pattern. A block already in the file is never moved, whatever its
    placement says: only its lines change. Review with the user.
160. **A block is edited as a line is (81), by one `awk` program** that both reports (the probe) and
    writes (the step), the block and markers in its environment. It reads the whole file before it
    decides, since a new block's place is the last matching line, so a file is held in the host's
    memory once. Present: the first block's lines become `block`'s, each written line ending as the
    file's last line does (82); a later block of the same markers is removed whole; with no block,
    the markers and lines go where 159 says. Absent: every block of the markers goes with its
    markers. The probe's records are `=<added> <changed> <removed>`, `-<number>:<text>` and
    `+<after>:<text>` (the line put after the file's line `<after>`, 0 for its start), or `!<what>`
    for markers that do not pair up. The plan says `block added`, `block changed`, `1 repeated block
    removed`, `block removed` or `2 blocks removed`, and its hunks show a changed block's old lines
    removed and the new ones put in their place, all of them, not a line diff of the two. The
    `lineInFile`s and `blockInFile`s of one path apply in the order declared, one chain across both
    kinds (133's edge, `both edit that file, in the order declared`), and each one's probe pipes the
    file through the writing `awk` of those before it. `E0403` refuses a block of a path a `file`
    with content, a `download`, a `symlink`, a `directory` or an archive declares (`edits a block of
    a path that … declares whole`); a `file` declaring only attributes is edited after. `E0404` (134)
    also refuses a `lineInFile` that, as written, would undo a present block of its path on every
    run: one declared absent whose line is a line or a marker of the block, or one whose `replaces`,
    with no special character, is such a line and is not its own line. Not detected: a pattern with a
    special character matching a block's line, and a block whose lines are another block's markers.
    Review with the user.
161. **A block whose file is not on the host cannot be planned**, by 148's and 149's rule word for word
    (`there is no file `<path>` on the host, and a `blockInFile` does not create one`), unless
    something ordered before it may make the file, when it plans as `block added (no such file yet)`;
    absent with no file is as declared. A `blockInFile`, like a `lineInFile`, makes no file, so
    neither defers the other. A symlink at the path is not edited through, and a directory or
    special file is an error, as for a line (83). The changed file is staged beside the file with its
    owner (as root) and mode, checked by `validate` (`staged` or `%s` naming the staged file, as 80),
    and moved into place. Review with the user.
162. **A block's limits**: `block` is at most 64 KiB, as a line is (81), since it travels in `awk`'s
    environment; a line of it ending with a carriage return, or a line that is the block's own begin
    or end marker (it would end or begin the block inside it), cannot be planned. A CRLF file's
    lines are matched without their carriage return and the lines written end in one; a last line
    with no end gets one when the file is rewritten; an unchanged file is never rewritten. Review
    with the user.
163. **A directory tree is copied by a `directory`'s `source`, a local directory, and each of its
    entries becomes a resource of its own when the program is evaluated** (Ansible's `copy` of a
    directory). `source` is a field and not a kind, as `file` already has one: `directory
    "/srv/site" { source = "/home/me/site" }` is the directory, and evaluation adds, right after it
    in declaration order, a `directory` for every subdirectory and a `file` (whose `source` is the
    local file) for every file of the tree, titled by its path on the host. Each plans, applies, is
    identified and is ordered as if written out (a path after its parent `directory`, an owner
    after its `user`), so a tree of a thousand files is a thousand `file`s. What the program writes
    about the tree's directory holds for everything the tree made: `on site -> reload` runs when
    any entry changes, and `after site`, or a field referring to `site`, orders after every entry.
    Templates are not rendered in a tree, whose files go byte for byte: a file to render is declared
    itself, `file "/srv/site/index.html" { content = render(...) }`, and a resource declared itself
    at a path in the tree (a `file`, `directory`, `symlink`, `download` or `archive`, whatever the
    order of the declarations) replaces the tree's entry there; one declared at a directory of the
    tree as anything but a plain `directory` (a `file`, a `symlink`, a `directory` with a `source`
    of its own) also takes what the tree holds below it, so the nearest tree wins and two trees
    never declare one path. A plain `directory` declared at a subdirectory only gives it its own
    attributes. Two `directory`s of one path with different `source`s disagree as any two
    declarations do (E0218 within a role, E0401 across roles). `fettle graph` shows an entry as
    `file "/srv/site/a.css" (from directory "/srv/site")`. A `lineInFile` or `blockInFile` of a
    tree's file is E0403, the file being declared whole. Review with the user.
164. **A tree's `owner` and `group` are given to every entry; `mode` to every subdirectory and
    `fileMode` to every file; a mode left out is the local entry's** (as `cp -p` and `rsync -p`
    copy it, so a script stays executable). The directory itself takes `owner`, `group` and `mode`
    as any `directory` (35: a mode left out keeps the existing one, else 0755). `fileMode` without
    a `source` or `recurse` (252) is E0263 at `fettle check`. The tree's `timeout` is each entry's.
    A local permission bit set beyond 0777 (setuid, setgid, sticky) is copied with the rest. Review with the user.
165. **A tree holds directories and files, and anything else stops it.** A link to a file in the
    tree is the file it names, copied under the link's name with that file's permission bits, as
    the project's walk reads one (108). A link to a directory, a link that names nothing, a FIFO,
    a socket, a device, or a subdirectory that cannot be listed, stops the copy: the tree adds no
    entries, and its `directory` cannot be planned, `the source `/home/me/site` cannot be copied:
    `/home/me/site/cache` is a link to a directory, which a copied tree does not follow` (and `the
    source ... cannot be copied: `/x` does not exist` or `is a file, not a directory` for a
    `source` that is no directory). This differs on purpose from 108, where a link to a directory or
    a dangling link is passed over without a word: a copied tree is content, and an entry left out
    silently would be purged from the host (166) or missing from it, so, as 109 and 118 reason for a
    project's roles, every entry is copied or nothing is. Hidden names (`.htaccess`, `.well-known/`)
    are copied, unlike 109's, for the same reason. The tree's root may itself be a link to a
    directory. The tree is listed when the host is evaluated and again when it is planned, so a
    tree that cannot be listed is named in the plan. Review with the user.
166. **`purge = true` removes what the directory holds on the host that no resource declares**: in
    the directory itself and in every subdirectory its `source` tree made, each entry no resource
    of the host declares is removed, a directory with all it holds (`rm -rf`, which removes a link,
    never what it points at). An entry is declared when a resource of the host's graph, from any
    role, has its path or a path below it: the title of a `file`, `directory`, `symlink`,
    `download`, `archive`, `lineInFile`, `blockInFile` or `gitCheckout` (so a checkout in the purged
    directory is kept with all it holds, its working tree being git's), an archive's `into` or
    `creates`, or a command's `creates`. So a `file "/srv/site/a/b/c"` keeps `/srv/site/a` whole, a
    resource declared absent keeps its entry for itself to remove, and a `directory` declared itself
    below the purged one (`/srv/site/uploads`, no `source`) is kept with all it holds, its content
    left to its own `purge`; a purge never goes below a directory it does not empty, and never
    outside its own.
    An archive unpacking into the purged directory, into one of the tree's subdirectories, or into
    a directory above them, cannot be planned with it (`` `archive /opt/a.tgz` unpacks into `/srv`,
    whose entries `purge` cannot tell from undeclared ones``), since the archive's entries are
    named nowhere. A plain `directory` with `purge` and no `source` empties itself of what no
    resource declares. The plan lists every removal under one line, `- purge /srv/site  remove 2
    undeclared entries` followed by `- /srv/site/old.html` and `- /srv/site/img/ (and all it
    holds)` indented; the entries come from one probe of the directories listed, hidden names
    included, each path in hexadecimal so any byte survives, and an entry the probe prints outside
    those directories is refused rather than removed. Review with the user.
167. **`purge` refuses `/`, every directory directly under it, each `/home/<name>`, and the shared
    hierarchies `/usr/{bin,include,lib,lib32,lib64,libexec,local,sbin,share,src}` and
    `/var/{cache,lib,local,lock,log,mail,opt,run,spool,tmp}`**, where a slip would empty a system
    or a user's home: E0264 at `fettle check` where the title is written out, and a resource that
    cannot be planned (`` `purge` refuses `/etc`, which holds what the system or its users need``)
    where it is computed; deeper paths (`/etc/nginx/conf.d`, `/var/www/site`) are purged. A
    directory declared `present = false` takes neither `source` nor `purge = true`: E0263 at `fettle
    check` where `present = false` is written out, and a directory that cannot be planned (`a
    directory declared absent takes neither `source` nor `purge``) where it is computed. Review
    with the user.
168. **A purge is a resource of its own, `purge <path>`, which runs with the removals** (135): it is
    made with the directory, ordered after it, and stands among what is removed, after everything
    created or changed and in the reverse order, so a tree's new files are in place before its old
    ones go. It counts as one resource to remove in the plan's summary however many entries
    it removes, applies as one `rm -rf -- <entries>` step, and probes again after it to verify that
    nothing undeclared is left. It is a source of every trigger on its directory, so a purge that
    removed something runs `on site -> reload`, the action following the purge (233). It is never a kind the program can write. Review with the
    user.
169. **`gitCheckout`: a git working tree pinned to one commit**, Ansible's `git` without a moving
    target. Its title is the checkout's path; `repo` (a URL or path git reads: `https://`, `ssh://`,
    `git@host:path`, `file://`, an absolute path) and `revision` are required (`E0245`); `owner`,
    `group`, `depth` and `present` (`true`) are optional. `revision` is a commit's full SHA-1, 40
    hexadecimal digits in either case (read in lower case), never a branch, a tag or an abbreviated
    SHA-1 (the user's decision of 2026-12-12): a short SHA-1 can become ambiguous, so two runs of one
    program could check out different trees. A checkout that follows a branch or a tag says so with
    `branch` or `tag` instead (244), and one of the three is required. A
    revision written out that is not one is `E0265` at `fettle check`; a computed one cannot be
    planned, in the same words. `repo` is checked when the host is planned: one line, no blank, and
    not beginning with `-` (git would read it as an option). Submodules and Git LFS objects are
    not fetched: the checkout is the commit's own tree. Review with the user.
170. **How a checkout is made and moved.** A new checkout is `git init` in a directory of its own
    beside the path (`mktemp -d`, given the login's umask as its mode), the remote `origin` set to
    `repo`, the commit fetched by its SHA-1, checked out detached, and only then moved to the path,
    so a failure (an unreachable server, a commit the repository lacks) leaves nothing there; an
    empty directory at the path (a `directory` may declare it, and a checkout comes after a
    `directory` of its path or above it) is made the checkout where it stands. A commit already in
    the checkout is not fetched again. Fetching by SHA-1 is what protocol version 2 servers give
    (git 2.18 and later, GitHub, GitLab); a server that refuses (protocol 0 without
    `uploadpack.allowAnySHA1InWant`) is fetched from whole — its branches and tags, unshallowing a
    shallow checkout — and the commit looked for there, which fails the apply naming `repo` and
    the commit when it is not. `depth` (1 or more, `E0266` for a literal below 1) fetches that many
    commits deep; the fallback ignores it, as a commit at no branch's tip cannot be fetched
    shallowly from such a server. The commit checked out is recorded as `refs/fettle/revision`,
    which keeps it from git's garbage collection and is what tells fettle's commits from the
    checkout's own (171). A `repo` that differs from `origin`'s URL sets it (`git remote set-url`,
    or adds `origin`), shown as `repo <old> -> <new>`. The plan shows a move as `revision <old> ->
    <new>`, each the commit's first twelve digits (`none` for a checkout with no commit yet), and
    a new checkout as `from <repo> at <commit>`. Review with the user.
171. **A checkout's own work is never discarded.** A checkout with changed tracked files (staged
    or not) cannot be planned, at the declared commit too (it is not the declared tree, and
    making it one would discard them). One whose HEAD holds commits that no remote-tracking ref,
    tag or `refs/fettle/revision` holds cannot be planned when it is to move (a detached HEAD
    moved off them would leave them to the reflog); a checkout already at the declared commit is
    as declared whatever holds it. A HEAD moved by hand to an older commit fettle fetched (so no
    longer under the record) counts as the checkout's own until a remote-tracking ref holds it;
    keeping a record per commit was the other choice, refs piling up for every deploy. Untracked
    files stay through a move; one the new commit would overwrite fails the apply in git's words
    and stays too. `present = false` removes the checkout (`rm -rf`) only when it holds nothing
    git lacks elsewhere: no changed or untracked files, no commit of its own on HEAD or any branch,
    no stash; ignored files (build output) go with it. Anything at the path that is not a
    checkout (a file, a symlink, a directory holding files, an empty one when declared absent, a
    `.git` that is not a checkout's top) cannot be planned: fettle neither clones over files nor
    removes what it did not check out. The apply checks the tracked files and HEAD's commits
    again, should they change between the plan and the step. Review with the user.
172. **A checkout's owner runs git.** With `owner` declared and another account than the login, the
    steps run git as the owner (`su -s /bin/sh <owner>`, as a `command`'s `as`, so a root login is
    needed, a plan error otherwise), so every file git writes is the owner's and the owner's own
    `~/.ssh` and git configuration apply; a new checkout's directory is given to the owner first,
    and an existing one owned by another is given to it (`chown -hR`) before git runs. `group` is
    given to the whole tree (`chgrp -hR`) after every change, since files git makes carry the
    owner's own group. The top directory's owner and group are the record compared, as a
    directory's are. The probe runs as the login and changes nothing: git reads the checkout with
    `safe.directory` open to it (else git refuses another account's checkout), `core.fsmonitor`
    off and optional locks off, so a plan never rewrites the index of a checkout another account
    owns nor runs a program a checkout's configuration names. An owner the host does not have yet
    is 259's. Review with the user.
173. **Without `git` on the host, a checkout cannot be planned**, saying to declare `package "git"`,
    unless a `package` still to apply comes before it, by decision 148's rule (before it in the
    order apply follows, not declared absent, found by the plan still to apply): then it plans
    with `(git is not installed yet)` and a checkout's revision as `?`, and the apply, which
    probes again, fails in the same words if git is still missing (its step checks too). Any
    package counts, as distributions name it differently (`git`, `git-core`); a `command` does not,
    being too wide a guess for a tool. A checkout comes after a `package "git"` declared in the
    same program without `after`, as a package comes after an `aptRepository`, and after the
    `user` and `group` its `owner` and `group` name. A `lineInFile` of a path inside a checkout
    still to apply defers its missing-file check as 148 lets a package do. Review with the user.
174. **Credentials are the account's own; fettle ships no key and forwards no agent.** git runs with
    `GIT_TERMINAL_PROMPT=0` and `GIT_SSH_COMMAND='ssh -o BatchMode=yes'`, so a missing credential
    or an unknown host key fails the apply at once instead of waiting for an answer that cannot
    come. A private repository over SSH uses the key and `known_hosts` of the account git runs as
    (the owner's, 172), which the program declares with `file` resources — a deploy key's
    `content` a `secret`, so the vault machinery carries it — which come before the checkout (259); over
    HTTPS, the account's git credential configuration. fettle's SSH connection forwards no agent,
    so the operator's keys never reach the host. A field for a key was the other choice: it would
    duplicate what a `file` with a secret does and fix one place for a key that several checkouts
    may share. `GIT_SSH_COMMAND` takes the place of a `core.sshCommand` the account configures.
    Review with the user.
175. **`plan` fans out through `apply`'s own path; 6.1 lists its options.** `plan` was already taking
    `--parallel` (113) and `--host-timeout` (planning is the stage they bound): both go through the
    one `run`/`fanOut` path that `apply` uses, with the same default (32), the same validation (a
    whole number from 1, else a usage error) and the same refusal with `--local`. 6.1 and the
    command's help list them. Review with the user.
176. **`--max-failures` and `--stop-on-failure` are refused by `plan`, as unknown arguments (exit
    status 2).** A plan applies nothing, so no host can fail to apply and no resource can fail to
    run; accepting and ignoring them would let a mistyped `plan` look like a run that honoured a
    limit. A host not reached or not planned never stops the others at plan time (as in apply's
    planning stage). The text `plan` prints is byte for byte the same at every `--parallel`, in the
    inventory's order (114). Review with the user.
177. **The everyday functions are methods of their value, as the language's first ones were**
    (`trim`, `length`, `map`): `s.split(",")`, `m.get("k").orElse("x")`, called with `()` even
    with no argument. A free function makes a value from parts of equal standing (`cmd`, `lines`,
    and now `pathJoin`) or from outside the program (`local`, `render`). Each function has one name;
    where the language already had one it stays (`mkString` for Jinja's `join`, `toLower` and
    `toUpper` for `lower` and `upper`), and the checker's E0202 answers a Jinja filter's name with
    fettle's (`fettle calls it `toLower``) on a type that has that function, a near misspelling
    with "did you mean". Built-in arguments are positional; their number, their types and a name
    given to one are E0267, which names the function and what the argument is (`split`'s
    separator). Review with the user.
178. **`split` keeps empty pieces and splits by `""` into characters; `replace` is literal and an
    empty `old` changes nothing.** `"a,,b,".split(",")` is `["a", "", "b", ""]` and `"".split(",")`
    is `[""]`, as in Python and Go. The empty separator splits into characters (Go's rule;
    Python refuses it), so a computed separator never stops an evaluation. `replace` replaces every
    occurrence, left to right and not overlapping (`"aaa".replace("aa", "b")` is `ba`); an empty
    `old` occurs nowhere, which is Avin's rule — Python and Go would put `new` between every two
    characters, which no configuration wants. `startsWith`, `endsWith` and `contains` test literal
    text; `length` counts characters. No regular expressions (section 3.2). Review with the user.
179. **`toInt` reads an optional `+` or `-` and decimal digits, in 64 bits, and nothing else**: no
    spaces, no `_`, no `0x`. A string literal it cannot read is E0268 at `fettle check`; a computed
    one is an evaluation error for that host at the call, with the same code and words, as a
    computed relative path is (section 3.2): `` `toInt` reads `12x`, which is not an int: an
    optional sign, then decimal digits `` or `` …, which does not fit a 64-bit int ``. Jinja's `int`
    gives 0 for what it cannot read; fettle never guesses a number. Review with the user.
180. **`toString` writes a scalar exactly as `${…}` does** — a string, an int, a bool, a path, a
    mode in octal (`0o640`), a duration and a size in their units (`30s`, `512MiB`). A list, map,
    set, record or command has no text form (E0270, pointing a list at `mkString`), and a secret is
    E0210, never text. Review with the user.
181. **An absent value is `none` of a `T?`, and `orElse` gives it its default.** fettle has three
    places a value may be absent: an inventory var or a `data` field declared `T?` (with `= none`
    so a host need not set it), an optional parameter, and the new `m.get(k)`, a map's lookup,
    `none` for a missing key. Nothing else can be missing — a required var a host does not set and
    an unknown field are check errors — so, unlike Jinja's `default`, there is no undefined
    variable to cover. `x.orElse(d)` is `x`'s value, or `d` where it is `none`, typed `T`; when `d`
    is itself optional the result stays `T?`, so defaults chain (`m.get("a").orElse(m.get("b"))
    .orElse("x")`). `orElse` on a value that is never `none` is E0202, since writing it is always a
    mistake about the type. A map's `contains(k)` tests its keys. Review with the user.
182. **The collection functions.** `groupBy(x -> key)` makes a `{K: [T]}`, each key in the
    order it first appears and its elements in theirs; the key is a `string` or an `int` (a map's
    key types), anything else E0269. Ansible's form naming a field is the lambda `p -> p.team`, so
    there is one style. `sort()` and `sortBy(x -> key)` order strings (by code point), ints,
    paths, modes, durations and sizes, stably; a record list is E0269 pointing at `sortBy`; a set's
    `sort()` is a list. `unique()` keeps each element's first place. `flatten()` joins one level,
    the only typed choice. `merge(m)` is Ansible's `combine` without recursion and Python's dict
    update: a shared key keeps its place and takes `m`'s value, new keys follow in `m`'s order.
    Building these found two faults now fixed: evaluation gave `none` for the checked `sortBy`,
    and comparing ints subtracted, so `9223372036854775807 > -9223372036854775807` was false.
    Review with the user.
183. **`pathJoin(a, b, …)` joins as Go's `path.Join`, not Python's `os.path.join`**: a later part's
    leading `/` is only a separator, so `pathJoin("/srv", "/etc/passwd")` is `/srv/etc/passwd`, not
    `/etc/passwd` — a name joined to a root cannot replace it by beginning with `/`. Empty parts are
    left out and the result is normalised as every path is (`..` taken back, so a `..` part can
    still climb). The result is a `path`, so the first part is absolute: a relative literal is
    E0220, a computed one the evaluation error E0313. Ansible's `path_join` is Python's; this is
    the one place fettle departs from it on purpose. Review with the user.
184. **`basename()` and `dirname()` are the shell's** (and Go's `Base` and `Dir`): trailing slashes
    do not count, so `/etc/nginx/`'s name is `nginx` (Python's `basename` gives `""`); `/` is its own
    name and its own directory; a name alone is in `.`, and the empty string's name and directory
    are `.`. A `path`'s `dirname` is a `path`, a string's a string; `basename` is always a string.
    Review with the user.
185. **The built-in functions' error codes**: E0267 a built-in function's arguments (number, type,
    given by name, `pathJoin` with none); E0268 what `toInt` cannot read, at check and evaluation;
    E0269 a type `sort`, `sortBy` or `groupBy` cannot order or key by; E0270 a type with no text
    form given to `toString`. Review with the user.
186. **Encoders are left to their own set**: `toJson`, `toYaml`, `base64` and `sha256` take a
    value's whole structure or bytes, which raises questions (key order, secrets, number forms) the
    everyday functions do not; section 3.6 leaves them a line, to be written the same way, as
    methods. Review with the user.
187. **`host.login` is the account fettle logs in as; `host.user` the account it applies as.** Under
    `become` the two differ (`ubuntu` and `root`), and a role about the person logging in, such as
    one managing `user h.login { authorizedKeys = … }`, needs the first. `login` is the SSH
    connection's own user, decided by the one rule the transport uses (`loginUser`: the inventory's
    `user` by the precedence of `reachOf`, else the SSH configuration's `User`, else the local user),
    never by the facts script; on `--local`, which logs in to nothing, it is the account running
    fettle, the facts' `user`, as it is on any host with no `become`. `fettle graph --facts` finds it
    the same way without connecting, from the inventory and `~/.ssh/config` (`--ssh-config f` in its
    place); a facts fixture holds no `login`, since a fact describes the host, not how it is reached.
    Review with the user.
188. **The encoders are methods with no arguments, one name per form**: `toJson()`, `toPrettyJson()`,
    `toYaml()`, `toToml()`, `toIni()`, `toBase64()`, `fromBase64()`, `sha256()`. Built-in arguments
    are positional (decision 177), and `toJson(2)` would not say what the 2 is, so the pretty form
    is its own name, as Ansible's `to_nice_json` is, with a fixed indent of two spaces (the JSON
    package's and most editors' default; Ansible's is four). `toJson` is compact and ends with no
    newline, as it is mostly interpolated into a line (`window.config = ${cfg.toJson()};`); the
    forms that write a whole file — `toPrettyJson`, `toYaml`, `toToml`, `toIni` — end every line,
    the last too, with a newline (an empty TOML or INI table is the empty text). There is one
    `toYaml`, block style, which is Ansible's `to_nice_yaml`; Ansible's flow-style `to_yaml` is
    rarely what a config file wants. E0202 answers a Jinja filter's name with fettle's (`to_json`,
    `to_nice_json`, `to_yaml`, `to_nice_yaml`, `b64encode`, `b64decode`, `hash`). JSON is written by
    the avin-lang `json` package; avin-lang has no YAML, TOML or INI writer, so those three are
    fettle's own, small and written for fettle's values only. Review with the user.
189. **Key order is the value's own, never sorted**: a record's fields in declaration order, a map's
    entries in the order they were written (and `merge` keeps, decision 182), a set's in its order.
    fettle's maps are ordered, so this is already deterministic — the same program writes the same
    bytes on every run and a plan never shows a churned file — and it leaves the layout to the
    author (`name` first, as people write it). Ansible's `to_nice_json` and `to_nice_yaml` sort keys
    because Python dicts once had no order; a program that wants sorted keys builds its map so.
    The scalar types JSON, YAML and TOML lack are written as `${…}` writes them, as strings: a path,
    a mode (`"0o640"`), a duration (`"30s"`), a size (`"512MiB"`); a reader that wants a number takes
    an int field instead. A variant with no fields is its name; one with fields is a table of one
    entry, its name to its fields, which cannot collide with a field named like a tag. A tuple and a
    set are lists. Review with the user.
190. **YAML never writes a string another type could be read from.** A string is plain only when it
    begins with an ASCII letter, `_` or `/`, holds only ASCII letters, digits, `_`, `.`, `/`, `-` and
    inner spaces, and is not one of YAML 1.1's or 1.2's bool and null words in any case (`y`, `yes`,
    `n`, `no`, `on`, `off`, `true`, `false`, `null`). Everything else is double-quoted — the
    numbers, `0123`, `.inf`, `12:30`, dates, the empty string, indicators and comment signs, edge
    spaces and every non-ASCII string — with `\"`, `\\`, `\n`, `\t`, `\r` and `\uXXXX` for the other
    control characters, U+0085, U+2028, U+2029 and U+FEFF. Quoting is never wrong, only less
    pretty, so the rule is a short allow-list rather than YAML's full plain-scalar grammar. An int
    key is written as an int (`80: a`), a string key by the same rule (`"80": a`). Block style:
    two spaces per level, a list indented under its key (yamllint's and Kubernetes' style), a
    record in a list beginning on the `- ` line, and an empty list or table written `[]` or `{}` in
    place. No `---` marker. Review with the user.
191. **TOML: a table at the top, plain keys before tables, `none` left out.** `toToml` takes a map or
    a record (E0272 otherwise, at check). Within each table the keys with plain values come first,
    in their order, as TOML wants them before any header, then each table as `[a.b]` and each
    non-empty list of tables as `[[a]]`, in theirs, a blank line before each header; a table holding
    only tables has no header of its own, which TOML allows. A list of plain values is an inline
    array, and a table inside a list an inline table `{ k = v }`. TOML has no null, so a `none`
    field or map value is left out; a list whose elements may be `none` (`[int?]`) is E0272 at
    check, and a `none` that reaches a list at evaluation is E0272 there. A key is bare when it is
    ASCII letters, digits, `_` and `-`, quoted otherwise; strings are basic strings with TOML's
    escapes. No dates (fettle has no date type). Review with the user.
192. **INI: plain keys, then sections of plain keys.** `toIni` takes a map or a record. Each entry
    with a plain value — a string, int, bool, path, mode, duration, size, or an enum (an algebraic
    type none of whose variants has fields) — is a `key = value` line before any section, as many
    real files have (`.editorconfig`'s `root = true`); each entry that is a map or record of plain
    values is a `[section]`, a blank line before it. A list, a table in a section and a variant with
    fields are E0272 at check (a list pointed at `mkString`); a `none` is left out. INI has no
    escapes, so at evaluation a value with a line break, a key that is empty, holds `=` or a line
    break, has a space at either end or begins with `[`, `;` or `#`, and a section name that is
    empty or holds `]` or a line break are E0274: written, they would read back as something else.
    Values are written as they are, bools `true`/`false`. Review with the user.
193. **`toBase64`, `fromBase64` and `sha256` take strings, as UTF-8 bytes.** `toBase64` is RFC 4648's
    alphabet, padded, on one line (Ansible's `b64encode`). `fromBase64` is in, though decoding can
    fail, because a total language can refuse at the call as `toInt` does (decision 179): a literal
    it cannot read is E0273 at `fettle check`, a computed one an evaluation error with the same
    words; it leaves out line breaks, which base64 wrapped at 64 or 76 characters carries (a
    certificate pasted into an inventory var), and refuses anything else outside the alphabet,
    misplaced padding and bytes that are not UTF-8 text, since fettle's strings are text. Its use is
    a var given base64 (a key or certificate) that a file wants decoded. `sha256` is the lower-case
    hex digest `sha256sum` prints (Ansible's `hash('sha256')`); there is one digest, the one
    configuration uses — content checksums, cache keys, a restart trigger that changes with a
    file. avin's `encoding` and `crypto` modules do the work. Review with the user.
194. **No encoder takes a secret, and no secret has a digest.** A secret's text is never plain
    (section 3.2), so `toJson` and the others refuse a secret or any value holding one, records'
    and variants' fields looked into, with E0210, as `toString` does. `secret.sha256()` is refused
    too: a digest of a low-entropy password is guessable offline and would sit in plans and files,
    and a secret's bytes are read only when a run needs them (`env`, `command`, a vault), while a
    function's value is computed at evaluation, before them. Writing a config file whose content
    holds a secret and so stays secret is a real need (a database password in an app's YAML); today
    it is `secret.concat(…)` of text and the secret, which does not escape the secret's bytes for
    the format. Encoding into a `secret` would need the escaping to run when the bytes are read; it
    is a question for the user, not built here. Review with the user.
195. **The encoders' error codes**: E0271 a value no encoder writes (a command, a resource, a host);
    E0272 a value that is not the shape `toToml` or `toIni` writes (not a table; TOML's optional list
    elements; INI's lists and nested tables), at check and, for a `none` in a TOML list, at
    evaluation; E0273 what `fromBase64` cannot read, at check and evaluation; E0274 text an INI file
    cannot hold, at evaluation. A secret is E0210, as everywhere. Review with the user.
196. **An `archive`'s or a `download`'s `sha256` is checked as a digest at `fettle check`**: one
    written out (without interpolation) that is not exactly 64 hexadecimal digits is E0275, "`sha256`
    is a SHA-256 digest, 64 hexadecimal digits, and `abc` is not one: what is fetched is checked
    against it", as a `gitCheckout`'s `revision` is E0265 (169). Either case is accepted, as decision
    48 already reads it: the plan writes the digest in lower case before it is compared with the
    host's `sha256sum` (or `shasum`, `openssl`), so check and apply accept the same strings. A
    computed one cannot be planned, in the same words (the plan's check and the checker's share
    one function), with no code, as for E0265. Review with the user.
197. **A host declared outside a group is E0156**, at its `host`, "a host must be declared inside a
    group", with help showing `group <name>` and `host <name> at <address>` under it. A syntax code
    (E01xx), since the line is a syntax error found by the parser: the error on a line beginning
    `host <name>` at that name (the top level, where `host` declares nothing) or at its `at` (a
    role's, a connection's or a host's block, where `host <name>` is a statement) is reported as
    E0156 in place of E0150. A block under such a line is skipped with it, as any declaration's. The
    grammar is unchanged: a function or field named `host` and the statement `host <name>` read as
    before, and a host line inside a group that does not parse stays E0150 at its mistake. Only
    `host` belongs to a group alone; a group's settings are statements any block holds. Review with
    the user.
198. **fettle's syntax highlighting is two TextMate grammars in `grammars/`, the canonical copies**:
    `fettle.tmLanguage.json` (`source.fettle`, file type `fettle`) and
    `fettle-template.tmLanguage.json` (`text.fettle-template`, file type `tmpl`); the documentation
    site and an editor extension copy them. What they colour, and how: (a) every reserved word of
    the parser's `keywords`, everywhere — control words as `keyword.control`, declaring words as
    `keyword.declaration`, `private` as `storage.modifier`, `true`/`false`/`none` as
    `constant.language`, `_` as `variable.language`; (b) the contextual `host <name> at` only in that
    shape, and `group <name>` as a declaration only at column 0; (c) a resource kind (the checker's
    `builtinKinds`) as `support.type.resource`, only at a statement's start or after `val name =` and
    only when a title follows, so a field of the same name (`user = …`, `group = …`) and a member
    (`secret.file(…)`) are not kinds; (d) `name =` at a line's start as a field
    (`variable.other.member`) and after `(`, `{` or `,` as a named argument (`variable.parameter`);
    (e) a capitalised name as `entity.name.type`, types and variant constructors alike, since the
    naming convention writes them the same; the lower-case built-in types (`string`, `int`, `bool`,
    `path`, `mode`, `duration`, `size`, `secret`) only where a type is written — after a parameter's
    `:`, in a capitalised type's `[…]`, and after `) ->` — because `mode`, `path` and `size` are
    fields too; (f) any lower-case name before `(` as a call (`entity.name.function.call`): built-in
    functions and methods are matched by shape, not listed, so a new built-in needs no grammar
    change; (g) numbers by the lexer's shapes — `0o…`, digits then letters (a duration or a size;
    the unit is not listed, an unknown one being the lexer's error), digits — not by a unit list;
    (h) the three string forms with their escapes, an unknown escape and a `$` that begins no
    interpolation as `invalid.illegal`, `$$` as an escape, `$name` as `variable.other.interpolated`,
    and a `${…}` hole as `meta.embedded.expression` whose names and punctuation carry scopes of their own
    so they do not take the string's colour; braces nest inside it; (i) operators as
    `keyword.operator.*` except a lone `=`, which stands on nearly every line and is left to the body
    colour. The template grammar colours `@params`, the directive lines (the lexer's
    `directiveWords`), `@@`, `$$`, `$name` and `${…}`, and embeds `source.fettle` for the expressions;
    juicer's highlighter resolves no include of another grammar, so on the documentation site those
    expressions render uncoloured. `tests/grammar_tests.avin` holds the keyword, kind and directive
    lists equal to the source's tables and checks that each built-in type the grammar names is one
    the checker resolves (the checker keeps those in a `match`, not a table), which is why the lexer's `directiveWords` is public.
    Review with the user.
199. **Block comments `/* … */`** (user, 2026-12-13), beside `//`. (a) `/*` opens one wherever `//`
    could begin a comment — not inside a string, `sh"…"` or `${…}` — and it runs to the `*/` that
    closes it, over lines. (b) They nest, as in Rust, Swift and Scala: `/* a /* b */ c */` is one
    comment, so a region holding a block comment can be commented out. `//` inside one is text, and
    so is `/*` inside a `//` comment. (c) One never closed is `E0115` at its `/*`, "this block
    comment is never closed", the rest of the file being the comment. (d) A `*/` outside a comment
    is `E0116`, "`*/` closes no block comment", rather than the operators `*` and `/`: no expression
    holds the two together, and an error at the place names the mistake (a stray close after a
    comment was shortened) where the parser would report a confusing operand. `*/*` is `*` followed
    by a comment, so `a */* c */ b` multiplies. (e) Line structure: a block comment is white space,
    the line ends inside it too. A line's indentation is the blanks that begin it, before any
    comment, so `  /* x */ a` is indented 2; a line holding only comments (block, `//`, or both)
    counts for nothing, as a `//` line does, so a comment-only stretch at any indentation opens and
    closes no block and its inner blank lines are not blank lines; code after a `*/` carries on the
    line the comment began — after `  /* x⏎*/ a`, `a` is a statement indented 2, and after
    `val x = 1 + /* x⏎*/ 2` the statement is one line. Positions after a comment count its lines and
    columns. (f) The formatter keeps each block comment as written, its line ends and the layout of
    its lines against its `/*` untouched: one alone on its lines is written on them at the level of
    what follows, its first line re-indented and every later line moved by as many columns (spaces
    added, or leading spaces taken off and never more than a line has), so text and a `*/` laid out
    under the comment's text stay there (user, 2026-12-13: a comment before a declaration is
    `/* text⏎   more⏎   */`, its later lines three past the `/*`) and formatting stays idempotent;
    one after code moves the same way with its `/*`; one that begins
    a line before code stays before the code; one after code, or between tokens, goes to the end of
    the line it began on, before any `//`. One that begins a line and closes on a later line before
    code is written on its own lines, the code under it. A comment after code on the `module` line
    now stays on it (it was moved above it). (g) Templates: the `@params` line and directive lines
    take block comments as `.fettle` lines do, but such a line ends with its line, so outside
    brackets a block comment there must close on its line (`E0115`, "this block comment is not
    closed on its line") — else it would comment out template text. A template's text has no comment
    form, `//` and `/*` in it being text, as before. (h) A vault's plaintext, read by the same lexer,
    takes block comments as it takes `//` ones. (i) The grammar colours `comment.block` from `/\*` to
    `\*/`, nesting, and a stray `*/` as `invalid.illegal`. Review with the user.
200. **A `kind` declaration** (2.4, 2.6) is `[private] kind name(params)` and an indented block of
    `part = value` lines, each of `probe`, `ok`, `apply` and `show` once, `makes` at most once
    (decision 222) (`E0277` names a missing
    one, `E0278` a line that is no part, `E0235` one set twice). `apply` names a part there though it
    is a keyword. The kind's name is in the module's one namespace (`E0230`), is imported as a role
    is and kept in its module by `private` (`E0232`), and may not be a built-in kind's (`E0276`): a
    program cannot replace `file`. `kind` is a reserved word. The formatter writes the block as
    `part = value` lines, a continued `.stdin(…)` joined to its line where it fits. Review with the
    user.
201. **A kind's title and parameters.** The first parameter is the title and is a `string` or a
    `path`, as every built-in kind's title is (`E0279`, also for a kind with no parameter); a `path`
    title is made absolute and normal as a built-in's is. No parameter may be named `probe`, which
    the parts read, nor `timeout`, a field every resource has (`E0280`). Review with the user.
202. **The parts' types and scopes.** `probe` is a `Command` and sees the parameters (and `host`,
    the module's functions and values); `ok` is a `bool`, `apply` a `Command` and `show` a
    `string`, each seeing the parameters and `probe`, the probe's result. That result is the
    built-in record `Probe(stdout: string, stderr: string, exit: int)`, which a program may name
    (a function over a `Probe`). `ok` is "pure" as every fettle expression is: nothing in the
    language runs a command or reads the host while it evaluates, so what makes `ok` a judgement of
    the probe is its scope, and the checker adds no rule of its own. `apply` is one command, not a
    list: a change of several steps is one `sh"…"`, or several kinds each with its own `ok`, which
    keeps every step verified. The exit status is the kind's to read (`ok = probe.exit == 0`), so a
    probe exiting non-zero is no error. A `Command` no longer has `stdout` and `stderr` fields: the
    checker typed them as strings although no command has output while a program evaluates, and the
    evaluator answered `none` for them; output is read through a kind's `probe` only (`E0202`).
    Review with the user.
203. **What every resource of a kind has besides its parameters**: the title, `timeout` (every
    kind's, decision 124), `after`, and being the source of another's trigger (`on s -> restart` on
    a service). A kind offers no action, so `on … -> a` in its block is `E0214`: the one way a kind
    changes a host is its `apply` when its `ok` is false, which keeps 2.6's promise that it cannot
    act without a probe saying so; a change wanted on a trigger is a `command`'s `on … -> run`.
    (Revised by decision 214: a kind may declare actions, `action rotate = …`, which only a trigger
    runs, and `on … -> rotate` names one; `E0214` remains for an action it does not declare.) It
    has `present`, `true` unless it is set, as a built-in kind's resource has, and a kind may not
    declare a parameter of that name (`E0370`); `present = false` takes the kind's `remove`
    (decision 277). Its other parameters are its fields, required unless they
    have a default (`E0245`, `E0202`, `E0207`), the graph's node holding every parameter, the title's
    and the defaults included, so a reference reads any of them (`s.value`) and orders after it.
    Its identity is kind and title, as for most built-in kinds. (Revised by decision 268: the
    parameters a kind marks `key` identify a resource beside its title.) Review with the user.
204. **Planning and applying a kind's resource.** Its `probe` is one command of the host's batch
    probe. A status of 126 or 127 means the command could not be run at all and leaves the resource
    unplanned ("its probe could not be run"), unless something applied before it may still install
    the program (decision 229); any other status goes to `ok`. A part that stops
    (`fail`, the step budget) leaves it unplanned with the part's message ("its `ok` stopped: …").
    `apply` and `show` are evaluated only where `ok` is false. The plan shows such a resource as
    `+ kind title show` where the kind's `exists` says it is missing, and as a change, `~ kind title
    show`, where it exists or the kind sets no `exists`, which cannot tell making from changing; a
    resource declared `present = false` is judged by `exists` and `remove` alone (decision 277).
    Applying evaluates the parts again over the same probe output, runs `apply` (or `remove`) as
    one step, probes again, and fails the resource with "it did not converge: <show>" where it is
    still not as declared; a failed `apply` fails it with the command's error output.
205. **Secrets and users in a kind.** A parameter may be a `secret`. `show` is a `string`, so a
    secret cannot reach the plan (`E0210`, as for any text); `apply` takes one only on its standard
    input, and that step's error output is withheld from reports, as a `command`'s is. `probe` takes a
    string on its standard input (piped by `printf` inside the probe script) but never a secret
    (`E0281` where the checker sees it, and an error of the resource where a function hides it),
    because the probe script travels as the SSH command line, where a secret has no place.
    (Revised by decision 269: a probe takes a secret on its standard input, which the probe script
    reads from its own input, never its text; `E0281` is retired.) Inside
    `as "user"` both commands run through `su` as a `command`'s do, which needs a root login. Review
    with the user.
206. **Editors.** The grammar reserves `kind` and colours a declared kind's name, after `kind`, as
    a resource kind; a use of a declared kind (`ufwAllow "…"`) is not coloured as one, as the grammar
    cannot know the program's kinds. fettleops.sh's copy of `fettle.tmLanguage.json` is synced with
    each change of it. Review with the user.
207. **A `match` on a `T?` narrows after `none`, and `Some(p)` matches a present value** (user,
    2026-12-13). (a) Once an arm matching `none` precedes it, an arm's pattern matches a `T`: a
    binding arm `x -> …` binds `x: T`, and an optional enum's variants are matched as the enum's. An
    arm before any `none` arm still matches the `T?`, so a binding arm first binds the optional and
    covers `none` as well. (b) `Some(p)` matches any value but `none`, in any position, `p` matching
    the `T` (`Some(x)`, `Some(_)`, `Some("a")`, `Some(Small)`, and inside a tuple pattern); a present
    value is the value itself, so there is no `Some` expression and evaluation needs no wrapper. (c)
    Spelling: `none` is a lowercase value like `true`, and a pattern with fields is a constructor,
    capitalised like every variant, so the pattern is `Some(…)` — the spelling Avin, Scala and Rust
    give it. To keep it unambiguous, a variant may not be named `Some` (E0291), as decision 10 kept
    `None` from standing beside `none`. (d) `Some(…)` matching a type that is never `none` is E0290;
    a `Some` of other than one field is E0237, as for a variant. (e) Exhaustiveness: a `match` on a
    `T?` must cover `none` and the present values — by `Some(x)` with an irrefutable `x`, a catch-all,
    or arms after `none` covering every variant of an enum (or both `bool`s); E0204 names what is
    missing (`` `none` ``, `` `Some(_)` ``, or both), and an arm after everything is covered, or a
    second `none` or `Some(x)`, is E0205. `if` takes only a `bool`, so it narrows nothing. Review with
    the user.
208. **`cmd(…)` splices lists** (user, 2026-12-13): an argument may be a `[string]`, `[path]` or
    `[int]`, and its elements are separate words in order, each quoted as a single argument is;
    an empty list adds none, and a list may be the first argument (then its head is the program).
    This builds a word list conditionally (`cmd("certbot", "certonly", if m then ["--email", a] else
    ["--register-unsafely-without-email"])`) instead of writing the command twice. It is done at
    evaluation by flattening, so every place a command is accepted (`run`, `unless`, `validate`,
    triggers, cron) takes it, and a plan shows the flattened words. The checker's E0203 now reads "a
    command's arguments are strings or paths, or lists of them". A nested list or a list of another
    type is E0203; a list of secrets is E0209 as a single secret is; `sh"…"` splices a list that is
    a whole word outside quotes the same way (decision 267). An empty list literal as the only
    argument of a program-less call, `cmd([])`, evaluates to `none` as `cmd()` does. Review with the
    user.
209. **Template comments `@/* … */`** (user, 2026-12-13): the template's text, which decision 199
    left with no comment form, takes one. (a) `@/*` in text opens a comment that runs to the `*/` that
    closes it, over lines; everything inside, `${…}` and `@for` included, is dropped from the output.
    (b) They nest as decision 199's do: `/*` inside opens an inner one, so `@/* a /* b */ c */` is
    one comment. (c) Whitespace follows the directive-line rule: a line holding only comments (and
    blanks) writes nothing, its indentation and line end included, so no blank line is left; a comment
    amid other text removes just itself, the text around it and its blanks kept, and a line whose
    comment is followed by text begins that text, which is not a directive. (d) One never closed is
    `E0117` at its `@/*`, "this template comment is never closed", the rest of the template being the
    comment. (e) `@@/*` writes `@/*`, anywhere in a line, so the escape wins over the comment; `/*`
    and `*/` without the `@` stay text. (f) Positions after a comment count its lines, so later
    errors keep their template lines. (g) `fmt` never touches a template, so comments stay verbatim.
    (h) The template grammar colours `comment.block.fettle-template` from `@/\*` to `\*/`, nesting,
    and `@@/*` as the escape; the documentation site's copy of the grammar is synced in the same
    landing. Review with the user.
210. **A declaration header or an import over 80 characters breaks as a call does** (decisions 20
    and 215): `data Name(`, `role name(`, `kind name(`, a function's `name(` or a variant `Name(` with
    one parameter a line, each followed by a comma, and the closing `)` on a line of its own (a
    function's `) -> T = body` after it); an import as `import m.{` with one name a line and `}` alone.
    One that fits and holds no comment is written on one line whatever the source did; one with a
    comment between its parameters or names is broken, and the comment stays above the one it
    stood over. Review with the user.
211. **A script too long for an exec request travels on standard input.** libssh2 refuses to send
    a packet over 35000 bytes (error -34, "Unable to send channel request"), and a host's batch
    probe is one script holding every resource's probe, so a program of some fifty resources could
    not be planned over SSH. Where `exec /bin/sh -c '<script>'` would be over 32000 bytes, the exec
    is instead `/bin/sh -c 's=$(dd bs=1 count=N 2>/dev/null) && eval "$s"'` and the script, as a
    brace group with `{` and `}` on lines of their own, is written ahead of the script's own input.
    (a) `dd bs=1` reads one byte a read, so none of the input after the script is taken, and the
    script reads its input as before. (b) A script cut short (a broken session) is an unclosed group,
    a syntax error, so none of it runs. (c) Exit status, signals, here-documents and non-ASCII text
    are as on the command line; the shell is the same process, `eval` running in it. (d) On a
    pseudo-terminal, whose line discipline would not pass the script whole, such a script is an error
    naming its size. The secrets rule of 205 is untouched: the script still holds no secret, which
    reaches a command only on its input. Review with the user.
212. **Packages are git repositories, chosen by minimum version selection and locked by hash**
    (decided by the user; fettle's answer to Ansible Galaxy, with no registry server). (a) A project
    declares them in `fettle.hocon` at its root: `dependencies { ufw { git =
    "github.com/fettleops/ufw", version = "1.2.0" } }`, with an optional `name`; a version is three
    numbers and its git tag is `v1.2.0`. A block `package` says what the project or package itself is
    and the oldest fettle it needs (258). The manifest is read as a HOCON subset (objects, quoted or
    bare strings, `//` and `#` comments); any other setting is an error naming its line. (b) Versions
    are chosen as Go chooses them: every version the project's manifest names, and every version the
    packages' own `fettle.hocon` files name, is reached, and of each package the latest reached is
    chosen, never a newer tag; one version of a package is in a project. A package has one name in a
    project: a URL named two ways, or a name given two URLs, is an error. (c) `fettle.sum` records
    each chosen package as `<url> v<version> <commit> sha256:<hex>`, the hash as avin computes its
    own: SHA-256 of a listing of the tree's files (each file's SHA-256, two spaces, its path), `.git`
    left out, except that a link is listed too, as `link:` and its target's hash. Every load reads the packages the sum records, from nothing
    else, and checks each tree against its hash: a mismatch is a hard error naming both hashes and
    what to do; a dependency the sum lacks, or records older than a manifest needs, is an error saying
    to run `fettle get`. Loading never chooses versions. (d) `fettle get [<url>[@<version>]]` adds or
    sets a dependency (the newest tag where none is given, a downgrade allowed), editing the manifest
    in place so its comments stay, then chooses and records again; bare, it records what the manifest
    names. `fettle update [<package>]` sets each dependency, or the one named, to its newest tag; a
    package only another package needs is added to the manifest, which raises its minimum. `fettle
    vendor` copies the recorded packages into `vendor/<name>`; while `vendor/` exists, loads read
    there, never fetch, and still check the sum (which finds the copy, 258), and `get` and `update`
    copy it again. The root's `vendor/` is therefore never a module of the project.
    (e) Packages are fetched with the system's
    `git` (`clone --depth 1 --branch v…`, hooks off) into the platform's cache,
    `~/Library/Caches/fettle/pkg/<url>@<commit>` on macOS, `$XDG_CACHE_HOME/fettle/pkg/…` elsewhere,
    and made read-only; a load whose cache lacks a recorded package fetches it by its tag and refuses
    a tag that now names another commit. A fetch failure names the URL and git's standard error. (f)
    A package's name (the `name` of its dependency, else its own, else its URL's last segment, 258) is
    a top-level module: its root module is `ufw`, its `kinds/` `ufw.kinds`, so `import ufw.{allow}`
    and `import ufw.kinds.{Rule}`. Inside a package, imports name its own modules as from its root
    (`import kinds.{Rule}`), and an import whose first name is a package it depends on names that
    package. Its files stand among the project's as `ufw@v1.2.0/…`, which diagnostics show. `private`
    keeps a declaration in its module, so out of the package (`E0232`). A project module whose
    first name is a package's is `E0157`, once a module.
    (g) A package's templates, `local(…)` files and `source` paths (relative to the package there,
    not absolute) are read inside it: a literal path that is absolute or holds `..` is `E0282`, a
    computed one `E0324` at evaluation, and a link that leads out of the package is no file; a
    `.fettle` or `.tmpl` link in a package is refused at load. A package reads no vault (`E0283`):
    secrets are the project's, passed to its roles. A package declares no `group`, `apply` or
    `connect` (`E0158`): hosts are the project's. (h) Trust: a package is fettle source checked by
    the same checker as the project's; nothing of it runs on the operator's machine at load time. The
    manifest is read by fettle's own reader, as avin has no HOCON library. Review with the user.
213. **`cmd"…"` writes a `cmd(…)` as one string** (user, 2026-12-13: "it sounds like a key feature
    since it occurs often"; anything typed often should be as pleasant as possible).
    `cmd"certbot --nginx -d ${domain} ${emailFlags}"` is the `Command` that `cmd("certbot",
    "--nginx", "-d", domain, emailFlags)` is, equal to it, shown the same in a plan, taking
    `.stdin(…)` and fitting every field a command does; no shell runs. (a) Literal text splits into
    words at white space (spaces, tabs, line ends); the first word is the program. (b) Each
    interpolation, `$x` or `${x}`, is one word, white space in its value and all; one touching
    literal text or another interpolation with no white space between (`--dir=$d`, `$a$b`) joins
    that word, as text.
    The interpolations take what `cmd(…)` takes: a `string`, `path` or `int`, else E0203. A word that
    is one interpolation and nothing else keeps its value, so `cmd"seq ${1}"` equals `cmd("seq", 1)`.
    (c) A `[string|path|int]` that is a whole word splices its elements in as words, an empty
    list none (decision 208); one joined to other text or in quotes is E0287, "a list in a command
    string splices its elements in as words, so it must be a whole word". (d) A `secret`, or a list
    of them, is E0209 as in `cmd(…)`; a secret reaches the command only by `.stdin(…)`. (e) Quoting:
    single quotes make one word of literal text, white space and shell characters included, with no
    escape inside (`cmd"grep 'a b' f"`, `''` an empty word), the shell's own rule for `'…'`, so a
    reader's habit holds; an interpolation inside them joins the word (`-m 'deploy $v'`). So a
    `"` or a `$` reaches the program as it is from inside single quotes (`cmd"echo 'say \"hi\"'"`,
    `cmd"echo '$$HOME'"`, the `$` written `$$` there as in every string, decision 227), and an
    interpolated value carries either untouched. Nothing
    else quotes: an interpolation is already one word, so a value with spaces needs no quoting, and
    a backslash is an ordinary character. A double quote (`\"` in the source) is E0286, since it
    would read as the shell's quoting yet escaping it inside fettle's own quotes is clumsy; an
    unclosed `'` is E0286 too. (f) A shell character outside single quotes, `|`, `<`, `>`, `;`, `&`,
    `` ` `` or a `$` (written `$$`), is E0285, "`|` is shell syntax, but a command string runs no
    shell", whose help points at `sh"…"`: the user asked for "one string and string interpolation",
    not a second shell, and a pipe or `$$HOME` written there would otherwise reach the program as
    text, silently. `$$` is refused alone (not just `$$(`), since `$$VAR` would never expand either; `*`, `?`, `~`, `(` and `#`
    are ordinary characters, as `find -name *.conf` wants without a shell. (g) An empty or blank
    `cmd""` is E0284, "a command string needs a program". (h) `cmd"` is one token only where `cmd`
    touches the quote (decision 6); `cmd "…"` and `cmd(…)` are unchanged. (i) The formatter writes it
    back as it writes any string (decision 227); the TextMate grammar colours it as `sh"…"` (`string.quoted.double.command`).
    Review with the user.
214. **A kind declares actions that only a trigger runs** (user, 2026-12-13: "Should a custom kind
    be able to declare actions that only a trigger runs (e.g. rotating a database password when the
    vault changes)?" Yes. This revises decision 203.) (a) A kind's block may hold lines
    `action name = command` among its parts, in any order:
    `action rotate = cmd("rotatepw", name).stdin(password)`. `action` starts such a line only where
    a name follows it, so it is no reserved word and stays a name everywhere else (`action = …` is a
    part named `action`, `E0278`). The formatter writes each as `action name = value`, a continued
    `.stdin(…)` joined to its line where it fits, as for a part. (b) Each action is a `Command`
    (`E0203`) over the kind's parameters, the host and the module's functions and values, as
    `probe` is; `probe`, the probe's result, is not in its scope (`E0201`), because an action runs
    whatever the probe found. A secret reaches it only on its standard input, as everywhere
    (`E0209`, `E0210`); that step's error output is withheld from reports, as `apply`'s is. A kind
    declares an action once (`E0235`). (c) A resource of the kind names one in its block exactly as
    a built-in kind's action is named, `on vault -> rotate` (section 4.6), and the trigger is a
    built-in's in every respect: it runs at most once a run, after its resource and every source it
    names, only when a source changed; the pending record on the host holds it before the change
    that fires it, a failed run leaves it there and the next run fires it, which the plan shows as
    `> appUser app rotate (pending from an earlier run)`. The plan shows a fired action as a
    built-in's, `> appUser app rotate (file /etc/app/vault)`, counted among the actions. A plain
    apply never runs one: a kind's `apply` still runs only when its `ok` is false, and its actions
    only when a trigger fires them. (d) An `on` naming an action the kind does not declare is
    `E0214`, its help the nearest name and its note the actions the kind offers, or, for a kind
    with none, that it declares none and how to give it one. (e) An action left pending that the
    kind no longer declares is dropped with the plan's "pending, but no longer declared: dropped",
    as one whose resource is gone is, rather than failing every run. (f) Inside `as "user"` an
    action runs through `su`, which needs a root login, as `apply` does. Review with the user.
215. **`fmt` writes lines of at most 80 characters, keeps a broken list that ends with a comma
    broken, and breaks a long operator chain before its operators** (user, 2026-12-13; revises
    decision 20's width of 100). (a) Every line `fmt` writes fits in 80 columns wherever a break
    allows one. A string is never split, so a line holding one too long to fit stays long. (b) A
    bracketed list written with a comma after its last item stays one item a line though it would
    fit (the "magic trailing comma" of Black and rustfmt): a call's arguments, a list, a map, a
    tuple of two or more, a `with`'s fields, the parameters of a `data`, variant, `role`, `kind` or
    function header, and an import's names. Written on one line with that comma, the list breaks;
    without it, `fmt` joins it where it fits, as before. One kept broken inside another breaks the
    one around it; where no line may break (a lambda's body, a `match` arm, a condition) the list
    is joined and the comma dropped. A one-item tuple's comma is its syntax, not a trailing comma:
    `(1,)` is written so and stays whole. (c) A list `fmt` breaks because it does not fit gets that
    comma after its last item, calls, headers and imports too, so its output is stable: a list once
    broken stays so when an edit later makes it fit, and the author joins it by deleting the comma.
    This is Black's choice; the other, adding no comma, would join a list again whenever it came to
    fit, moving lines in diffs for edits elsewhere on them. (d) A chain of binary operators of one
    precedence that does not fit is written one operand a line, the operator leading each line
    after the first, a level in: `val key = "ssh-ed25519 "` then `  + "AAAA…"`. An operand binding
    more loosely stays whole in its parentheses; one that is itself too long breaks the same way,
    or at its own brackets. A range is not broken. A method call whose line up to its `(` does not
    fit, or whose receiver is kept broken by (b), goes on a continued line from its `.`, a level in
    (`run = cmd(…)` then `  .stdin(…)`), as decision 1 always allowed. (e) For the operators, a
    line indented further than the one above and beginning with a binary operator other than a
    range, followed by a blank or the line's end, continues the line above (decision 1, which
    allowed only `.`). The blank tells a continued `- x` from a negation such as a `-1` pattern on a
    line of its own. (f) The lexer keeps, as it keeps blank lines, the offsets of each bracket
    closed right after a comma; only `fmt` reads them. The TextMate grammar is unchanged. (g) What
    no break allows stays long: a string, and an `if … then … else` or a lambda, which have no
    continued form. The user approved (e), the continuation on a leading operator, on 2026-12-13.
216. **A list type is written `[T]` and a map type `{K: V}`** (user, 2026-12-13: "can't
    `List[string]` be `string[]` or `[string]` or something less verbose"; approved `[T]` and
    `{K: V}`). (a) Each type is written as its literal is, as in Swift: `[string]`, `[Database]`,
    `[[string]]`, `{string: int}`, `{string: [string]}`. The suffix `?` composes: `[string]?` is an
    optional list, `[string?]` a list of optionals, `{string: int?}?` both. A map's key is still a
    `string` or an `int` (E0203 at the key). (b) There is one form. `List[T]` and `Map[K, V]` are no
    longer types: each is E0159 at the parser, "`List[string]` is not a type: a list type is written
    `[T]`", with help writing the whole type in the new form (`Map[string, List[int]]` →
    "write `{string: [int]}`"); written with the wrong number of types, the help names the form
    (`[T]`, `{K: V}`). Only the outermost old form in a type is reported, its help converting the
    rest. A bare `List` or `Map` is an ordinary name, so a `data Map(…)` of a program's own is
    still a type. (c) The parser tells a type from a literal by where it stands: a type is read only
    after a parameter's `:` (in a `data`, variant, `role`, `kind`, function or template
    `@params(…)` header) and after a function's `) ->`. There a `[` or a `{` begins a type and
    nothing else; a list or map literal stands only where an expression does, and a block is
    marked by indentation, never by braces, so neither form is ambiguous. fettle has no `val`
    annotation, so these are all the places. (d) The checker's messages, the built-in function
    table (3.6) and the docs write the new forms: an error shows `[string]` and `{string: int}`,
    never `List[string]`. `fmt` writes `[T]` and `{K: V}` with no blank inside the brackets and one
    after the `:`; since the old form does not parse, `fmt` refuses a file holding one, as for any
    syntax error. (e) `Set[T]` and `Host[V]` keep their brackets: neither has a literal of its own
    to mirror, and neither is a spelling of `T?`. fettle has no `Option[T]`; `T?` is the only
    optional type. (f) The TextMate grammar colours `[T]` and `{K: V}` after a name's `:` and a
    function's `) ->` when the opening bracket is followed by what begins a type (`[`, `{`, a
    capitalised name or a built-in type), so a map literal's `"a": [1]` and a match arm's
    `Some(x) -> [x]` stay literals; inside, every name is a type.
217. **`cmd"""…"""` and `sh"""…"""` run over lines, and `"""…"""` may end in a quote** (user,
    2026-12-13: two forms clumsy to type until now). (a) `cmd"""…"""` is `cmd"…"` (decision 213)
    written over lines, for a command too long for 80 columns; its line ends are white space between
    words, as 213(a) already reads them. Everything else in 213 holds: interpolation, single quotes,
    a list as a whole word, E0284 to E0287. Its layout is the `"""…"""` margin form (decision 5):
    a line end right after the opening quotes is dropped, and the closing quotes alone on their line
    set the margin, so a continuation line may sit further in:
    ```
    run = cmd"""
      certbot certonly --webroot -w ${site.webroot} -d ${site.domain}
        --non-interactive --agree-tos $contact
      """
    ```
    (b) `sh"""…"""` is `sh"…"` the same way, its line ends kept as real line ends of the script.
    (c) `sh"""` and `cmd"""` are one token only where the prefix touches the quotes, as decision 6
    reads `sh"` and `cmd"`. (d) In a run of four or more quotes that closes a `"""` form, the last
    three close it and the ones before are text, Scala's rule: `"""a="DROP""""` is `a="DROP"`,
    `""""""` is empty and `"""""""` is `"`. A quote anywhere else in the text was already text, so a
    one-line `"""…"""` writes quotes without `\"`: `"""APT::Periodic::Update-Package-Lists "1";"""`.
    (e) The formatter keeps each form as written, on one line or over lines under a margin, as it
    keeps `"""…"""` text, and adds a `\"` only where a quote could close the text: in a run of three
    or more not ending a one-line form, where every third is escaped (`""\"`). A line end in a
    one-line form is written `\n`. (f) The TextMate grammar colours `sh"""…"""` and `cmd"""…"""` as
    `string.quoted.triple.shell` and `string.quoted.triple.command`, and ends every `"""` form at
    three quotes not followed by a fourth.
218. **`assert cond else "message"` stops a host, and `x is pattern` tests a pattern** (user,
    2026-12-13: a plain "stop unless this holds", as Ansible's `assert`, so a role need not write
    `val _ = match host.distro …` with a `fail` arm). (a) `assert <bool> [else <string>]` is a
    statement; `assert` and `is` are reserved words. It stands wherever a resource or a `val` may in
    a role: its body, and the blocks of `if`, `for`, `as` and a `match` arm. In a resource's block it
    is `E0234`, since that block declares the resource's fields. It does not stand at the top of a
    module: a module's declarations are definitions, evaluated lazily when used, with no point at
    which a host is being planned, so the role that needs a condition states it. (b) It is evaluated
    when the host is planned, in order with the statements around it. A false condition stops that
    host's evaluation exactly as `fail` does, through the same path: `E0315` at the `assert`, its
    message the `else` string, the host listed as not planned, the other hosts planned, exit status
    1. Without `else` the message is `assertion failed: ` and the condition as `fmt` writes it. The
    condition is a `bool` and the message a `string` (`E0203`). A condition or message that stops
    on its own (`fail`, an overflow) reports that and not the assert. (c) `<expr> is <pattern>` is
    true where the pattern matches, with every pattern a `match` arm takes: a variant and its
    fields (`Debian(_)`, `Debian(12)`), a variant without fields (`Systemd`), a literal, a tuple,
    `none`, `Some(…)` and alternatives with `|`. It binds more tightly than a comparison and more
    loosely than a range: `host.distro is Ubuntu(_) && host.cpu is Amd64` and `1 .. 2 is _` need no
    parentheses, and `x is none == true` is `(x is none) == true`. Its pattern is checked against
    the value's type as an arm's is (`E0203`, `E0237`, `E0290`). (d) The pattern binds no names:
    a binding is `E0238`, the rule `|` patterns already follow; a lone name of another type's variant
    is that type's wrong variant (`E0203`). The simpler of the two rules offered was taken; names
    visible in a following `&&` would make `is` a binding form whose scope runs past its own
    expression. (e) A variant interpolates as its literal form: `${host.distro}` is `Debian(12)`,
    `Ubuntu("24.04")`, `Arch`. (f) `fmt` writes `assert cond else message` on one line, a condition
    too long broken before its operators with `else …` after the last operand, and drops parentheses
    around `is` that precedence does not need. The TextMate grammar colours `assert` and `is` as
    control keywords.
219. **`version(s)` makes a value compared as dpkg compares package versions** (user, 2026-12-13:
    a role that tells releases apart by listing them, `["20.04", "22.04", "24.04"].contains(r)`,
    goes stale with each release; `version(r) < version("24.10")` does not). (a) `version` is a
    free function of one `string`, by position (`E0267` otherwise), giving a value of the built-in
    scalar type `version`, which a parameter or result may declare. (b) The text is a Debian
    version, `[epoch:]upstream[-revision]`, read as dpkg reads one: the epoch is the text before
    the first `:`, decimal digits up to 2147483647; the revision is the text after the last `-`,
    letters, digits, `.`, `+` and `~`; the upstream version is what is between, letters, digits,
    `.`, `+`, `-`, `~` and `:`, and begins with a digit (a warning in dpkg, an error here). No part
    written may be empty, and no white space is trimmed. Text that is not a version is `E0292`,
    "`version` reads `1.0-`, which is not a Debian version: its revision, after the last `-`, is
    empty": at `fettle check` when the argument is a literal, otherwise when it is evaluated, where
    it stops that host's evaluation as `fail` does. (c) `<`, `<=`, `>`, `>=`, `==` and `!=` compare
    two versions as dpkg does (Debian Policy §5.6.12): the epochs as numbers, an absent one 0; then
    the upstream versions, then the revisions, an absent revision empty. Each part is read as
    alternating runs of non-digits, compared character by character with `~` first, then the end
    of the run, then letters in ASCII order, then every other character in ASCII order, and runs of
    digits, compared as numbers of any length, an empty run 0. So `1.0` equals `1.00`, `0:1.0` and
    `1.0-0`, and `1.` equals `1.0`, exactly as `dpkg --compare-versions` says. A version compares
    only with a version: with a `string` it is `E0203`. (d) The same equality holds wherever values
    are compared: `contains`, `unique`, a set. `sort` and `sortBy` order versions. (e) `${v}`,
    `toString` and every encoder write the text as it was given, `1.00` as `1.00`. (f) The
    TextMate grammar colours `version` as a built-in type where a type is written.
220. **A path's directory must exist, be declared, or be left to an earlier resource; the plan
    checks it** (user, 2026-12-12: no implicit `mkdir -p`, no `parents` option; 2026-12-13: a fresh
    host where a package makes the directory is not refused). A `file`, `directory`, `symlink`,
    `download` or `archive` to be created (op `Create`), and an `archive`'s `into` when it is
    missing and no `directory` declares it, needs its immediate directory to be (a) a `directory`
    of the host's graph not declared removed, or (b) a directory on the host (`[ -d ]`, so a link to
    a directory counts), or (c) left to the resources before it in the host's order that may make
    it and that the plan found still to apply or could not plan. Those that may make a directory
    fettle cannot see in advance are a `package`, a `command`, an `archive` (each runs commands), a
    `gitCheckout` at, under or above the directory (`git clone` makes the directories its path
    needs), a `user` whose home it is, `/home/<name>` unless `home` says otherwise, when `useradd`
    makes one, and a resource of a kind the program declares whose `makes` names the directory or
    one below it (decision 222); none declared absent. The host's order
    is the order apply follows (4.4, declaration order included), so `package "caddy"` declared
    before `file "/etc/caddy/Caddyfile"` needs no `directory "/etc/caddy"`; one declared after it
    leaves nothing to wait for, and neither does one already as declared, which will not run. A
    path left to them plans as usual with `(its directory <dir> is to be made by `package caddy`)`
    after its description, the likely ones among them named as decision 223 says, `or` between
    them, in the order they apply. Just before the path is made, apply checks each directory it
    awaits (`[ -d ]`), whichever of them made it; one still missing fails the path with `its
    directory <dir> does not exist, though <resources>, applied before it, was to make it`, naming
    them as the plan did, and the host stops there as on a timeout, every resource after it
    skipped and `apply` exiting 1, since nothing after it was planned with the directory missing.
    Otherwise the resource is an `x` line, "cannot be planned", naming the directory and the
    resource's `file:line:column`, with `declare it with directory "<dir>"`; `plan` exits 1 and
    `apply` does not apply that host, so a mistyped `/etc/cady` is caught before anything changes.
    A directory declared `present = false` anywhere above a path that is kept is an error even when
    the path exists, since applying would remove it; a directory declared as a `file`, `download` or
    `archive` is an error naming that declaration; a resource being removed, or whose path exists
    already, is not checked. A declared directory higher up does not stand for a missing one between
    it and the path. Ordering needed no change: 4.4's known relationship already puts a path after
    the nearest declared directory above it, which is its immediate directory whenever the check
    passes through a declaration. A missing grandparent is reported on the declared parent (whose
    own check fails or awaits it), not repeated on the child. `lineInFile` is outside the rule: it
    never creates its file, and a missing file is 148's error with its own deferral. `cron`'s file
    goes in `/etc/cron.d`, which the cron provider already requires. A declared `symlink` does not
    stand for a directory: a path under a link fettle creates in the same run is refused unless the
    link is already on the host and points at a directory. The errors are plan errors and carry no
    diagnostic code, as 148's.
221. **One line per resource, one probe for every directory.** Two paths in one missing directory
    give two `x` lines, each complete on its own, because a plan's errors are per resource and each
    is fixed by reading its own line; the summary counts both. The directories (the immediate
    directory of every path a resource may make, less `/`, `~`, and those a `directory` declares)
    are probed by one `for d in …` command added to the plan's existing batched round trip, and only
    when there is one to probe, so a graph whose every directory is declared probes as before. A
    probe of them that fails, or prints the wrong number of lines, makes the host's plan an error.
    The directories a path awaits are probed again at apply in one command just before the path,
    and only for a path that awaits one and still needs a change.
222. **A declared kind names the directories it makes with `makes`** (user, 2026-12-13: counting
    every resource of a declared kind as a possible maker put a `hostname` and a `sysctl` in a
    path's plan line). (a) A kind may set the part `makes`, at most once, a `[path]` over its
    parameters alone (not `probe`, as the plan reads it before any probe): `makes = [d]`,
    `makes = ["/etc/${name}"]`, `makes = [pathJoin(root, name)]`. Another type is `E0203`, a
    relative literal `E0220`, a second `makes` `E0235`. (b) A resource of the kind may make the
    directory D a path is created in when an entry of its `makes` is D or a directory below D,
    since the kind's author promises `mkdir -p` (which makes every directory on the way to the one
    it names); an entry above D does not count, since making `/srv/app` does not make
    `/srv/app/static`. A kind without `makes` makes no directory, so its resources are never named
    in a path's `(its directory … is to be made by …)`. (c) Each resource's `makes` is evaluated
    when the plan reaches it, every entry made absolute and normal; one that stops, or yields a
    relative path, leaves that resource unplanned with the reason (`its `makes` names `x`, which
    is not an absolute path`), and it then makes nothing. (d) A path awaiting a kind's resource is
    checked again at apply exactly as 220 says for any maker. (e) A kind's block holds only
    `part = value` lines and actions (a resource line there is the parse error `E0150`), never a
    resource of a built-in kind, so there is nothing inside a kind for the other makers' rules to
    count. The `package`, `command`, `archive`, `gitCheckout`
    and `user` rules of 220 are unchanged. No new diagnostic code was needed. A resource whose
    `makes` names the directory is always among those a plan names (decision 223).
223. **A plan names the likely makers of a missing directory** (user, 2026-12-13: on a fresh VPS a
    file in /etc/nginx/sites-available was said to be made by `package unzip` or `command swapfile`
    or … nine resources, of which only `package nginx` makes it). Of the resources 220 leaves a
    missing directory D to, the plan's `(its directory D is to be made by …)` and the failure at
    apply name only the likely ones, in the order they apply, `or` between them: (a) a `package` or
    `command` whose name or title, or an `archive` whose path's file name, names a component of D,
    being equal to it or the component followed by a digit, `-` or `.`; (b) a `gitCheckout`, a
    `user` and a resource of a declared kind, always, since each may make D only by its own path,
    home or `makes`. So `nginx` names /etc/nginx/sites-available, `fail2ban` /etc/fail2ban/jail.d,
    `postgresql` /etc/postgresql/16/main, and `php8.3-fpm`, `postgresql-16` and `nginx-extras`
    name /etc/php/8.3/fpm, /var/lib/postgresql and /etc/nginx/conf.d; `phpmyadmin` does not name
    /etc/php, nor `ngin` /etc/nginx, and comparison is case-sensitive. A name that only shares a
    meaning with the directory is not matched: `certbot` does not name /etc/letsencrypt. (c) When
    none is likely, every one is named when there are at most three, and otherwise the first and
    the last with how many there are: `(its directory /etc/letsencrypt/renewal-hooks/deploy is to be
    made by `package unzip` … `command certbot-app.example.com` (9 earlier resources))`. (d) Only
    the wording narrows: the path still awaits every resource 220 counts, apply's check just before
    it passes whichever of them made the directory, and a resource not named never turns a path
    that would be awaited into an error. A component rule (and not a guess at what a package
    installs) keeps the choice predictable from the plan line alone.
224. **The host key checked is of a type the known-hosts file records, as OpenSSH checks it.** A
    server with several host keys presents the one of the first type the client asks for; libssh2
    asks for ECDSA first, so a host `ssh` had recorded by its Ed25519 key was refused as unknown.
    Before the handshake fettle (through the `ssh` package) asks first for the types the
    known-hosts file in use lists for the host, matched as the check matches it (`[host]:port` or
    the host alone, plain or hashed), then for the rest in OpenSSH's default order: Ed25519, ECDSA,
    RSA signed with SHA-2. A host the file does not list, and so the key `fettle trust` and
    `--accept-new` record, is Ed25519 where the host has one, as `ssh` would record. A pinned
    `hostKey` reads no file and asks in the default order.
225. **`removes = "/path"` runs a command only while the path exists** (user, 2026-12-14; Ansible's
    `removes:`). It is `creates` turned over: the same absolute path (a relative literal is
    `E0220`), the same test (anything at the path, a dangling link included), probed in the batch
    probe as `removes=yes` or `removes=no`, so the plan shows `> command c /var/old exists` or no
    line at all. It is a guard under 46: it combines with `creates`, `unless` and `onlyIf`, every
    one of which must say run; it satisfies `E0222`; `always` beside it changes nothing; and the
    `run` action checks it before running. A command that empties a directory or migrates a file
    away names what it consumes, and the next apply finds nothing to do.
226. **`okStatus` and `failIfOutputHas` decide whether a command that ran succeeded** (user,
    2026-12-14; Ansible's `failed_when:`). `okStatus = [0, 1]` lists every exit status that is a
    success (`[0]` when not given; 0 is not implied, so `okStatus = [1]` makes 0 a failure);
    `failIfOutputHas = "ERROR"` fails the command when that text, matched as written, is in its
    standard output or its standard error, whatever its status. These are Ansible's two everyday
    uses (`result.rc not in [0, 1]`, `'ERROR' in result.stdout`); two plain fields, not a
    condition over a result, because the program is evaluated before anything runs and the runner
    applies the rule afterwards, and a declared rule reads in the plan's source as what it is. A
    status outside 0 to 255, an empty list (`E0293`) or an empty text (`E0294`) is refused at
    `fettle check` when written out, and makes the command unplannable when computed. The failure
    report says which rule failed: "exited with status 2, which `okStatus = [0, 1]` does not
    accept" with the last lines of standard error, or "its output holds `ERROR`
    (`failIfOutputHas`)" with the lines that hold it; a step handling a secret shows neither
    (`(not shown: the step handles a secret)`), as any failing step. A signal is always a failure.
    They apply to the command and to its `run` action alike (the action's guards, saying no, end
    the script with the first status `okStatus` lists, so a skipped action is a success), and not
    to `unless` and `onlyIf`, whose status is their answer and whose output is ignored: a guard
    that needs another reading is written as its own test (`unless = sh"… | grep -q ready"`).
227. **Interpolation follows Scala's rules: `$name` where it can, `${…}` where it must** (user,
    2026-12-14: "templates should use `$name` when possible, but ${...} when necessary - less
    clutter"). In every interpolating form — `"…"`, `"""…"""`, `sh"…"`, `cmd"…"` and their
    `"""…"""` forms, and a template's text — (a) `$name` interpolates the name, the longest run of
    name characters after the `$` (a letter or `_`, then letters, digits and `_`), so `$a1` is one
    name; what follows is text, so `$name/x`, `$name-x` and `$name.conf` interpolate only `name`, and
    a field needs `${site.domain}`. A keyword after the `$` (`$if`, `$true`) is E0118, since it is no
    name. (b) `${expr}` interpolates any expression, as before. (c) `$$` writes one `$`, before
    anything (`$$HOME`, `$${x}`, a `$$` at the end); a template's old `$${` escape is this rule's
    case. (d) Any other `$` — before a digit, `?`, `(`, a space, a quote or the end of the text — is
    E0118, "a `$` must begin `$name` or `${…}`", whose help is "write `$$` for a `$` that is text":
    a shell's `$1` or `$?`, or nginx's `$host`, written by habit would otherwise vanish or become an
    unknown name silently, and Scala refuses it the same way. (e) `\$` is no escape (E0112, its help
    `$$`), so a `$` has one spelling. A `$name` naming nothing is the checker's unknown name (in a
    template, checked against its `@params` and module), and a `$name` holding a secret is refused
    as `${name}` is (E0209, E0210): the two are one interpolation, and the tree does not tell them
    apart. (f) `fmt` writes an interpolation that is a plain name as `$name` wherever no name
    character follows it, so `"${x}/y"` becomes `"$x/y"` but `"${x}y"`, `"${x.f}"` and `"${f(x)}"`
    stay; it writes a `$` of text as `$$`. A vault's plaintext writes a `$` in a secret as `$$` too.
    Inside `cmd"…"` single quotes a `$` is `$$` as well (`cmd"echo '$$HOME'"`), and `$name` there
    interpolates, joining the quoted word. The TextMate grammars colour `$name` as
    `variable.other.interpolated`, `$$` as an escape and a stray `$` as `invalid.illegal`.
228. **`upgrade "safe"` and `upgrade "full"` keep a host's installed packages upgraded** (user,
    2026-12-14; Ansible's `apt: upgrade=yes` and `upgrade=dist`, `dnf: name='*' state=latest`). One
    built-in kind whose title is its mode, so the everyday form is one line: `safe` removes nothing
    (`apt-get upgrade`, `dnf upgrade --setopt=obsoletes=False <names>`, `apk upgrade`), dnf being
    given the names the probe found to upgrade, as a `dnf upgrade` that names none replaces
    obsoleted packages whatever `obsoletes` is set to; `full` lets the
    manager install, replace and remove what the upgrade needs (`apt-get dist-upgrade`, `dnf
    upgrade --setopt=obsoletes=True --allowerasing`, `apk upgrade --available`). Any other title
    written out is `E0295` at `fettle check`; a computed one makes the resource unplannable in the
    same words. The manager is the host's, as for `package` (`managerFor`); apt runs with
    `DEBIAN_FRONTEND=noninteractive` and `--force-confdef --force-confold`. The probe simulates the
    upgrade (`apt-get -s`, `dnf check-update` with rpm's installed versions, its exit status 100
    read as "upgrades exist", `apk upgrade --simulate`) in POSIX `sh` and `awk`, and the plan lists
    each package under the resource (`~ name old -> new`, `+ name version`, `- name version`);
    nothing pending is no change. The index is shared with `package`: refreshed at most once a run
    by whichever applies first, when older than the resource's `refresh` (1 h), and dnf never. Like
    a package it comes after every `aptRepository`; next to packages the program's order holds,
    since either order is a sensible intent (upgrade, then install the newest; or install, then
    upgrade everything). Its `timeout` defaults to 1 h, not 10 min: a package manager cut off
    midway leaves its work half done.
229. **A probe whose program is not installed yet waits for what may install it** (found
    2026-12-14: on a fresh Debian 13, where ufw is not preinstalled, `package "ufw"` planned to
    install while every `ufwAllow` after it was "cannot be planned", so the example could not
    converge the host in one run, as Ansible does). (a) A probe the program writes that exits 126
    or 127, the shell's "not executable" and "not found", is a declared kind's `probe` (204) or a
    `command`'s `unless` or `onlyIf` (226). Where a `package`, `command` or `archive`, none
    declared absent, comes before the resource in the order apply follows (4.4, declaration order
    included, as 148 and 220 count) and the plan found it still to apply or could not plan it, the
    resource plans as a change with `(ufw is not installed yet)`, a kind's resource as `~ ufwAllow
    OpenSSH (ufw is not installed yet)` and a command as `> command c (ufw is not installed yet)`,
    the words of 173's `(git is not installed yet)` and 83's `(no such file yet)`. The program named
    is the one the shell's error names (`sh: 1: ufw: not found`, `bash: line 1: ufw: command not
    found`), else the program of a `cmd(…)`, else `(its program is not installed yet)` for shell
    text whose error says nothing fettle reads. (b) At apply the resource is probed again once the
    host has changed, as every resource is, and is then judged as any other: `ok` decides a kind's
    resource and the guard decides a command. A probe that still cannot run fails it in the plan's
    error words (`its probe could not be run (status 127): …`, ``the `unless` command could not be
    run (status 127): …``), and its step refuses the same way should the host not have changed, so
    neither an `apply` nor a guarded command ever runs over a probe that did not run. (c) With
    nothing before it still to apply, the resource cannot be planned, as before: a mistyped program
    is caught by `plan`. (d) Only 126 and 127 defer. Any other status is the kind's own to read
    (204) and a guard's answer (226), so treating it as "not installed" would hide a real answer;
    a probe written as a pipe (`sh"ufw status | sed …"`) exits with its last program's status and
    hides a missing first one, so a probe runs its program directly (`cmd"ufw status"`) and reads
    the output in fettle, as the example's `ufwStatus` does. (e) The installers are a `package`, a
    `command` and an `archive`, the resources that run programs fettle cannot see into and so may
    put a program on the host; a `file`, `download`, `gitCheckout`, `user`, a declared kind's
    resource and the rest do not count, so a `sysctl` declared earlier never stands for ufw. Any
    package counts, as for 173's git, since a program's package is often named otherwise. (f) No
    `needs` part names a kind's program: the order already says which installer comes first, and an
    `after = package "ufw"` is the way to put one before a resource declared ahead of it, so a
    second spelling of `after` would add nothing; the frequent form, the package declared above
    the resource, needs nothing written. Built-in kinds whose probes need a program keep their own
    rules: `gitCheckout` (173), `cron` and `archive` probe with `command -v` and note a missing
    tool themselves, and `service` plans `(not installed yet)`. No diagnostic code: these are plan
    outcomes, as 148's. (g) A resource orders nothing by what it may install, so one that fails
    skips only what depends on it (4.4), and a deferred resource after it is still probed and goes
    on if what it needs is there after all. When that is still missing, the resource fails naming
    the supplier that failed or was skipped in this run: ``ufw is not installed, and `package ufw`
    failed``. One rule (`engine/supply.avin`) serves every kind that leaves something to an earlier
    resource: a program (here, 173's git, `archive`'s tools, `cron`, a `waitFor`'s), a service, a
    user, a file to edit (148), a kernel setting, zone or locale data, a package's repository (232)
    and a path's directory (220). Those blamed are the resources before it that may supply what is
    missing, by the kind's own rule; where one is the likely supplier by its name (`package ufw`
    for `ufw`, `package nginx` for a file under `/etc/nginx`), only that one, so nothing else is
    blamed when it applied. Failed ones are named before skipped ones, and of more than three the
    first and the last. A kind whose step finds the lack (`service`, `cron`, `archive`, a package
    whose index is refreshed first) keeps the command and its error output below the reason, and is
    given it only if a probe after the failure still finds the lack; every other failure keeps its
    own words.
230. **The apply reports a reboot the host needs, and reboots only where the program says so.** A
    provider may give notes of a resource that ended as declared (`Provider.notes`), from the probe
    that found it so; the apply's ending prints each as `note: <host> <resource>: <text>`, after the
    failures, and a note changes no count and no exit status. `upgrade` notes a required reboot whether or not it
    had anything to do: `/var/run/reboot-required` on Debian and Ubuntu (naming the packages of
    `reboot-required.pkgs`), `needs-restarting -r` exiting 1 on the RHEL family where it is
    installed, and on Alpine a running kernel whose `/lib/modules` directory is gone. The reboot
    itself is the operator's, or a `reboot` resource's (255); an `upgrade` alone never makes one.
231. **A package manager's lock held by another process is waited for, for half the resource's
    `timeout`** (2026-12-14; Ansible's `lock_timeout`). On a freshly booted Ubuntu,
    unattended-upgrades holds the dpkg lock for minutes, and an install that does not wait fails at
    once (`Could not get lock /var/lib/dpkg/lock-frontend`). Every command that takes the lock is
    built in one place (`managerCommand`) with the wait: apt's `-o DPkg::Lock::Timeout=<s>` on
    `install`, `remove` and `update` (apt 2.x's `update` takes the frontend lock too; older apt
    ignores the option, and apt 1.9.11 and later — Debian 11, Ubuntu 20.04 — honour it), apk's
    `--wait <s>` on `add`, `del` and `update` (apk 2 and 3), and nothing for dnf, which waits for
    its own lock without a limit. The probes take no lock (`dpkg-query`, `apt-cache policy`,
    `apk version`, `rpm -q`). The wait is half the resource's `timeout` in seconds, at least one:
    five minutes under the default ten, longer than Ansible's 60 s because a first boot's upgrades
    take minutes, and short enough that a lock still held fails with the manager's own message
    before the timeout ends, with the other half left for the change. No field of its own: the
    frequent form writes nothing, and `timeout = 30m` waits 15 minutes. Packages that install
    together wait for half their largest `timeout`, the one the engine gives the batch; an
    `aptRepository`'s refresh waits for half its own. An `upgrade`'s refresh and its upgrade wait for
    half its `timeout` too, which defaults to an hour: 30 minutes, the time an upgrade of a freshly
    booted host may queue behind unattended-upgrades. `--host-timeout` still bounds the whole host,
    the wait included.
232. **A package the host's repositories do not hold cannot be planned, unless something before it
    may still add it** (found 2026-12-14: on Fedora 44, `package "epel-release"` planned as an
    install and failed at apply with dnf's "No match for argument"). (a) The probe, still POSIX `sh`
    and `awk` taking no lock, lists the versions the repositories hold as `version:<name>=<v>`: apt
    from `apt-cache policy`'s version table, apk from `apk policy` (a version whose only source is
    `lib/apk/db/installed` is not held), dnf from a second `repoquery` run only when a package of
    the host pins an exact version that is not installed (251). (b) A package to install, by name or `latest`, with no candidate
    (apt, dnf) or no version held (apk) is `x` with ``there is no package `epel-release` in the
    host's repositories``; on apt a name with a `Candidate: (none)`, a virtual package, says ``package
    `mta` has no version to install in the host's repositories (a virtual package is installed by
    the name of a package that provides it)``, since apt installs no version of it. (c) An exact
    `version` none of whose held versions matches — equal, or for dnf the version without its
    release, as `sameVersion` matches an installed one — is ``there is no version `2.6.0` of package
    `caddy` in the host's repositories``, whether the package is installed (no downgrade to it) or
    not; the candidate counts as held where no list was printed. (d) The exception is 229's order
    rule: where an `aptRepository`, a `package` or a `command`, none declared absent, or a `file`,
    `download`, `lineInFile` or `blockInFile` whose path is under `/etc/apt/`, `/etc/yum.repos.d/`
    or `/etc/apk/repositories` comes before the package in the order apply follows and the plan
    found it still to apply or could not plan it, the package plans its change with `(not in the
    repositories yet)`. Such a plan waits (`Delta.waits`): the engine ends a batch of packages before
    it, so it never installs in one transaction with the `epel-release` that adds its repository,
    and is probed again once what came before it has applied, as every resource is; it is then
    judged as any other, so a package still missing fails with (b)'s or (c)'s words. (e) The probe of
    apt and apk reads the local index. When the install will refresh it first — older than
    `refresh` and not yet refreshed this run — a package it lacks plans with `(not in the index
    yet; it is refreshed first)` and joins its batch, and the manager has the last word after the
    refresh; a fresh index, or one this run refreshed already, is trusted. dnf fetches its own
    metadata and is always trusted. (f) At apply, once a resource of (d)'s kinds other than an
    `aptRepository` (which refreshes the index itself) has changed since the index was last
    refreshed, a package apt or apk lacks plans as (e) says and its install refreshes the index
    first, so a package such as a vendor's `*-archive-keyring`, whose sources file needs a refresh,
    is followed by one. (g) A package declared absent is never looked for. No diagnostic code: these
    are plan outcomes, as 148's and 229's.
233. **A trigger orders only its action, not the resource's state** (user, 2026-12-14, found writing
    a RHEL example: packages there do not start their services, so nginx must run before `certbot
    --webroot`, and reload once the site's configuration written after the certificate changes).
    (a) `on a, b -> action` adds no ordering edge. The resource's declared state (`running`,
    `enabled`, its fields) applies where 4.4 puts it, and the action runs once, right after the last
    of its sources and the resource itself in that order, only if a source changed, as an Ansible
    handler runs. A source that failed or was skipped skips the action (`skipped` with the source
    named, and the ending's `skipped: web1 service nginx: reload: `file …` did not apply; it stays
    pending`); its pending record, written before the source's change, keeps it for the next run. A
    resource that failed, or a run stopped (a timeout, `--stop-on-failure`), runs no action. A failed
    action fails its resource, which skips what depends on it and is still to apply. (b) Actions of
    one resource one of which does the other's work (a `restart` and a `reload`, a `restart` and a
    `start`) run as one, after the last source of any of them; a pending action no trigger names runs
    right after its resource (39). An action whose resource itself changes after every source that
    changed, by a change that does the action's work, does not run as well, and is cleared from the
    record: a service the run starts reads its new configuration as it starts (no `restart` after
    the start), and a declared kind's `apply` that is the very command of the action (a container's
    `apply` and its `action recreate`, both its `replace`) remakes the resource once. A source that
    changes after the resource still runs the action. (c) The plan shows each action at that place, in today's words,
    `> service nginx  reload (file /etc/nginx/conf.d/a.conf)`, so a deferred one follows its last
    source's line. `fettle graph` lists no edge for a trigger; its `triggers:` line names where the
    action runs when that is not its resource: `file /etc/nginx/conf.d/a.conf -> service nginx
    reload; runs after `file /etc/nginx/conf.d/a.conf``. `--parallel` is unchanged: it spreads
    hosts, and one host's resources and actions run in this one order. (d) A source of `on` may be a
    value bound after the `on`: a bare name that means nothing where it stands is looked for among
    the values the block holding the resource binds after it, then those of each block around it,
    out to the role's (or kind's) body; the first block that binds it gives it its meaning, which the
    checker then checks as a source (`E0213` for one that is not a resource). A name bound nowhere
    on that path — in another role, inside a later `if` or `for` block, or nowhere — is `E0201`,
    its help the names in scope at the `on`. An expression other than a bare name (a field
    of a record) is evaluated where it stands. A value used only by such a trigger is used, so no
    `W0216`. (e) A trigger whose sources hold the resource it runs on, which a later name makes
    writable (`val web = service "nginx"` with `on web -> reload`, or a second declaration of the
    same identity naming the first), is `E0405`, ``service nginx` triggers its own `reload``. (f) No
    ordering cycle runs through a trigger, so `after web` on the certificate above, where `web` is
    the triggered service, orders it after the service with no `E0402`; an `after` cycle among the
    sources is `E0402`, the trigger no part of it. A removed source is removed with the other
    removals (135) and its action follows it. Sections 4.4 and 4.6 and decisions 12, 39, 135 and 168
    say the same.
234. **On dnf a name another package provides is that package** (found 2026-12-14: on Fedora 41,
    `dnf install dnf-automatic` installs `dnf5-plugin-automatic`, which provides the name, and
    `rpm -q dnf-automatic` kept saying "not installed", so the apply ended "did not converge").
    (a) The dnf probe asks `rpm -q --whatprovides <name>` of each name, one at a time: a package
    provides its own name, so the one query answers plain and provided names alike. It prints
    `installed:<name>=installed <version>` under the name asked, and `provider:<name>=<package>`
    for the package found (the first, where several provide it). The candidate and the held
    versions (232) are likewise what `dnf repoquery --whatprovides` finds (251), printed under the
    name asked, so a provided name is never planned as missing. (b) `version = "latest"` compares the providing
    package's installed version with its candidate, and `dnf upgrade <name>` is handed the name as
    declared. An exact `version` is compared with the providing package's installed version; an
    install of a provided name at an exact version is passed to dnf as `name-version`, which dnf
    resolves only for a real package name, so dnf's own error is the outcome there. (c) `present =
    false` on a provided name hands `dnf remove` the name of the package that provides it, as dnf5
    removes nothing by a provided name; the plan's summary names that package (``remove 5.2.1-1.fc41 (`dnf-automatic` is
    provided by `dnf5-plugin-automatic`, which is removed)``), so the removal of a package under
    another name is never a surprise. A plain name's summary is unchanged. apt and apk are as
    before: apt's virtual packages keep 232's message.
235. **Polling: `retries` and `delay` on every resource, and the kind `waitFor`** (2026-12-14;
    Ansible's `retries`/`delay`/`until`, `wait_for` and `uri`). (a) Every kind, built-in or declared,
    has `retries` (an `int`, `0`) and `delay` (a `duration`, `5s`, Ansible's default) beside
    `timeout`, so one rule covers them all and a declared kind's parameter may not take either name
    (`E0280`). A change whose try fails is tried again after `delay`, up to `retries` more times:
    the resource is probed again first, so a try that failed but left it as declared counts as
    changed with no further try, and one that still differs gets fresh steps from the new probe.
    The same holds for an action a trigger runs (233), which is run again whole. Resources applied
    together (packages in one transaction) are tried together, with the largest `retries` and
    `delay` among them. (b) `timeout` bounds each try, not their sum: a try that runs past it is
    never tried again, as the session it was cut off in cannot be trusted (124), nor is a failure
    that stops the host; `--host-timeout` bounds the whole. (c) The plan says nothing of retries.
    The apply prints a line for each try that failed before another, `web1  retry   command
    migrate: try 1 of 4 failed (a command failed, exited with status 1); again in 5s`, and a
    change that fails at last reports the last try's error, its reason ending `(tried 4 times)`.
    (d) No `until`: Ansible's mostly tests a registered result, which fettle does not have; a
    command whose success is another program's answer runs it as its last step (`run =
    sh"migrate && check"`) or reads its own output (`failIfOutputHas`, 226), and waiting for a
    condition is a `waitFor` after the command. (e) **`waitFor` is titled by what it waits for**,
    so the frequent forms are one line: `waitFor "port 5432"` (a TCP port that takes a connection,
    at `address`, `127.0.0.1` when not given), `waitFor "http://localhost:8000/health"` (an `http`
    or `https` URL answering with a 2xx status, or `status`) and `waitFor "/run/app.sock"` (an
    absolute path that exists); `contains = "ok"` asks a URL's body or a path's file to hold that
    text, matched as written, as 226's is. The title is also the identity, so two waits differ by
    what they wait for, and a field-per-form spelling (`port = 5432`) would have needed a title
    that says nothing. `timeout` is how long it waits in all (`5m` when not given, Ansible's 300
    s) and `delay` how long between probes (`1s`). (f) Its probe is POSIX `sh`. A port is
    connected to with `bash`'s `/dev/tcp`; on a host without `bash` (BusyBox), a loopback address
    is found listening in `/proc/net/tcp` and `/proc/net/tcp6` by `awk`; else `nc -z`; `timeout 5`
    bounds a connection where the host has `timeout`. A URL is fetched with `curl`, else `wget`
    (as `download`'s), following redirects, ten seconds at most. (g) A condition that holds is in
    sync; one that does not plans `~ waitFor port 5432 (wait up to 5m)`, counted apart in the
    summary (`1 condition to wait for.`), never as a change. At apply it is probed again, as every
    resource is once the host has changed, so a wait behind a service that starts before it
    (decision 229's order) usually holds at once; otherwise it is probed every `delay` until it
    holds, the outcome `waited`, which counts as no change, or until `timeout` has passed, the
    failure saying what the last probe saw (`it did not hold within 5m: nothing took a connection
    on 127.0.0.1 port 5432`, `status 503`, `no answer: curl: (7) …`, `no such path`). A failed
    wait stops the host, as what follows a `waitFor` comes after it to find the condition met.
    (h) A host with nothing to test the condition with (no `curl` or `wget`; no `bash`,
    `/proc/net/tcp` or `nc`) cannot be planned, unless a resource before it may install one, as
    229 says: it plans `(curl or wget is not installed yet; wait up to 5m)` and is judged at apply.
    (i) Diagnostics, checked where written out and, computed, at plan in the same words: `E0296`
    a title that is not `port <1–65535>`, an `http(s)` URL or an absolute path; `E0297` a field
    the form does not read (`address` without a port, `status` without a URL, `contains` with a
    port) and `retries` on a `waitFor`, which waits until its `timeout` instead; `E0298` a
    negative `retries` on any resource, a `status` outside 100–599, an empty or multi-line
    `contains` and an `address` that is empty or holds a space. A `waitFor` has no `present`.
236. **The host's base settings are built-in kinds: `sysctl`, `hostname`, `timezone` and `mount`**
    (2026-12-14; Ansible's `sysctl`, `hostname`, `timezone` and `mount`, which every base and
    hardening role uses). (a) Each is titled by what it sets, so the frequent forms are one line
    or two: `sysctl "net.ipv4.ip_forward"` with `value = "1"`, `hostname "web1"`, `timezone
    "Europe/Paris"`, and `mount "/data"` with `src = "/dev/vdb"` and `fstype = "ext4"`. A program's
    own `kind` may not take any of these names (`E0276`, as for every built-in kind): one name is
    one kind, and a kind that shadowed a built-in would change what every role of the program
    means; the example's own `sysctl` and `hostname` kinds are gone, replaced by these. (b)
    **`sysctl`**: the key written with dots (`E0299` otherwise, the slash form `net/ipv4/…`
    refused, a `/` inside a word standing for a dot of a name, `eth0/100`), `value` a string (a
    setting may hold several values, `"4096 87380 6291456"`, compared with single spaces), needed
    unless `present = false`. The running value is the file under `/proc/sys` the key names, read
    and written as `sysctl -n` and `sysctl -w` do, so no `sysctl` program is needed (minimal
    Debian images lack procps). The boot value is one drop-in per key,
    `/etc/sysctl.d/99-fettle-<key>.conf` (a slash of the key a dot), holding a comment and `key =
    value`: one file a key is removed whole and never edits another's, and `99-` comes after the
    distribution's own files. The running value is written first, so one the kernel refuses is
    never kept for the boot. `present = false` removes the drop-in and leaves the running value,
    as there is no value to go back to. A key the running kernel lacks cannot be planned unless a
    `package`, `command` or `archive` before it may still load it (229): `(not in the running
    kernel yet)`. (c) **`hostname`**: a host name of labels of letters, digits and `-`, at most
    64 characters (`E0300`). It sets the running name (`/proc/sys/kernel/hostname`) and
    `/etc/hostname`, with `hostnamectl set-hostname` on systemd; elsewhere, and where
    `/etc/hostname` is a mount point (a container's, which systemd fails to replace with
    `Device or resource busy`), the file is written in place and `hostname` sets the running
    name. `/etc/hosts` is not touched, as Ansible's module leaves it: a `lineInFile` declares the
    line, as the example does. The fact `host.hostname` keeps the name the run connected to. (d)
    **`timezone`**: a zone's name, words of letters, digits and `_-+` joined by slashes (`E0301`).
    `/etc/localtime` becomes a link to `/usr/share/zoneinfo/<zone>`, by `timedatectl
    set-timezone` on systemd (the RHEL family included) and by `ln -sf` elsewhere (Alpine), and
    Debian's `/etc/timezone` is written where the host has one. A link naming the zone, or a copy
    of its file (Alpine's `setup-timezone` may copy), is in sync. A zone the data does not hold
    cannot be planned; with no zone data at all (Alpine's images lack `tzdata`) it plans
    `(tzdata is not installed yet)` where a resource before it may install it (229), else cannot
    be planned and names the package. (e) **`mount`**: titled by its mount point, with `src`,
    `fstype` (both needed unless `present = false`), `options` (`defaults`), `dump` and `passno`
    (`0`), and two booleans for Ansible's four states: `mounted` (`true`) and `present` (`true`).
    Ansible's `mounted` is the default; its `unmounted` is `mounted = false`, which keeps the line;
    its `absent` is `present = false`, which removes the line and unmounts (`mounted = true` with
    it is `E0302`). Its `present`, a line whose mount state is left alone, has no spelling, as
    every field of a resource declares a state. The line is `src path fstype options dump passno`;
    every uncommented line mounting at the path is replaced by it and the other lines are kept in
    their order, the file replaced whole. Mounting makes the mount point (`mkdir -p`, so a path
    below it may leave its directory to the mount, 220); nothing is ever formatted. A mounted
    line whose `src` or `fstype` changes is unmounted and mounted again, one whose `options`
    change is remounted (`mount -o remount`). A path declared on the mounted file system, a
    directory at the mount point, and a mount below it come after the mount (the edge `it is on
    the file system mounted there`). The mount point and the words of the line hold no white
    space, `#` or `\`, which fstab would need escaped, and `dump` and `passno` are not negative
    (`E0302`). Swap has no mount point and is a `lineInFile` of `/etc/fstab`. (f) Every probe is
    POSIX `sh` with `awk`, `head`, `cmp` and `readlink`, as BusyBox has them, reads only and takes
    no lock. Codes are checked where written out and, computed, at plan in the same words. (g)
    `locale` is not among them: it is a mechanism of each family (Debian's `/etc/locale.gen` and
    `locale-gen`, Ubuntu's `locale-gen <name>`, RHEL's `localectl` and a langpack package), and
    Alpine's musl has no locales to generate, so it is decided on its own (240).
237. **A kind's block holds `val`s, and a value may start on the line after `=`** (user,
    2026-12-14). (a) `val pattern = value` in a `kind`'s block names a value for the parts and
    actions written after it, worked out for each resource as the parts are, the parameters in
    its scope: `val change = if allowed then "--add-service=$name" else "--remove-service=$name"`,
    then `apply = sh"firewall-cmd $change"`. It is seen only by the lines after it, so the block
    reads top to bottom; one used above it is `E0305`, which says to move it. (b) A `val` may read
    `probe`, the probe's result, as `ok` does: a value computed once from the output serves `ok`,
    `apply` and `show`. Such a `val`, and one reading another such, is a reader of the result;
    `probe`, `makes` and the actions run without a result (before the probe, at plan before any
    probe, and whatever the probe found), so a reader named in one of them is `E0304`, which says
    why, rather than an unknown name. The evaluator works out a line's `val`s in order, leaving
    out the readers where there is no result. A reader may stand above `probe`: where it is
    written does not change when it can run. (c) As every binding, a `val` shadows nothing: a
    parameter, `probe`, another `val` or a name the module sees is `E0246`. It takes no part's
    name either (`ok`, `show`, `makes`: `E0303`), as `ok = ok` would read as a part reading
    itself; `apply` is a keyword. One never used is the warning `W0216`. (d) A `fn` in a kind's
    block is left out: a module's function serves every kind in it, and nothing needs one scoped
    to a kind. (e) **A value on the line after `=`**: wherever a value follows `=` (a resource's
    field, a group's, host's or `connect`'s setting, a kind's part or action, a `val` in a role,
    a kind or at the top of a module, a function's body), a line ending at the `=` takes the
    value alone in the block indented under it, where it may itself run over lines as any value
    may. A `val` bound to a role call keeps its `after` there. Nothing indented under the `=` is
    `E0150` (`expected an indented block`). A parameter's default needs nothing new: inside the
    brackets a line end is white space. (f) **An `if` over lines**: `if c then a` with `else b` on
    the line under it, lined up with the `if`; or `if c` with its branch in the block under it,
    then `else` with its own; `else if` chains in either form, and the forms mix. An `else` that is
    not lined up with its `if` is an error. (g) **`fettle fmt`** writes a value after its `=`
    wherever it fits. An `if` after `=` that does not fit, or whose branch holds `"""…"""` text
    over lines, goes under the `=`: `if c then a` and `else b` lines where each fits and holds no
    line end, else every branch in a block. A function's body that does not fit after its header
    goes alone on the line under it where it fits there whole. A chain of two or more method calls
    that does not fit breaks before every call after the first, one call a continued line, the
    fields read after a call staying with it (`.map(f).length`), rather than breaking the first
    call's arguments and hanging the rest. A method call on a bracketed value that breaks (a list,
    a map, a call) follows its closing bracket, `].flatten()`, not a line of its own. A comparison
    whose left operand is a comparison keeps its parentheses (`(probe.exit == 0) == allowed`), as
    it reads as a chain otherwise.

238. **Regular expressions: `re"…"`, and the string functions `matches`, `find`, `findAll`,
    `groups` and `replaceAll`** (2026-12-14; Jinja's `regex_replace`, `regex_search`,
    `regex_findall` and the `match` and `search` tests, which roles use to trim a `v` off a
    version or take its major number out). (a) **The dialect is Avin's `avin.regex`**, run where
    evaluation runs, on the control machine: backtracking, leftmost-first, Java's syntax (`\d`,
    `\w`, `\s`, `\b`, classes and their intersections, lazy and possessive repetition, lookaround,
    back references, named groups, inline flags such as `(?i)`), matching characters, not bytes;
    `\w` and `\d` are ASCII unless `(?U)` makes them Unicode's, and `\p{L}` is a Unicode
    category. (b) **`re"…"` writes a pattern as the regex reads it.** In a plain string a regex
    needs every backslash doubled and every end anchor written `$$` (`"^v\\d+$$"`, as `\d` is not
    a string escape and `$` begins an interpolation), which is the commonest form made the most
    awkward to type. In `re"…"` a backslash and the character after it are kept as written, `\"`
    among them, so `re"^v\d+\.\d+$"` is the pattern; `$name`, `${expr}` and `$$` are as in every
    string, and any other `$` is the regex's own. An interpolation is matched literally, whatever
    characters its value holds (`re"^$user:"` finds the name `a.b` and not `axb`), as a value
    spliced into a pattern unquoted is a classic mistake; it adds no group. A `re"…"` holds one
    line (`re"""` is `E0119`). (c) **A `re"…"` is a `regex`, a type of its own**, not a `string`:
    it cannot be interpolated or passed where a string is wanted, so `s.contains(re"\d")` is
    refused instead of looking for the text `\d`, and the checker knows its number of groups, a
    `val` holding one included. Where the pattern is only known at evaluation (a role's
    parameter, a var), a function takes a `string` as its pattern too; a string literal there is
    compiled at `check` all the same. (d) **The functions are methods of the searched string**,
    beside `contains` and `replace`: `s.matches(p)` is true where `p` matches **anywhere** in `s`,
    as grep, awk, Python's `re.search`, Ansible's `search` test and `lineInFile`'s `replaces` all
    read a pattern, so one rule covers every pattern of a program and `^…$` asks for the whole
    string (Jinja's `match`, anchored at the start, is `^…`). `s.find(p)` answers the first match
    as a `string?`; `s.findAll(p)` every match, left to right, not overlapping, as a `[string]`,
    an empty match counting between characters. (e) **`s.groups(p)` takes groups out**, typed by
    the pattern: with one group it answers that group's `string?`, with several a tuple
    `(string, …)?` taken apart by `match` (`(major, minor) -> …`), since fettle has no indexing to
    take the n-th element of a list; a group that took no part is `""`. A pattern with no group is
    `E0327` (`find` answers the whole match), and one in a `string`, whose groups `check` cannot
    count, is `E0326`. (f) **`s.replaceAll(p, r)` with `r` a string writes `r` as it is**: no
    `$1` references, since `$` already interpolates in fettle text and `"$$1"` would be the only
    way to write one, the doubled `$` meaning two different things a line apart. Groups reach the
    replacement as the parameters of a function written in place, the same lambda the collection
    functions take: `v.replaceAll(re"(\d+)\.(\d+)", (major, minor) -> "$minor.$major")`, one
    parameter for each group, in order, or one for the whole match where the pattern has no group
    (`d -> "<$d>"`); any other count is `E0328`, and a pattern in a `string` is `E0326` here too.
    A named group `(?<n>…)` is a group like any other: the parameter names it. There is no
    `replaceFirst`; an anchored or more specific pattern says which match. (g) A pattern that is
    not a regex is `E0325`, naming it as written with the regex library's reason (`` `(ab` is not
    a valid regex: Unclosed group near index 3 ``): at `check` for a `re"…"` and for a string
    literal, at evaluation for a computed pattern, an error for that host at the call. A search
    that backtracks past Avin's step budget (exponential patterns such as `(a|aa)+c\1`) is
    `E0329` at evaluation, never a hang. A wrong argument is `E0267`, and `regex_replace`,
    `regex_search`, `regex_findall`, `match` and `search` are named in `E0202`'s hint. (h)
    **`lineInFile`'s `replaces` is POSIX ERE, run by `awk` on the host**, a different engine
    (it stays there, and `replaceInFile`'s pattern is Avin's, decision 239). The two agree
    on the everyday core: literal text, `.`, `*`, `+`, `?`, `{n,m}`, bracket classes, `^`, `$`,
    `|` and groups. Only `re"…"` has `\d`, `\w`, `\s`, `\b`, lazy repetition, lookaround and back
    references; only ERE has `[[:digit:]]` (Avin writes `\p{Digit}`); and ERE takes the
    leftmost-longest match where Avin takes the leftmost-first, which differs only for
    alternatives one of which is a prefix of another.
239. **Editing part of a file the way Ansible's `lineinfile` and `replace` do: a line's place, and
    the kind `replaceInFile`** (2026-12-14). (a) **A `lineInFile` takes `insertAfter`,
    `insertBefore` and `atStart`**, a `blockInFile`'s placement word for word (159): a line it adds
    goes after the last line matching `insertAfter`, before the last line matching `insertBefore`,
    at the start with `atStart = true`, and otherwise, or when no line matches, at the end; at most
    one of them (`E0262`; computed ones when the host is planned), each pattern the host's ERE
    matched against whole lines (`E0256`, compiled by the host's `awk` before the file is read, a
    refusal naming its field). A placement only places a line that is added: a line already in
    the file, or a line `replaces` matches, stays where it is, and an absent line ignores it. The
    one `awk` program still reports and writes; with a placement the writing program holds the
    file's lines until its end, since only then is it known that the line is added. The record of
    a line added becomes `+<after>`, the line it goes after (0 for the start), the hunk showing
    it there. Ansible's `insertbefore: BOF` is `atStart`, and its `insertafter: EOF` the default.
    (b) **Ansible's `lineinfile` with `backrefs: true` is a `replaceInFile`, not a field of
    `lineInFile`.** A back reference needs the text of a group, and POSIX `awk` reports only where
    a whole match begins and ends (`match`'s `RSTART` and `RLENGTH`); `gensub` is gawk's alone,
    and mawk, Debian's default, and BusyBox lack it. Taking groups from `sed -E` on the host would
    match with one engine and expand with another, mawk's and glibc's on Debian, which disagree at
    the edges, and would cap the groups at nine. And 238 (f) already says how fettle writes a
    replacement with groups: a function, one parameter per group, never `$1`, which `$`
    interpolation makes ambiguous, nor `\1`, a string escape. Such a function can only run where
    the matched text is, the control machine, so the pattern is Avin's regex there. A `lineInFile`
    keeps one dialect for its fields, and backrefs' everyday use reads naturally as a replacement:
    `pattern = re"^(\s*)#?PermitRootLogin .*$"` and `replacement = indent ->
    "${indent}PermitRootLogin no"`, a file where nothing matches left as it is, as `backrefs`
    leaves it. Where Ansible replaces only the last matching line, a `replaceInFile` replaces
    every match; as 238 (f) says of `replaceAll`, an anchored or more specific pattern says which.
    (c) **`replaceInFile`, Ansible's `replace`**: the title is the path; `pattern` (a `regex`, or a
    `string` read as one, required), `replacement` (required), `onlyAfter`, `onlyBefore` (each a
    pattern) and `validate`; no `present`, since nothing is declared to exist. Named as
    `lineInFile` and `blockInFile` are, the three kinds that edit part of a file; `replace` is a
    string function already, and `after` is a keyword, hence `onlyAfter` and `onlyBefore`. A
    `replaceInFile` is its path and its pattern as evaluated (the `ResourceId`'s key, as 133 and
    157), so a path takes several; the same pattern twice with different fields is `E0218` or
    `E0401`, and its name is `replaceInFile <path> "<pattern>"`. (d) **The dialect is Avin's regex
    (238), run on the control machine.** One pattern language for `re"…"`, `matches`,
    `replaceAll` and `replaceInFile`; `check` compiles a written pattern (`E0325`) and counts its
    groups; Ansible's patterns, written for Python's `re`, carry over (`\s`, `\d`, `\b`, `(?i)`,
    lazy repetition); a pattern may span lines (`a\nb`), as Ansible's may. Matching is
    multi-line, as Ansible's `replace` compiles it: `^` and `$` match at each line's edges (a
    carriage return counts as one, so `.*$` stops before a CRLF line's `\r`), and `.` matches no
    line break. The cost, weighed: the file's text travels to the control machine and back, so a
    file over 16 MiB cannot be planned, nor one whose bytes are not UTF-8 text; and the one-`awk`
    guarantee of 132 becomes a checksum: the probe sends the file's `cksum`, the step writes the
    text the plan computed only while the file's `cksum` is still that (`replaceInFile: the file
    changed after it was read`), so what is written is what the plan showed or nothing. A file's
    `lineInFile`s and `blockInFile`s keep the host's ERE, so one file may be edited in two
    dialects; each resource has one, named by its kind. (e) **`replacement` is a `string`, written
    as it is** (no `$1`, no `\1`, `&` is `&`), **or a function of the groups**, `(a, b) -> …`, one
    parameter per group of `pattern` or one for the whole match where it has none (`E0328`); a
    group that took no part is `""`; a function needs a pattern whose groups `check` counts, a
    `re"…"` (`E0326` for a `string`). A field takes a function only here; the parser reads one in
    any field and the checker refuses it elsewhere (`E0239`). A parameter is put into the text and
    nothing else, as the whole body, an interpolation, or a side of `+` (`E0330`: `x.toUpper` or
    `if x == …` is refused), so evaluation makes the text once, with a place for each group,
    and the plan fills the places for each match; everything else in the function is evaluated
    as any expression is, with the role's names. (f) **Bounds**: `onlyAfter` searches only after
    the end of its first match; `onlyBefore` only before its first match in what is left; both,
    the text between (Ansible's `after` and `before`; where Ansible's `before` alone takes its
    last match, this takes the first, the same rule for both bounds). A bound that matches
    nothing leaves the file alone, as Ansible does. `^` at the start of the bounded text matches
    there. (g) **Order on a path**: the `lineInFile`s, `blockInFile`s and `replaceInFile`s of a
    path are one chain in the order declared (133, 160), and a `replaceInFile`'s probe sends the
    file as the `awk` programs of the lines and blocks before it leave it, the replacements before
    it then made on the control machine. A line or a block cannot follow a replacement, whose
    result the host's `awk` never sees, so one declared after a `replaceInFile` of its path is
    `E0331` (`declare the replaceInFile after it`). A replacement of a line a `lineInFile` before
    it declares fights that line on every run (each run adds it back and replaces it), which the
    apply reports as `it did not converge`; as for 134's patterns with special characters, no
    engine of both dialects exists to detect it before. `E0403`
    refuses a `replaceInFile` of a path a `file` with content, a `download`, a `symlink`, a
    `directory` or an archive declares (`edits the text of a path that … declares whole`). (h)
    **The plan** says `1 match replaced` or `3 matches replaced`, counting only matches whose
    replacement differs from the matched text, so a pattern that matches its own replacement
    (`#?PermitRootLogin .*`) converges; its hunks show whole lines, the lines a match touches (and
    the next one, where the match takes a line break) removed and the new lines put in their
    place, each without its carriage return. A missing file cannot be planned, or plans as `text
    replaced (no such file yet)` where something before it may make it (148, 161); a symlink is
    not edited through; the file is staged beside itself with its owner (as root) and mode,
    checked by `validate`, and moved into place, as a line's is (161). A search that backtracks past
    Avin's budget cannot be planned, the error naming the field (238 (g)).
240. **A built-in `locale` kind: a locale the host has, and with `default = true` its `LANG`**
    (2026-12-14; Ansible's `community.general.locale_gen`, and the `localectl set-locale` or
    `/etc/default/locale` task that sets the default beside it). (a) One kind covers both
    everyday needs: `locale "en_CA.UTF-8"` makes the locale available, and `default = true` under
    it makes it the host's `LANG` as well, so the frequent form is one line or two. The title is
    the identity; `present` (`true`) and `default` (`false`) are its fields. A name is `C`,
    `POSIX`, or a language and territory of letters, digits and `_`, then optionally `.` and a
    character set of letters, digits and `-`, then optionally `@` and a modifier (`E0350`).
    `default = true` with `present = false` is `E0351`, and `present = false` on the C library's
    own `C`, `POSIX` or `C.*` is `E0352`. A program's own `kind` may not be named `locale`
    (`E0276`, as for 236's kinds). A locale is compared as `locale -a` lists it, the character
    set in lower case without punctuation (`en_CA.utf8`), so a `LANG` written either way is in
    sync. (b) **Each family by its own mechanism.** On Debian and Ubuntu (the same mechanism:
    Ubuntu's `locale-gen` with no argument reads `/etc/locale.gen` as Debian's does) a locale is
    in sync when `locale -a` lists it and an uncommented line of `/etc/locale.gen` names it; else
    the line is uncommented, or added with the character set `/usr/share/i18n/SUPPORTED` gives
    the name, and `locale-gen` runs, the step failing if the locale is still not listed. A name
    SUPPORTED lacks cannot be planned, and where it holds the name in another case or without a
    dash the error names that spelling (`it lists en_CA.UTF-8`). On the RHEL family a locale
    comes with its language's package, `glibc-langpack-<language>`; the locale only checks that
    it is listed. On Alpine, musl has no locale data and takes every name, so a locale is always
    available there and only its default is set: a plan-time refusal would make a role for
    several families branch on the family for no gain. The C library's own locales need nothing
    on any family. (c) **The kind installs no package.** Debian's `locales` (which holds
    `locale-gen` and SUPPORTED, and which the images lack) and RHEL's langpack are declared by a
    `package`, as `tzdata` is for `timezone` (236): a package has its own refresh, plan line and
    removal, and a langpack holds every locale of its language, so its lifetime is a package's,
    not one locale's. Where the data is missing the locale cannot be planned and names the
    package, unless a resource before it may still install it (229), when it plans `(locales is
    not installed yet)` or `(glibc-langpack-en is not installed yet)` and is made in the same
    run. (d) **The default is the `LANG=` line of the family's file**: `/etc/default/locale` on
    Debian and Ubuntu (Ubuntu's a link to `/etc/locale.conf`, which stays a link: the file it
    names is written), `/etc/locale.conf` on the RHEL family, and on Alpine
    `/etc/profile.d/10-fettle-locale.sh`, fettle's own, read before Alpine's `20locale.sh`, which
    keeps a `LANG` already set. Every other line of the file (`LC_TIME=`) is kept, and a file
    written twice holds one `LANG=` line. The file is written rather than `localectl
    set-locale` run: `localectl` clears every variable it is not given, and needs a running
    `systemd-localed`, which a container lacks. It takes effect at the next login. Two locales
    of one host declared the default cannot be planned, each naming the other. The plan reads
    `+ locale en_CA.UTF-8  LANG C.UTF-8 -> en_CA.UTF-8`, or `~` where only the default changes.
    (e) **Removal**: `present = false` comments the locale's line out of `/etc/locale.gen` and
    runs `locale-gen`, which makes the others again; it is in sync when neither listed nor
    made. On the RHEL family a locale still there cannot be planned, as removing it is removing
    its langpack, which a `package` with `present = false` declares; on Alpine there is nothing
    to remove. (f) The probe is POSIX `sh` with `awk` and `grep`, reads only, and takes no lock,
    as 236's are.
241. **dnf repositories: the kind `rpmRepository`, Ansible's `yum_repository` and `rpm_key`**
    (2026-12-14). (a) **Shape**: the title is the repository id (letters, digits, `_`, `-`, `.`),
    its file `/etc/yum.repos.d/<id>.repo` with the one section `[<id>]`; the fields are dnf's own
    names, camel-cased where dnf has an underscore: `description` (`name=`, the id unless set; one
    line), `baseurl`, `metalink`, `mirrorlist` (each one `https://`, `http://`, `ftp://` or
    `file:///` URL, no white space, control character or `#`; one at least, and `metalink` and
    `mirrorlist` not both, since dnf reads only the metalink), `enabled` (`true`), `gpgcheck`
    (`true`), `repoGpgcheck` (`false`), `key` and `keySha256` (53's rules), and `present`. The
    file is written whole, in that order, `enabled`, `gpgcheck` and `repo_gpgcheck` always as `1`
    or `0`, and `gpgkey=` only with a key; anything else in it is a difference the plan shows as a
    diff. `baseurl` is one URL, not a list as `uris` is: a list of base URLs is rare on dnf, where
    mirrors are a `mirrorlist` or `metalink`, and the frequent form stays a plain string. (b)
    **The key is fetched, pinned, kept and imported.** As 53, the host fetches `key` with `curl`,
    else `wget`, and refuses it unless its SHA-256 is the pin, before anything is written; it must
    be ASCII-armored too (`rpm --import` takes no other kind, and dnf's `gpgkey=` neither). It is
    kept as `/etc/pki/rpm-gpg/RPM-GPG-KEY-<id>`, the place RHEL's own keys are, named by the file's
    `gpgkey=file://…`, and imported with `rpm --import` with every write of the repository (rpm
    skips a key it holds). Leaving the import to dnf, which imports a `gpgkey=` on first use, was
    weighed and refused: the trust would be added by a later `dnf install`, outside the plan that
    declared it, and `dnf repoquery`, which the package probe runs without `-y`, cannot answer the
    import question, so a `repoGpgcheck` repository would fail the probe. The pin makes the key
    exact and the plan says when it changes (`key <old> -> <new>`); a `file:///` key, or a
    repository's URL on the local network, serves a host that reaches no vendor. A repository with
    neither `gpgcheck` nor `repoGpgcheck` needs no key (an internal mirror of unsigned packages);
    one that checks either without a key cannot be planned, and `keySha256` without `key` neither.
    A key dropped from a repository is removed with its `gpgkey=` line (`key <old> -> none`). (c)
    **`present = false`** removes the file and the key file, and leaves the key in rpm's database:
    another repository (EPEL and its testing repository), or a package already installed from this
    one, may be checked against it, and a key fettle cannot tell is unused is not fettle's to
    remove; `rpm -e gpg-pubkey-<keyid>` in a `command` does it. (d) **dnf's variables are written
    with `$$`**: `$releasever`, `$basearch` and the others are dnf's, expanded by dnf on each host,
    and fettle's `$name` interpolation (0.0.4) would read them as fettle names. `$$` is already
    fettle's literal `$`, so `"…/$$releasever/$$basearch/"` reaches the file as dnf writes it, with
    no new syntax and no fettle value pretending to be dnf's (a `host` fact for the release would
    pin one host's value into a file dnf expands itself). A `$releasever` written alone is `E0201`
    as any unknown name, its help saying `$$releasever` for each of dnf's variable names
    (`releasever`, `releasever_major`, `releasever_minor`, `basearch`, `arch`, `contentdir`). (e)
    **Nothing is refreshed.** dnf keeps its metadata per repository, its cache named by the id and
    a hash of the URLs, and reads a repository it has no metadata for, or whose URL changed, the
    next time it runs; so a written repository needs no `dnf makecache`, which would also make an
    unreachable mirror fail the repository rather than the package that needs it. Repositories
    are written one step each, not batched as apt's are for their one `apt-get update`. (f)
    **Order and decision 232**: every `package` and `upgrade` comes after every `rpmRepository`,
    as after every `aptRepository`, the relationship now shown as "packages and upgrades come
    after package repositories"; an `rpmRepository` counts among what may add a package to the
    repositories, so a package only it holds plans as `install (not in the repositories yet)`,
    is probed again once the repository is written, and installs in the same run. (g) **One
    family each**: an `rpmRepository` on an apt or apk host, and an `aptRepository` on a dnf or apk
    host, cannot be planned, the error naming the kind's manager and the host's (`an rpmRepository
    is for dnf hosts (the RHEL family and Fedora); this host's packages come from apt, whose
    repositories are an aptRepository`), so a program for several distributions tests
    `host.distro`; declared absent too, as the program names the wrong family either way. (h)
    Module streams (`dnf module`) are not part of the kind. A message names the kind with `an`,
    the article of the letter `r` read aloud, as for any name starting with an initialism read
    letter by letter.
242. **One setting of an INI file: the kind `iniSetting`, Ansible's `ini_file`** (2026-12-14). (a)
    **Shape**: the title is the path; `option` (required), `section` (unset: the options before
    the file's first section header), `value` (unset: the option written bare, my.cnf's
    `skip-name-resolve`, Ansible's `allow_no_value`), `separator`, `validate` and `present`. The
    identity is the path, the section and the option, the key `[section] option` (or the option
    alone), so the name is `iniSetting /etc/my.cnf "[mysqld] port"` and one option in two sections
    is two resources; `check` compares a role's written ones by that key (`E0218`). The name
    matches `lineInFile`, `blockInFile` and `replaceInFile`: the frequent form is a path and three
    short fields. (b) **Reading the file**: line by line, each without its line break and a
    carriage return before it. A line whose text, trimmed of spaces and tabs, begins with `[` and
    holds `]` is a header naming the trimmed text between (a trailing `; comment` is allowed); one
    beginning with `;` or `#` is a comment; any other line that is not blank is an option, named by
    its text up to its first `=`, trimmed, its value the rest, trimmed (none without `=`), so a value
    may hold `=`. A section is every stretch from a header naming it to the next header, so a section
    written twice is one. Names are compared exactly, case and all, as my.cnf, systemd and
    Ansible do; my.cnf's equivalence of `-` and `_` is not modelled. (c) **A present setting**: the
    first line of the option in its section is the setting's. It changes only when its value differs
    (or, with `separator`, when the line is not exactly `indent option separator value`), and is
    rewritten keeping its indent and its own separator, the spaces around its `=` (`a=b` stays
    `a=b`; a line with nothing after `=` takes the spaces before it on both sides). Every later line
    of the option in the section is removed, as Ansible's default `exclusive` does; an option
    listed several times with different values (pip's `extra-index-url`) is a `blockInFile`. With
    no line of the option, the line is added after the section's last option line, with that line's
    indent (a `.gitconfig`'s tab); in a section with no option, after its header and the
    non-blank lines directly below it, so a comment introducing the section stays above and one
    introducing the next stays below; before the first header, at the top of the file. A
    section the file lacks is appended at the end after a blank line (none when the file ends with
    one), with the option under it. A line added uses `" = "` unless `separator` says otherwise.
    `separator` is `=` with spaces or tabs around it (`E0390`); `:`, which Python's configparser
    also reads, is not read or written. (d) **Comments are never edited**: `# port = 3306` is a
    comment, not uncommented, and the setting's line is added as for an absent option, as Ansible
    does; uncommenting is a `replaceInFile` (`^#\s*port = .*$`). (e) **`present = false`** removes
    every line of the option in its section; the header stays, even of a section left empty, since
    it may hold comments and other programs' options, and removing a header is no setting's to do.
    A missing file, section or option is in sync. (f) **What reads back**: `check` refuses, written
    out, and the plan refuses, computed, a section that is empty (leave it unset), holds `]` or a
    line break (`E0392`); an option that is empty, holds `=`, begins with `[`, `;` or `#`, or holds
    a line break (`E0391`); a value holding a line break (`E0393`); and any of them beginning or
    ending with a space or a tab (the reading trims them, so it would never converge). A value
    is a `string`, as `sysctl`'s is (`value = "$port"`); a secret value is a `file`'s content.
    (g) **Line ends**: lines added end as the file's first line does (`\r\n` or `\n`); a last line
    with no line break keeps having none, a line added after it put after a line break of its own.
    (h) **Where it edits**: on the control machine, with 239's probe, guard and step: the probe
    sends the text as the lines and blocks before it leave it, the setting is made as swaps of
    whole lines shown as hunks (`1 line changed`, `1 line added`, `section and line added`,
    `2 lines removed`, `1 duplicate removed`), and the step writes only while the file's `cksum`
    is the one the plan read; a file over 16 MiB or not UTF-8 cannot be planned, a symlink is not
    edited through, and `validate` checks the staged file. A swap of whole lines for whole lines
    (either maybe none) shows only those, for a `replaceInFile` too: lines put in at a line's
    start are added lines alone (`@@ -6,0 +7 @@`), whole lines taken out removed lines alone
    (`@@ -2 +1,0 @@`), not joined with the line after them.
    (i) **Order on a path**: settings join 239's chain. The `replaceInFile`s and `iniSetting`s of a
    path apply in the order declared, each planned on the text the ones before it leave, after its
    `lineInFile`s and `blockInFile`s; a line or block declared after a setting is `E0331` (`an
    iniSetting comes after the lines and blocks of its path`), and a path declared whole `E0403`
    (`edits a setting of a path that … declares whole`). Several settings of one file are one
    step and one write each, as several replacements are: merging them into one write would need
    a provider that plans resources together, and the cost, one small file sent and written once a
    setting, is a dnf.conf's or my.cnf's handful. (j) **The file is never created**, as a line's
    is not (148): `create`, Ansible's default, would make a file with no owner or mode declared;
    a `file` with only `mode` (and `owner`) before the setting makes the empty file it fills, and
    plans the setting as `setting added (no such file yet)`. A file under `/etc/yum.repos.d/` or
    `/etc/apt/` counts among what may add packages to the repositories (232).
243. **systemd's everyday extras: `masked`, an automatic `daemon-reload`, drop-ins as files, and a
    user's own services** (2026-12-14; Ansible's `systemd_service`). (a) **`masked`** is a field
    of `service`. `masked = true` is `systemctl mask --now`: the unit is masked and stopped, so it
    is also `running = false`; `running = true` or `enabled = true` beside it contradict it,
    `E0410` where both are written out and the same words when the host is planned. `running =
    false` and `enabled = false` beside it are allowed, the second also removing the unit's links
    before the mask (`systemctl disable`, then `mask --now`). A unit not installed yet is masked
    all the same, so no package installs it running. A runtime mask (`/run`, `masked-runtime`)
    counts as masked. The mask is a link to `/dev/null` at `/etc/systemd/system/<unit>`, and
    systemctl refuses it, saying so, when the unit's own file is there: masking is for a vendor's
    unit (under `/usr/lib`), and a unit the program writes there is removed with `present =
    false` instead. `masked = false` unmasks (`systemctl unmask`, after `unmask --runtime` for
    a runtime mask) before anything else the service needs, and sets a declared `enabled` either
    way, since a masked unit's links do not show; it is how a masked unit is declared running, and
    the error for a masked unit declared running or enabled with no `masked` says so. The plan's
    words are `mask`, `unmask` and, for the stop a mask makes, `stop`: `~ service cups stop,
    mask`. OpenRC has no masking: `masked = true` on an OpenRC host cannot be planned (`` `masked`
    is systemd's, and this host's init is OpenRc, which has no masking``), and `masked = false`
    always holds there, so a program for both families need not test `host.init` to say it. (b)
    **`daemon-reload` is fettle's, never the program's.** A resource that writes, links or removes
    a path under a directory a manager reads units from (`file`, `directory`, `symlink`,
    `download`, `lineInFile`, `blockInFile` or `replaceInFile`, under `/etc/systemd/system`,
    `/run/systemd/system`, `/usr/local/lib/systemd/system`, `/usr/lib/systemd/system` or
    `/lib/systemd/system` for the system's manager; `/etc/systemd/user`, `/etc/xdg/systemd/user`,
    `/run/systemd/user`, the `lib` ones and any home's `.config/systemd/user` for a user's) makes
    the next `service` of that manager, its step or its action, reload first, and marks the manager
    reloaded, so any number of unit files cost one reload and every later service starts the new
    definitions. Any unit's file counts, not only the service's own: one reload reads every unit,
    and a timer's drop-in, a socket or a template is read by the next service whichever it is. The
    plan shows it on the service that does it (`~ service app daemon-reload`), working out while
    planning which service comes first after the files found to change; a package's own unit files
    are reloaded by its package scripts, so a `package` does not count. Systemd's own
    `NeedDaemonReload` of the service's unit still reloads too (54), except of a masked unit, which
    is read from no file (systemd 252 says it of a masked unit with a drop-in directory after a
    reload too). Ansible's `daemon_reload: yes` therefore has no field: there is no case a program
    must remember it in. A unit file with no `service` after it in the graph is read at the next
    reload or boot; declaring the unit's `service` (a timer's, for instance), even with no fields,
    reloads it. (c) **Drop-ins are `file`s.** A `dropIn` field on `service` was weighed and
    refused: a drop-in is a file, and as a `file` it has every field a file has (`content`,
    `source`, a template, `mode`, `present = false` to remove it), is the source of an `on … ->
    restart` by its name, and with (b) needs nothing more; a field would repeat all of that for
    one directory. The directory `/etc/systemd/system/<unit>.d` is a `directory` as any other
    (packages rarely ship it). (d) **A user's own services**: `user = "<name>"` runs the service in
    that user's systemd manager (`systemctl --user`), as Ansible's `scope: user` with
    `become_user`, the name checked as an account's. It is part of the service's identity, as a
    `lineInFile`'s line is, so one unit is declared for the system and for several users
    (`service sync "ana"` in the plan), and the pending record keeps the user beside the title. A
    user's manager runs while the user is logged in or lingers, and a service a program manages
    must not stop at a logout, so the user lingers: `loginctl enable-linger <name>` when
    `/var/lib/systemd/linger/<name>` is missing (`linger` in the plan), and then `systemctl start
    user@<uid>.service`, which waits for the manager; lingering is never turned off (another
    service of the user's may need it). The probe asks through the manager (`runuser -u <name> --
    systemctl --user …` under become, the login itself when it is the user); when the manager is
    not running, or the user is not created yet, the unit's state cannot be read, and the plan
    says so and sets every declared field (`~ service sync "ana" linger, start, enable (the
    manager of ana not running yet)`): `enable`, `disable`, `mask` and `start` are each harmless
    when already so. A user still missing when the service's turn comes fails it. `masked` works
    the same in a user's manager. A user's service needs systemd and logind's PAM module
    (`pam_systemd`, Debian's and Ubuntu's `libpam-systemd`, which their server installs have); on
    OpenRC it cannot be planned. `--global` (enabling a user unit for every user) is not a field:
    it is rare in roles, and a `symlink` in `/etc/systemd/user/default.target.wants` does it.
244. **A checkout follows a branch or a tag: `branch`, `tag` and `update`, Ansible's `version` and
    `update: no`** (2026-12-14). (a) **Shape**: `branch = "main"` follows a branch and `tag =
    "v1.4"` a tag, beside `revision` (169), which stays the pinned form; a checkout sets exactly one
    of the three: none is `E0245` (`needs the field revision, branch or tag`), two are `E0440` at the
    second. There is no default: the remote's default branch is the repository's to change, so a
    checkout that followed it would move to another branch with no line of the program changed.
    The field names say which ref namespace is read (`refs/heads/` or `refs/tags/`), so a tag and a
    branch of one name are never confused, as Ansible's single `version` can be. A name written out
    that git would not take as a ref (empty, beginning with `-` or `/`, ending with `/`, `.` or
    `.lock`, holding `..`, `//`, `@{`, a component beginning with `.`, a space, a control character
    or one of `~^:?*[\`, or `@` alone) is `E0441`; a computed one cannot be planned, in the same
    words. `update` (`true`) is Ansible's `update`; `depth` (170) applies to every form. (b)
    **Where a branch or tag is read**: on the host, by `git ls-remote <repo> refs/heads/<name>` (a
    tag also asks for `refs/tags/<name>^{}`, and the peeled commit wins, so an annotated tag
    is checked out at its commit), run in the probe as the account git runs as (172: the owner
    through `su` from a root login), with 174's `GIT_TERMINAL_PROMPT=0` and SSH in batch mode.
    The host is where the commit is fetched, with its network and its deploy key; reading the
    remote from the control machine would need the operator to reach a repository only the host
    may reach, with credentials fettle never carries, and could see a different answer than the
    host's fetch. The output's line for exactly that ref is taken, as `ls-remote` matches patterns
    by their tail. (c) **What the plan says**: a new checkout `from <repo> branch main at <commit>`
    (`tag v1.4 at`), a move `revision <old> -> <new> (branch main)`, each commit's first twelve
    digits; a checkout at the commit the branch names is as declared, so a second plan with the
    branch where it was shows no change. A `repo` that holds no such branch or tag (one deleted
    upstream) cannot be planned (`<repo> has no branch main`), nor one that cannot be read (`the
    branch main of <repo> cannot be read: <git's first line>`); the checkout stays as it is and the
    host's other resources go on, as with any resource that cannot be planned. Without `git` on the
    host, 173's deferral shows the commit as `?`; the apply's probe, made again once the package is
    in, reads it. An owner or a credential the same run makes is deferred the same way (259). (d) **The apply checks out what the plan showed**: the commit a branch or tag is
    first found to name in a run is kept in the run's context (`Context.pin`), and the probes made
    again before the step and after it (to verify) take it instead of reading anew, so a commit
    pushed between the plan and the step is not checked out, and the verifying probe does not
    report the newer tip as not converged; the next run plans the move to it. Taking the newer one
    would apply a change no one read in the plan. (e) **A move is a change**: a re-tagged tag
    moves the checkout as a pushed branch does, through 170's fetch by SHA-1 (whose whole-fetch
    fallback forces tags); the checkout is counted changed and fires the actions its triggers name
    (restarting the app). (f) **Local work** is 171's: changed tracked files cannot be planned,
    and commits only HEAD holds keep a moving checkout from being planned. (g) **`update =
    false`** makes a missing checkout (at the commit read then, or the `revision`) and afterwards
    leaves it: the remote is not read, the checkout neither moves nor has `origin` set, and its
    files and commits are its own, so changed tracked files do not keep it from being planned;
    only `owner` and `group` are still compared, and given without git. A checkout declared absent
    reads nothing from the remote.
245. **One SSH key of a user: the kind `authorizedKey`, Ansible's `authorized_key`** (2026-12-14).
    (a) **Shape**: `authorizedKey "deploy"` with `key = "ssh-ed25519 AAAA… ci@build"`; the title
    is the user, `key` (required) the public key line, `options` (`key_options`), `path` and
    `present`. The name is the frequent form's: a user and one field. `user`'s `authorizedKeys`
    (exclusive) stays for a user the program declares whole; this kind adds one key without owning
    the file, for `root`, a cloud image's `ubuntu`, or an account a package made. (b) **Identity**:
    the user, the key's SHA-256 fingerprint, and `path` when it is given and not
    `~/.ssh/authorized_keys`. The name is OpenSSH's for a key (`ssh-keygen -l`, sshd's `Accepted
    publickey` log line): the fingerprint whole, `SHA256:` and 43 base64 characters, unquoted, so
    an operator can grep sshd's log for it, then the comment in parentheses when the line has one,
    after a non-default path:
    `authorizedKey deploy SHA256:Cb8JLjGLBnK0fP0Xkpke2tZbgLMEMTvNSnO6b9PKhuA (ci@build)`. The
    first characters of a key line cannot name it, since every key of one type begins with the same
    encoded header. A key that does not read is named by its first two words until the checker
    refuses it. The comment and the options are not identity: the same key with another comment or other
    options is a change in place. Two declarations of one key for one user merge when identical and
    are `E0401` when they differ, as for every kind (the checker's `E0218` in a role), so a key has
    one comment and one set of options. (c) **`key`** is one line, the `.pub` file's, trimmed of
    white space at its ends: a known type (`ssh-ed25519`, `ssh-rsa`, `ecdsa-sha2-nistp256/384/521`,
    `sk-ssh-ed25519@openssh.com`, `sk-ecdsa-sha2-nistp256@openssh.com`, `ssh-dss`, and each one's
    `-cert-v01@openssh.com`), then base64 that decodes to a blob beginning with that type's name,
    as every OpenSSH key does, which catches a key cut short at its start or a type pasted onto
    another key; then an optional comment. A private key (`PRIVATE KEY`, a PuTTY file) is `E0461`;
    anything else, options written before the type among them, is `E0460`, with an RFC 4716 key
    told to go through `ssh-keygen -i`. `check` refuses written ones, the plan computed ones, in
    the same words. (d) **`options`** is a string, written as the line holds it
    (`from="10.0.0.0/8",no-pty`, a `"""…"""` literal for the quotes), not a list: sshd's own
    syntax, what a reader copies from an existing file, and Ansible's `key_options` string; a list
    would add a second quoting for `command="…"`. It is one word of the line: a space or a tab only
    inside double quotes, every quote closed, not beginning with `#` or a key type (each would read
    back as another line); else `E0462`. Empty is no options. (e) **`path`** is absolute, from the
    home, or `~/`-relative, as sshd's `AuthorizedKeysFile` reads it; `%u`, `%h` and `%%` are not
    expanded, since the title is already the user (`E0463`, with an empty path or one ending in
    `/`). (f) **The file**: the home is the host's `getent` entry, never `/home/<user>`. A missing
    `~/.ssh` and file are made, owned by the user and its primary group, modes 0700 and 0600, the
    file staged beside its place and moved over it, exactly as `user`'s keys script does; an
    existing `~/.ssh` or file of another owner or mode is a change (`ownership and modes`) and
    the write sets them again. Any other directory of `path` must exist (a `directory` applied
    before it may make it) and is never changed. A symlink at `~/.ssh` or at the file is refused,
    as `user` refuses one. No `restorecon` is run, as `user`'s keys script runs none; the two
    make `~/.ssh` the same way, so an SELinux label is one question for both. (g) **Editing**: on
    the control machine with 242's probe, swaps, hunks and `cksum` guard. A line of the file is
    read as sshd reads it: options up to the first space or tab outside double quotes when its
    first word is not a type, then the type, the base64 and the comment; a blank line, a `#` line
    and a line that is not a key are never touched, nor are other keys, and the order is kept.
    Present: the first line holding the key is the key's, rewritten as `options type base64
    comment` (single spaces) only when its options or comment differ, so spacing alone is no
    change; later lines of the key are removed (`1 duplicate removed`); with none, the line is
    added at the end (`key added`), ending as the last line that ends does (`\r\n` or `\n`), a
    last line with no line break given one first, as a `lineInFile` does. Absent: every line of
    the key is removed, whatever its options (`key removed`, `key removed (2 lines)`); a missing
    file or user is in sync. (h) **A user not there yet**: a key comes after the `user` of its
    name; a user the host lacks cannot be planned (`there is no user deploy on the host, and an
    authorizedKey does not create one`) unless a present `user` of that name applied before it is
    still to apply, when the plan says `key added (no user deploy yet)` and the apply's probe,
    made again, reads the home. (i) **Beside `user`'s `authorizedKeys`**:
    both would own `~/.ssh/authorized_keys`, one replacing the file with its list on every run and
    the other adding a line to it, so the graph refuses an `authorizedKey` of the default file
    for a present `user` that declares `authorizedKeys` (`E0464`, both positions shown). A key in
    another `path`, and a `user` that leaves `authorizedKeys` unset, are fine.
247. **A pending action of a resource the program does not declare is kept** (2026-12-15; revises 39).
    A host may be applied to by more than one program, and they share its pending record: the plan
    of one used to drop every action whose resource it did not declare, and its apply cleared them,
    so a restart another program's failed run owed was lost. Such an action now stays in the record,
    neither run, shown nor counted as work, until a program that declares the resource runs it. The
    cost is that an action owed by a resource taken out of the only program stays recorded; it does
    nothing unless the resource is declared again, when it runs once. An action of a declared
    resource whose kind no longer offers it is still dropped and said so (214), since the program
    that declares the resource is the one that decides its actions.
248. **Part of a program is planned and applied by naming roles: `--only` and `--skip`** (2026-12-15;
    Ansible's `--tags` and `--skip-tags`). (a) **Shape**: `fettle apply web1 --only nginx`, `--skip
    backups`, on `plan` and `apply`, each a comma list and repeatable; `--skip` takes away from what
    `--only` names, or from everything. `only` and `skip` say what the run does with a name, where
    `--tags` would name something a program does not have. (b) **No tags in the program**: a role
    is already a named part that nests, so every program can be narrowed without preparing it; a tag
    would add only groups that cut across roles, which a list of names gives, at the cost of a second
    naming to keep true. (c) **A role** names what it declares and what every role it calls
    declares, at any remove and in every call. It is written by its own name, which means every
    module's role of that name, or as `module.role` (`ufw.allow` for a package's). Each call that
    declares a resource is judged alone and one is enough to select it, so `--skip backups` leaves
    a package another role declares too. (d) **A resource** is written as a plan shows it,
    `--only 'file /etc/hosts'`; a title that holds several names all of them, and a whole name one; a
    `directory` names what its `source` and `purge` made. It runs to the end of its argument, as a
    title may hold a comma. A kind alone is refused: "every `file`" is no part of a program anyone
    reruns. (e) **Evaluation stays whole**: the program is checked and evaluated and the whole graph
    built, so no value, order, identity or `purge` depends on the selection; each node carries the
    role calls that declare it. (f) **Needed and not selected**: the plan probes unselected
    resources only where they go before a selected one, or before one a selected resource triggers
    an action on. One that is out of date, where the plan does something after it or to it, is a
    line marked `?` (`needed, but not selected: would be created`), never applied and not counted as
    a change. No provider counts on an unselected resource being applied: a file whose directory is
    unselected and not on the host cannot be planned, nor can a resource whose program, user or file
    an unselected one was to supply (229), and the reason says that one `was left out of this run`,
    which is neither a failure nor a skip. A command that runs every time is never out
    of date. A failure still skips what comes after it through an unselected resource. (g)
    **Triggers**: an action a selected change fires on a resource `--only` does not name runs, since
    the change is not in effect without it. On one `--skip` names it does not run, since the operator
    said to leave that alone; it stays in the pending record, and the plan and the apply's ending say
    so. Actions already pending on unselected resources stay pending, shown with `?` (247 for those of
    undeclared ones). (h) **Counts and statuses** are the selected part's; the summary adds `6
    resources not selected.` `plan` exits 0 when the part is as declared, whatever the rest is.
    Rollouts, batches and failure limits are by host and unchanged. (i) **Names that match
    nothing**: a role no `apply` reaches, or a kind there is none of, is a usage error before any
    host is reached, with the near name. A name that some hosts have and others do not is fine; one
    of `--only`, or a resource of `--skip`, that no planned host has, or a selection that leaves
    nothing, ends the run with status 1 after the plan and before anything is applied. These are
    errors of the command line, with no diagnostic code. (j) **`fettle roles [dir]`** lists the roles
    each `apply` is given and those they call, as `--list-tags` does, from the program alone. `check`
    and `graph` take neither option, as both are about the whole program. (k) A role, a function or a
    value is looked up in the module its use is written in and then in that file's imports, in
    evaluation as in the checker, so two modules may each have one of the same name.
249. **Network, disk and machine facts on `host`: Ansible's `ansible_default_ipv4`, `ansible_mounts`
    and their neighbours** (2026-12-15). (a) **The short forms**: `host.ipv4` and `host.ipv6` are the
    first address of the interface the default route leaves by, and `host.defaultInterface` is its
    name (IPv4's where the two differ). Each is a `string?`: an IPv6-only host, or one with no
    default route, is ordinary, and `host.ipv4.orElse("127.0.0.1")` is short, where a `string` that
    stopped the plan would hide the case from `check`. (b) **One of many** is
    `host.interface("eth1")` and `host.mount("/var")`, which give the record itself and stop the
    host's plan where there is none (E0491, E0492), naming those there are: a role that names an
    interface needs it, and `host.interfaces.get("eth1")`, a `HostInterface?`, would need a `match`
    before each field. `host.interfaces` and `host.mounts` are maps by name and by path, for
    `contains`, `get`, `keys` and `values`. A mount is the one at exactly the path given, not the
    one holding it. The record types are `HostInterface`, `HostAddress` and `HostMount`, names a
    program is unlikely to have taken (`Mount` is the kind's reference). (c) **The machine**:
    `kernel`, `swap`, and `vm` and `container`, each a `string?` with `systemd-detect-virt`'s names;
    two facts, as a container on a virtual machine is both, and strings, as the set is open. (d)
    **What does not drift**: lists are in the order of their names, paths or addresses rather than
    the kernel's; IPv6's temporary, deprecated and tentative addresses are left out, and a `veth…`
    with no address, renamed at each start of a container. `free` does change between runs, and is
    offered because asserting on room before an install is everyday; the documentation says to keep
    it out of a file's content. Link-local addresses are left out, useless without their interface.
    (e) **Mounts** are those on a device of the host, a zfs dataset, and whatever is at `/`. A
    network file system is never asked its size, as `df` on a dead server hangs for ever; `tmpfs`,
    the kernel's own, images (`squashfs`), files mounted over files, and what container managers
    mount under `/var/lib` are left out. (f) **Gathering** stays in the one script: `/sys/class/net`,
    `ip -o -4 addr` (iproute2's and busybox's print alike), `/proc/net/route`, `if_inet6` and
    `ipv6_route`, `/proc/self/mounts` and `df -Pk`. An image with no `ip` has its local addresses in
    `/proc/net/fib_trie`, placed by the routes of the networks they are in. The script prints those
    lines as they are and the parser reads them, so the reading is tested without a host. macOS uses
    `ifconfig`, `route` and `mount`; its swap, made as needed, is 0. (g) **Older facts load**: a
    fixture lacking these is read, and only a program that reads one it lacks is refused (E0490),
    naming it and `fettle facts <host> --json`; `none` in its place would be a wrong answer. (h)
    **Left out**: `ansible_devices`, as a role names its disk by a path the inventory gives, and
    listing disks needs `lsblk`, which minimal images lack; gateways, DNS servers, MTUs, routes and
    mount options, which roles rarely read.
250. **Two modules may each declare a kind or a data type of one name, and they are two things
    everywhere** (2026-12-15; extends 75 and 248 (k)). (a) **Lookup**: a kind or a type is looked up
    in the module its use is written in, then in that file's imports, then, for a type, among the
    language's own; a group's vars type is looked up in the group's file. (b) **One name for the
    whole program**: a kind or type is known by its own name while no other module declares one of
    it, and by its module's and its own where one does: `a.mark` and `b.mark`, the root module's
    staying `mark`. That name is the kind in a resource's identity, so `a.mark x` and `b.mark x` on
    one host are two resources, each with its own probe, fields and actions, and `E0401` is for one
    kind's title declared twice. Plans, `fettle graph`, the pending record and messages show it, and
    a program whose names are all different shows no module anywhere. A module that brings a second
    kind of a name therefore renames the first one's resources: a pending action recorded before
    stays in the record under the old name, as one of a resource not declared (decision 247).
    (c) **`--only` and `--skip`** take the name a plan shows (`--only 'a.mark x'`); the kind's own
    name (`mark x`) means both modules', as a role's does. (d) **A type named as one of the
    language's own** (`Os`, `Probe`, `Host`) is the program's where its module or an import names it,
    and leaves `host.os`, a kind's `probe` and the fields of the language's own records as they are.
    Where the two meet and a message shows one name for both, its help says which is which.
    (e) **Variants**: in a pattern, the matched value's type says which variant a name is, and a
    lone name that is none of that type's binds. Elsewhere a variant's name is one of a type of the
    file's module, then of one it imports (which uses the import), then of the language's own, then
    of any type of the program, so a type need not be imported for its variants to be written. Where
    the first of these that has the name has it in two types, the name is refused, naming them
    (`E0500`). A value, function, role or type the file sees by that name comes before a variant of
    any module but the file's own. (f) The checker keeps the types of `val`s and the calls of roles
    and functions by qualified name too, so two modules' `val`s of one name have each its own type,
    and calls through two modules' roles of one name are no cycle (`E0215`).
251. **The dnf probe asks the repositories only what can change the plan, in one call**
    (2026-12-15; `dnf repoquery` takes half a second or more however little it is asked, where
    every other probe takes a few milliseconds). (a) **What is asked**: the candidate of a package
    that is missing or declared `latest`, and the held versions of one whose pinned version is not
    installed. A package that is installed with no `version`, installed at its pin, or declared
    absent asks nothing, and where none asks dnf is not run, so a clean plan reads only the rpm
    database. The probe's script decides, from what `rpm -q` has just said, so it stays one round
    trip and one command for every package of the host. An installed pin lacks nothing, whether or
    not the repositories still hold it. (b) **One call**: `--whatprovides a,b,c` takes every name
    on dnf 4 and 5, and does not say which name a line answers, so `--qf` prints each package with
    `%{provides}`, its whole list, and `awk` gives the package to each name asked that it is or
    provides. The held versions are a second such call, without `--latest-limit`. (c) **A name left
    without an answer** is asked again with the others left, until a call answers none:
    `--latest-limit 1` counts over all the names, so a package whose newest version no longer
    provides a name would hide the older one that does. A host with every name known takes one
    call, one with an unknown name two. (d) **Where several packages provide a name**, the
    candidate is that of the package installed under it, else of the package so named, else the one
    whose version sorts first as text, the same at every probe. (e) apt (`apt-cache policy`) and
    apk (`apk policy`, `apk version`) already take every name in one call, and `upgrade` asks its
    manager once.
252. **`recurse = true` on a `directory` hands its `owner`, `group` and modes down to all it holds on
    the host**, Ansible's `recurse=yes`:

    ```fettle
    directory "/srv/app"
      owner = "app"
      group = "app"
      recurse = true
    ```

    (a) **Modes**: `mode` is every subdirectory's and `fileMode` every file's, as in a copied tree
    (164), and either left out is left as it is, so no one number is ever given to both. A `mode`
    with a read bit and no execute bit beside it (`0o644`), a file's mode written for directories,
    is E0512. A file that some user may execute is given `fileMode` and an execute bit wherever that
    has a read bit (`0o640` makes it 0750), as Ansible's `X`, so scripts and programs go on working; a
    `fileMode` with an execute bit itself is every file's exactly. With a `source` too, the copied
    files have exactly `fileMode`, their own declaration, and `recurse` sees to the rest. A setuid,
    setgid or sticky bit is added by a `mode` that has it and never taken away by one that lacks it;
    `fileMode` may have none (E0512). `recurse` with none of the four fields is E0510, as is one with
    `present = false`. (b) **A resource of its own**, `recurse <path>`, as a `purge` is (168): it comes
    after every resource that puts something in the directory (a path in it, an archive's `into`, a
    `creates`), so one apply settles what that one made as root too, and before what is ordered after
    the directory, such as the service. A resource the program puts after the directory's followers
    stays there, so no cycle is made. It is a source of every trigger on the directory. (c) **The
    plan** has one line and at most five more: `~ recurse /srv/app  40000 entries differ: owner of
    40000, mode of 3`, the first five paths in order with what changes (`owner root -> app`), and `and
    39995 more`. The probe is one `find` with the tests POSIX has, so GNU, BusyBox and BSD run it
    alike; it prints only what differs, and `awk` on the host counts it. The step makes the same tests
    again and changes what they find: no list of names crosses the connection, and what is right
    already is not touched. It is not `steady` (253). (d) **What another resource declares wins**: its
    `owner`, `group` and `mode`, each by itself, at its path; an archive's `owner` and `group` below
    its `into`. A field it leaves out is the tree's. Left whole: a nested `directory` with `recurse`, a
    `gitCheckout` (git refuses another account's checkout, so it has its `owner`), the `home` of a
    `user` other than the owner, an `authorizedKey`'s `path`, a path declared absent, and every
    `.ssh`, whose modes `sshd` insists on. A checkout of the whole directory, or an archive unpacked
    into it with another owner, cannot be planned with it, as the two would undo each other. (e)
    **Links**: a symbolic link is given the owner itself (`chown -h`) and is never followed. A file
    with another name (a hard link) that `recurse` does not reach cannot be planned, naming it: the
    change would show outside the tree, which is how a user of the tree could be given a file of
    root's. One whose names are all in the tree is changed as any other. (f) **What is mounted below**
    is left whole, the mount point included, and bind mounts too: the mount points come from
    `/proc/mounts`, or `mount` on macOS, as `find -xdev` sees only another device and GNU `find` and
    BusyBox differ on the mount point. (g) **setuid and setgid**: a file that is given another owner or
    group loses both bits first, as the kernel does on Linux, and the plan names these files before
    the others. They are not put back: a tree's user could otherwise leave a program there to have it
    made root's. (h) **Refused** (E0511, or when planned where the path is computed or leads there by
    a link): `/`; the directories directly under it that the system or several programs share
    (`/etc`, `/home`, `/opt`, `/srv`, `/usr`, `/var`, …; not `/data`); anything in `/bin`, `/boot`,
    `/dev`, `/lib`, `/proc`, `/sbin` and `/sys`; 167's under `/usr` and `/var`; and `/etc/ssh`,
    `/etc/pam.d` and `/etc/sudoers.d`, which lock everyone out. `/home/<name>` is taken, being the
    everyday case. (i) **Entries that vanish** stop nothing: a `find` that fails is run again up to
    twice, and a command that fails is tried on each entry still there. A program that goes on making
    files as another account makes every plan differ, and the resource says it did not converge. As
    with `chown -R`, names are looked up again when they are changed, so a tree its user is
    rearranging at that moment in bad faith is not safe to hand over. (j) ACLs, `chattr`,
    capabilities, hard links and timestamps have no field: a `command` with a guard does them.
253. **After a change, apply probes the resources ahead together and keeps their answers until the
    next change** (2026-12-15; extends 34 and 50: with a round trip of 0.2 s, probing 60 resources
    one at a time takes six times as long as the plan's one script). (a) **The guarantee**: no step
    runs between a probe and its resource's turn. A step, a trigger's action, a `command` that ran,
    a write of the pending record, a failed resource and each pause of a `waitFor` or a retry drop
    every answer. A probe's commands are written again at the turn and an answer is used only for
    the same commands; what it means is judged at the turn. (b) **What is probed ahead**: a resource
    whose kind is `steady`, its probe reading files, accounts or settings that change only when
    something changes them, and whose `retries` is 0. `package` and `upgrade` (the age of the
    index), `service`, `gitCheckout` (a remote branch), `mount`, a `command` with `unless` or
    `onlyIf` and every declared kind are probed at their turn, as a state, a network or the user's
    own program answers; the probe of such a resource takes the steady ones after it along in its
    script. Programs run as another user are all among these, so none runs ahead. (c) **How far**:
    up to the next resource the plan changes or cannot plan, the next one a planned action runs
    after, or the next `waitFor`, as what follows would be probed again anyway; a `waitFor` is
    probed by itself. Where the plan is right, no probe is run in vain, so the whole stretch is
    one script rather than 1, 2, 4. A change or failure the plan did not foresee (one resource
    undoing another) shows it is no guide here: the next script then probes 1 resource, and each
    one after it twice as many as the last. (d) **The worst case**: a script is only run when the
    resource at hand has no answer, so an apply takes no more round trips than one probing each
    alone, but for one more in (f). Where every resource changes as planned, the same round trips
    and probes; where each change undoes the next resource, the same round trips and one stretch of
    probes in vain. (e) **A probe that hangs**: those run ahead have five seconds in all, in a
    subshell the script kills then, so the resource at hand and those before the one that hangs
    have their answers. That one is not run ahead again in the run; at its turn it is probed as
    any other, and what it does there is its own. `timeout(1)` is not used, as not every host has
    it. (f) **A script that gives no answer** (the session broke, its output is cut short) is no
    resource's failure: the one at hand is probed alone, and nothing is probed ahead for the rest
    of the run. One that fails ahead of its turn fails its resource at its turn. (g) Resources are
    reported in the same order and words. A `command` with no guard has nothing to probe and takes
    no round trip before it runs.
254. **Two dnf integration targets, `fedora44` and `rocky9`** (26, 110): `fedora:44` with dnf5 and
    `rockylinux/rockylinux:9` with dnf4, systemd in both, as the two managers differ where fettle
    meets them (dnf5 removes nothing by a provided name). One Dockerfile, `images/dnf`, makes both.
    They install from a repository inside the image and from no other, so their tests are quick and
    no mirror can fail them: the distribution's packages the tests install, and small ones built
    with the image, in several versions, with a provided name, an obsoleted package, a signed one
    and one slow to install. /etc/shadow has mode 0400 there, not the family's 0000: the AppArmor
    profile of the virtual machine's kernel confines `unix_chkpwd` in a container too, and denies
    it the capability root reads a file of mode 0000 by.
255. **`reboot "if needed"` and `reboot "on change"` restart a host, and the run goes on once it is
    back** (2026-12-15; Ansible's `reboot`; revises 230). (a) **The form**: the title says when, as an
    `upgrade`'s says how, so the everyday form is one line. `if needed` restarts the host when the
    system asks, by the signs `upgrade` notes (228, 230), read by the same lines of its probe;
    `on change` only when an `on x -> restart` in its block fires, and `if needed` takes such a
    trigger too. The title is the identity, so two roles that each ask on a change of theirs share
    one restart, after the last of their sources. Where dnf's host has no `needs-restarting`, its own
    or dnf 5's subcommand, the resource cannot be planned, unless a package before it may bring it
    (229): never restarting in silence would be worse. (b) **The plan** marks it `>` and says `the host
    will reboot`, with the reason, or `the host may reboot, if upgrade safe makes it necessary` where
    a package, an upgrade, a command or a declared kind before it is to apply; the summary counts the
    hosts, `1 host will reboot.` What may be is asked again at its turn. (c) **Proof**: the host is back
    when it runs another boot than before: Linux's boot id with the time process 1 started at (a
    container's kernel outlives its restart), macOS's boot session, else the start time, ten seconds
    of which the clock may move. An answer alone proves nothing, as sshd answers while the host goes
    down. (d) **The wait**: the init is told (`systemctl reboot`, `openrc-shutdown -r now`, `reboot`);
    a session cut off there is expected, and a refusal (an inhibitor) fails the resource in its own
    words. Then every `delay` (`5s`) the connection is dropped and made again from the start: host key,
    login, `become` and its password, a key's passphrase remembered and never asked for again. It
    lasts at most `timeout` (`10m`, Ansible's 600 s). A login refused is tried again, since systemd
    refuses logins as it starts; a refused host key ends the wait. While systemd still starts the boot's
    services the wait goes on, within the same time, as a service probed then would look stopped.
    Facts are gathered again and every kept probe answer (253) is dropped; the program is not
    evaluated again. A host not back in time is `timed out` with its name, how long was waited and the
    last error, and everything after it is skipped. (e) **Once**: the pending record (39) keeps the
    boot a `restart` was asked for in, and one asked for in an earlier boot is done, whoever restarted
    the host; so an apply cut off in the wait owes nothing once the host is back. One restart does
    the work of everything that asked before it. A host that still asks afterwards is recorded with
    what asks, and is noted rather than restarted by every apply until something else asks. (f)
    **Never after a failure**: once a resource of the run has failed, the host is not restarted, since
    what failed may be what it boots by; the reboot is skipped, and a triggered one stays pending.
    (g) **Several hosts**: the wait is part of the host's apply, so it holds its place in `--parallel`
    and its batch in a `rollout`, and the next batch starts when it is back; without a rollout,
    hosts restart together, as they do everything else. `--host-timeout` bounds the wait with the
    rest, and says that the host was rebooting. (h) **Refused at plan**: `--local`, and a host whose
    boot is that of the machine fettle runs on; a login that is not root's; and a container whose
    first process is no init, which only its manager can restart. One with an init restarts if its
    manager starts it again. (i) `E0540` is a title that is neither, `E0541` `retries` (a longer
    `timeout` is what is meant), `E0542` `on change` with no `on`. There is no message, pause or test
    command: a `waitFor` after it waits for what the host must serve.
256. **What pip and npm install: the kinds `venv`, `nodeModules` and `npmPackage`, Ansible's `pip` and
    `npm`** (2026-12-15).

    ```
    venv "/srv/app/venv"                          nodeModules "/srv/app"
      packages = ["gunicorn==23.0.0"]               dev = false
      requirements = "/srv/app/requirements.txt"    owner = "app"
      owner = "app"
                                                  npmPackage "pm2"
                                                    version = "5.4.2"
    ```

    (a) **Built in, three kinds.** Each needs what a declared `kind` cannot have: packages compared
    many at once, a failed install found again, an order after the resource that writes the file it
    reads, and a missing tool left to the package that brings it. The title is the thing on the
    host: an environment, a project, a command. Ansible's one module with `virtualenv`, `path` and
    `global` choosing between them has combinations that mean nothing. `packages` takes pip's own
    notation, as a version beside each name would need a map where most programs have one or two
    names; `version` of an `npmPackage` is a `package`'s. (b) **The probe of a `venv`** is one
    program run by the environment's own Python, with the `packaging` library that pip carries: so
    names (PEP 503), versions, specifiers, extras and conditions compare as pip compares them, for
    all packages at once, with no network and nothing written (`-I -B`). An extra is met when the
    packages it adds are. A requirement with no version is met by any; there is no `latest`, as it
    would ask the index about every package. Python 3.8 is the least, for `importlib.metadata`.
    (c) **The record** `.fettle` in the environment is `making`, then `installing`, then `done` with
    the SHA-256 of the requirements file and those it includes. Another hash installs again, which
    catches what cannot be compared (a URL, an option, a comment too, harmlessly); `making` is made
    anew, `installing` finished. An environment made by hand has no record: its `packages` need
    none, its `requirements` are installed once. What is no longer listed stays, as in pip.
    (d) **Made anew** when its Python is gone, is another minor version than it was made with, or
    `python` is set and names another: compiled packages are built for one. The directory is
    emptied, not replaced, so its owner and place stay. (e) **`nodeModules`** runs `npm ci` when the
    lock file's SHA-256, `dev` or the major version of Node.js is not the one recorded in
    `node_modules/.fettle`, or when a direct dependency is not at the lock file's version. `npm ci`
    empties `node_modules` first, so a record there is gone during an install and after one that
    failed. The versions are read by `node` from JSON files, running nothing of the project's. A
    lock file is needed: without one two hosts differ. (f) **`npmPackage`** reads the version in
    npm's global directory; only `latest` asks the registry, and the version the plan showed is the
    one installed (244). A mark beside the package, made before an install and removed after, finds
    one that was cut short. (g) **The account.** Both tools run code of the packages. They run as
    `owner`, else as the account the environment or the project's directory belongs to, or for a new
    environment the owner of the directory above; as root only where that is root. A root login also
    runs the probe's Python as the environment's account, since an environment's owner can put code
    in it. The account's own home is `HOME`, for its settings and cache; one without a home it can
    write to has a temporary one. An `npmPackage` is installed by the login. (h) **A missing tool**
    is deferred to a package before (229), else the error names the package: `python3-venv` or
    `python3.12-venv` on Debian and Ubuntu, `python3` or `python3.12` on the RHEL family and Fedora,
    `python3` on Alpine; `npm` on all. (i) **Order**, with no `after`: after the packages of the
    tool, the `user` and `group`, the directory, checkout or archive that holds the place, and
    every resource that makes or edits the file that lists the packages. (j) **The system's own
    Python is refused by having no form**: where the distribution marks it (PEP 668) pip refuses too,
    and `--break-system-packages` is never passed. A distribution's package, or a `venv` with a
    `symlink` to its command, does it. (k) **Diagnostics**: E0550 an entry of `packages` that is not
    a name with extras and versions; E0551 one package twice; E0552 a `python` that is neither a
    command nor an absolute path; E0553 an `npmPackage`'s name; E0554 its `version`. Computed ones
    are refused at plan in the same words. (l) A `recurse` leaves an environment and a
    `node_modules` whole, and a `purge` keeps them. gem, Composer, cpanm, conda, Poetry, uv, yarn and
    pnpm have no kind: a `command` with a guard, or with `on` the checkout, runs them.
257. **What a run prints leaves fettle as it is printed, whatever standard output is.** The plan, and
    each host's progress, `retry` and `reboot` lines and `fettle run`'s output, are flushed one piece
    at a time (`printed`, the fan-out's writer), so `fettle apply web1 --yes > log`, `| tee` and a CI
    log show a run as it goes, as a terminal does, and lines on the two streams keep their order
    where both lead to one place. A flush per line costs nothing beside the command the line reports.
258. **`package` in `fettle.hocon` says what a project or package is, and the oldest fettle that can
    load it** (2026-12-15; completes 212). `package { name = "postgresql", description = "…",
    license = "ISC", fettle = "0.0.7" }`, the block and each field optional. (a) **`fettle`** is a
    minimum, met by that version and every later one, compared number by number; there is no range
    and no upper limit, as fettle's versions only add, and one that breaks a package could not have
    been foreseen in it. The project and every package reached are held to it by every command that
    loads a project and by `get`, `update` and `vendor`. `fmt` holds each file to the nearest
    `fettle.hocon` above it, judging nothing else there. No `.fettle` file is read first. A project is
    told "fettle.hocon:5: this project needs fettle 0.0.7 or later, and this is fettle 0.0.6; upgrade
    fettle (`brew upgrade fettle`)"; of a package, "the package `<url>` v2.0.1, needed by the
    project, needs …", or needed by the package that asked for it. The first refusal ends the
    command, as one upgrade cures them all. `get` and `update` then write nothing, and never pick an
    older tag in silence: `get <url>@<version>` asks for one. A host named in a
    directory whose `fettle.hocon` is refused is not taken for an ad hoc one. (b) **`fettle` is read
    first**: the refusal comes before any other error in the manifest, so one with fields of a later
    fettle says to upgrade and not that a field is unknown. A list is read though no field takes one, and the need holds although what follows
    it cannot be read; so it is best written early. (c) **A development build** is the version its
    tree states, the last release's, as avin's is: a package that names a release not yet made is
    refused by it. A version means something once it is released, and a suffix such as `-dev` would be
    a second form of version for the sake of fettle's own authors. (d) **`name`** is the module the
    package is imported by where the dependency gives none: the dependency's `name`, the package's,
    the URL's last segment, in that order, so `fettle-ufw` can be imported as `ufw`. It is the name
    `get`, `update` and `vendor` print before the URL, the label `get` gives a new dependency, the
    directory in `vendor/`, and what diagnostics show (`ufw@v1.2.0/main.fettle`); an error in a
    package's own manifest names the file by the URL, as the name is in it. Names are settled once
    the versions are chosen, from the chosen version's manifest. A name is letters, digits and `_`,
    not starting with a digit, and no reserved word, wherever it comes from. A dependency `update`
    adds for a package that another one names gets the `name` that one gives it. (e) **A copy in
    `vendor/` is found by the hash `fettle.sum` records**, not by a name that may stand in the copy,
    so nothing is read from a tree before the tree is checked; the directory of the dependency's
    `name` or of the URL's last segment is tried first. (f) **`description` and `license`** are kept
    for a package index and held only to being strings. **`version` is refused**: the git tag is the
    version, and a second one could disagree with it. Any other field or block is an error. (g) These
    errors have no code, like every other error of loading a project: they end the command before
    there is a program to check.
259. **A checkout waits for what the same run makes for it: its owner, its credentials, an empty
    home.** (a) **The owner**: where the host has no account of the `owner`'s name, the probe says so
    and reads nothing from `repo`. The checkout plans when a `user` of that name, a `package` other
    than `git` or a `command` before it is still to apply, by 148's rule: ` + gitCheckout /srv/app
    from <repo> branch main at ?, owner app (user not created yet)`, and the apply, which probes
    again, reads the branch. A package and a command count because their scripts make accounts
    (`www-data`, `useradd` in a script) and refusing would keep the whole host from its first run;
    `git` makes none, so the common program with a mistyped owner is caught by the plan. With
    nothing to make it the checkout cannot be planned, in fettle's words (`there is no user app on
    the host, and a gitCheckout does not create its owner: declare user "app"`), not `su`'s, which
    are in the host's language. The rule is the same for `branch`, `tag`, a pinned `revision` and
    `update = false`, whose steps give files to the owner though they read nothing. A `group` is
    not looked at: planning does not use it, and it comes before the checkout by itself. A checkout
    declared absent whose owner is gone is examined and removed by the login. (b) **Credentials**:
    a `repo` that cannot be read plans with `?` while a resource before the checkout that may be
    what git reads it with is still to apply, and the plan names it: `(file
    /home/app/.ssh/id_ed25519 is not applied yet)`. Those are, in the home of the account git runs
    as, anything in `.ssh` but `authorized_keys`, `.gitconfig`, `.config/git/config`,
    `.git-credentials`, `.config/git/credentials` and `.netrc`, and `/etc/ssh/ssh_known_hosts`:
    written, linked or edited by a `file`, `download`, `symlink` or an edit, or the `creates` of a
    `command` (`ssh-keyscan`). The home is the host's entry, and the one its `user` declares. A key
    kept elsewhere is found by the `.ssh/config` that names it. With none to come, an unreadable
    `repo` stays an error; and one that can be read shows its commit whatever is to come. (c)
    **Order**: the checkout comes after those of them a `file`, a `download` or an edit writes, wherever
    they are declared, as it comes after its owner (with no `owner`, those in `/root` and `/etc/ssh`,
    as the graph does not know another login's home); a file below the checkout's own path and one the
    program orders after the checkout are left where they are, so this never makes a cycle. A
    `symlink` is not moved, since a home's `.gitconfig` is often a link into a checkout, nor is a
    `command`. (d) **A checkout at its account's home**: `useradd -m` fills a new home from
    `/etc/skel`, for a system account too, and a checkout is never made over files (171), so the
    home of a new `user` that a `gitCheckout` of the program is at is made empty (`-k /dev/null`,
    to `useradd` and busybox's `adduser`). Leaving it out for every system account was the other
    choice: it changes homes no checkout needs, and misses the account that is not one. Taking away
    files equal to the skeleton's was another, and deletes from a person's home. An account made
    earlier keeps its files, and the checkout is refused as ever. (e) **What fills the path first**:
    a checkout to be made at a path that a resource before it, still to apply, puts something in (a
    `file` below it, a `user` with `authorizedKeys` whose home it is) cannot be planned and names
    that resource, as the apply would refuse it after changing the host. So a deploy key and the
    checkout it reads are in different directories.
260. **The plan says what a change brings along: a resource that reads a path an earlier resource
    changes is shown changing, or `*` may change, and so is each action it would start.** The probe
    sees the host before anything is applied, so a `venv` whose requirements file is in a checkout
    that moves would look in sync, and the apply, which probes it again at its turn, would reinstall
    it and restart a service the plan never named. An operator approves a plan for what it says.
    (a) **What reads a path**: a `venv` its requirements file and every file that file includes
    (`-r`, `-c`; its probe prints each as `read=`), whose SHA-256 it records; a `nodeModules` the
    lock file npm reads, whose SHA-256 it records, its `package.json`, and an `npm-shrinkwrap.json`
    that would take over from a `package-lock.json`; a `command`'s `creates` and `removes`; an
    archive's `creates`; a `lineInFile`, `blockInFile`, `replaceInFile` or `iniSetting` its file; a
    `recurse` its tree, of which only an archive's unpacking bears on it (it leaves a checkout, an
    environment, `node_modules` and what other resources declare whole). Not counted: a `file`,
    `directory` or `archive` `source`, which is on the operator's machine; an archive or `download`
    from a `file://` URL on the host, pinned by its `sha256`, so what the URL holds does not change
    its plan; a `file`'s own path, as it declares its whole content and a checkout leaves a file it
    does not track alone, so a `.env` in a checkout would be cried wolf on at every deploy. (b)
    **What writes a path**: a `file`, `symlink`, `download`, `directory`, `purge`, `gitCheckout`,
    `venv` and edit at their path, an archive also at its `into`, a `nodeModules` at its
    `node_modules`, when the plan found them to change content: made, removed, or changed in more
    than `owner`, `group`, `mode` and `fileMode`. A `command` or a `package` writes what it writes;
    it is not counted, or every resource after a command would be in doubt. (c) **Certain where the
    plan can tell**: the very file a `venv` or a `nodeModules` hashes, rewritten by a resource before
    it (a `file`, an edit), changes the hash, so the resource is shown as a change: ``~ venv /opt/app
    it reads /srv/app/requirements.txt, which `file /srv/app/requirements.txt` changes first``; a
    `creates` removed, or a `removes` made, at that path, runs a command whose only guard it is (``>
    command reindex  `file /var/lib/app/reindex` makes its `removes` /var/lib/app/reindex
    first``; removals apply last, so a `creates` is seldom removed before its command); a
    `creates` rewritten or made, or a `removes` removed, cannot, and nothing is shown. Everything
    else may: ``* venv /opt/app  may change: it reads /srv/app/requirements.txt, in `gitCheckout
    /srv/app`, which changes first``; a command `may run`; what reads a path of a resource that may
    change itself may change (`which may change first`). A checkout's new commit is not compared:
    the host has only the objects it fetched before, and a plan may not fetch into the checkout,
    which writes its object store and refs, while a fetch elsewhere would download the project at
    every plan. (d) **Actions**: a trigger none of whose sources changes for certain and one of
    which may is shown `* service app  restart if venv /opt/app or nodeModules /srv/app changes`
    (`: the host may reboot` for a `reboot`), unless a certain action on its target does its work;
    the apply runs it as its trigger fires. (e) **Counts and status**: the summary adds `2 resources
    may change, 1 action may run.` after the certain counts, of which they are no part; a host a
    `reboot` may restart so is counted as one that may reboot. A `*` line never stands alone, as a
    resource before it changes for certain, so `plan` exits 2 exactly when it would without them,
    and a program in which nothing reads what changes plans as it would without this decision, with
    no `*` line and no added round trip: every link is found from the one probe. (f) **Apply**: a
    resource that follows another is probed again at its turn whatever happened before it. (g)
    **The apply's count** (`web1  [4/4]  changed 4`) takes in what the plan showed, `*` lines
    included, and every resource and action that did work the plan did not show (a resource a
    `command` before it changed), so it never shows more done than the whole: an item is got to
    unless a failure skipped it, an action that may run and was not wanted is got to, and an action
    run in place of a planned one on the same resource (a restart for a reload) answers for it. `*`
    is not `?`, which marks what a run of part of the program leaves undone.
261. **A package can carry an example project of itself: a directory with its own `fettle.hocon` is
    another project, and a dependency can name a package by `path`** (2026-12-15; completes 212).
    An example holds hosts (`group web`, `apply web -> …`), which no package may declare (`E0158`),
    so it cannot be part of the package; and it cannot name the package it stands in by `git`, as a
    dependency on its own repository is circular: its `fettle.sum` is inside the tree whose hash it
    records. (a) **A directory below a project's root
    that holds a `fettle.hocon` is a project of its own**, and the walk that reads a project goes
    round it as it goes round the root's `vendor/`: `check`, `plan`, `apply` and every loading
    command, the package's own `fettle check` and the reading of a fetched package's tree alike.
    This is Go's rule for a nested module. The tree's hash, the cache and `vendor/` still hold the
    whole tree, as fetched. `fmt` with a directory formats every `.fettle` file below it, those of
    the projects below it included, but no project's `vendor/`: formatting is of files, and a
    package's `fettle fmt --check` in CI covers its example. (b) **`path`**: `ufw { path = "../.." }`,
    with an optional `name`, names the package whose root is that directory, relative to the
    directory of the `fettle.hocon` that says it, or absolute. It takes no `version` and no `git`,
    each an error naming the line: a path is the directory as it stands, with no tag. Cargo's `path`
    also takes a `version`, which crates.io uses once the path is stripped on publishing; a fettle
    package is published by tagging its tree, manifest included, so there is nothing to strip. (c)
    **It is read where it stands, on every load**, its files under `ufw@path/` in diagnostics, and is
    not in `fettle.sum`: a hash would be stale after every edit, and the directory is the author's
    own working copy, as a project's own files are. What its manifest asks for by `git` is chosen
    with the project's needs by minimum version selection and recorded in the project's
    `fettle.sum`; its own `fettle.sum` and `vendor/` are not read. (d) **A package fetched by git
    may name no `path`**: the path is on its author's disk, not on the fetcher's. It is refused when
    the package is reached, naming it and who needs it (`the package <url> v0.1.0, needed by the
    project, depends on lib by path = "../lib"; …`). Go keeps `replace` to the main module for the
    same reason; npm's `file:` has no such guard and breaks on install. (e) **`get`** resolves
    through path packages and prints them as `ufw <directory> (path)`; `get <url>` adds git
    dependencies only. **`update`** passes path packages by, and naming one is an error (it has no
    version). **`vendor`** copies only git packages: a path package is on this disk already, and is
    read from its path while `vendor/` exists, as Cargo's `vendor` leaves path crates. (f) **Errors**,
    each naming the dependency's `file:line`: a path that does not exist, that is no directory, or
    whose directory has no `fettle.hocon` (a package's root holds one); a package whose own name (its
    `package.name`, else its directory's) is not the dependency's label, which catches a path that
    leads to another package than meant, `name` still importing it as another; a path that names the
    project itself, or a circle of path packages, shown as the chain of directories; one directory
    named both by `git` and by `path`; the same `path` twice. Like the rest of loading's errors
    (258 g) they have no code. (g) Go's `replace`, which makes a directory stand for a URL through
    the whole build so that a local change to a package other packages need can be tried, is not
    taken: a path package and a git package of one name are two packages, and the project is told
    so (`two packages are named ufw`).
262. **A function and a top-level `val` may be `private`; a `match` arm's value may start under its
    `->`; a list's element is `xs.get(i)`, a `T?`.** Each closes a gap met writing a package. (a)
    **`private`** stands before a function (`private confOf(name: string) -> string = …`) and a
    top-level `val` (`private val suffix = ".conf"`) with the meaning it has on a role and a kind:
    the declaration is usable from every file of its module and from nowhere else, so a package's
    helpers are not its API. Importing one is `E0232`. A `val` in a block is never importable, so
    `private` there, like `private` before `data`, `group` or anything else, is a syntax error.
    `fettle fmt` keeps the word. (b) **An arm over lines**: in a `match` whose arms stand on lines of
    their own, an arm whose line ends at its `->` takes its value alone in the indented block under
    it, exactly as a value after `=` does (decision 237): an `if` over lines, a call chain broken
    before its `.`, or a `match` may stand there. An arm ending at `->` with nothing under it is
    `E0150`. `fettle fmt` writes an arm whose line would pass 80 columns with its value alone on the
    line under the `->`, where it fits there; else after the `->`, broken as a value after `=` is,
    an `if` going under the `->`; and puts a value written under its `->` back after it where the
    line fits. A `match` in an arm stays after its `->`, its arms on the lines under it. (c) **A
    list's element**: `xs.get(i)` is the element at index `i` from 0, a negative `i` counting from
    the end (`xs.get(-1)` the last), and `none` past either end or on an empty list, so it is a `T?`
    taken apart as any optional value is (`orElse`, `match`). It is the lookup a map has
    (`m.get(k)`), so a list and a map are read the same way, and no lookup can stop a plan. There is
    no `xs[i]`: a `[` written against a name or a closing bracket is `E0600`, whose help writes
    `.get(i)`; and no `first`, `head` or `last`, which `E0202`'s help writes as `get(0)` and
    `get(-1)`. Indexing that fails at run time, or a check-time error for a known index, would be a
    second way to do one thing, and one that can stop a plan on an empty list. `+` joins two lists
    of one element type, the left one's elements first, and `[]` joins any list on either side.
263. **`host.codename` is the release's codename, a `string?`** (2026-12-16; extends 249). Debian's
    and Ubuntu's own apt repositories, and Docker's, are laid out by codename (`bookworm`, `noble`),
    so a role adding one writes `suites = [host.codename.orElse("stable")]` or takes the codename
    apart with `match`. It is `VERSION_CODENAME` from `/etc/os-release`, read by the facts script
    with `ID` and `VERSION_ID`. Fedora writes it empty, and RHEL, Rocky, Alpine, Arch and macOS lack
    it: each is `none`, as a codename one distribution lacks is ordinary and a `string` that stopped
    the plan would hide the case from `check`. The integration targets give `bookworm` (Debian 12),
    `noble` (Ubuntu 24.04) and `resolute` (Ubuntu 26.04), and `none` on Alpine 3, Fedora 44 and
    Rocky 9. Facts an earlier fettle wrote lack it, and a program that reads it is refused (E0490),
    as 249 (g) says. Ubuntu's `UBUNTU_CODENAME` is not read: on Ubuntu it is the word
    `VERSION_CODENAME` holds.
264. **The branches of an `if` and the arms of a `match` are one type, joined one way** (2026-12-16;
    a bug found writing the Docker package, where `match f` with `none -> []` and `x -> [x]` was
    refused while the same `if` checked). One join gives both their type, in any order of the
    branches or arms: an empty list or map takes the type of a list or map in the others; `none`
    beside a `T` makes a `T?` (181: an absent value is `none` of a `T?`), beside a `T?` stays that
    `T?`, and beside only `none` is `none`; a branch or arm that is a `fail(…)` gives no value and is
    left out of the join. Two types neither of which fits the other are E0203, naming both.
265. **`fmt` puts a value under its `=` or `->` where it reads narrower or breaks only at its
    operators there** (found writing the postgresql package; completes decision 215(a)). A value
    after the `=` of a `val`, a field, an action or a function header, or after a `match` arm's
    `->`, that does not fit on the line goes on the lines under it, a level in, the `=` ending its
    line, in three cases. (a) It is an operator chain whose first operand would break after the `=`
    but fits whole under it, so the chain breaks only at its operators:
    `private hasAny(xs: [string]) -> bool =` then `  xs.filter(x -> …).length()` and `    > 0`,
    and `… -> string =` then `  settingsHeader` and `    + names.map(…).mkString("")`, never the
    first operand hanging on the header line. (b) A line written after the `=` would not fit, and
    the widest line written under it is narrower: a string too long for the line after its `=`
    stands alone under it (`val message =` then `  "…"`), so no line `fmt` writes is longer than
    one written so by hand. (c) It is a chain of method calls whose first call (with what it is
    called on and the fields read after it) would not fit after the `=` but fits whole under it, so
    the chain breaks only before its calls, as 237 (g) breaks one: `… -> [string] =` then
    `  mounts.map(m -> source(m))`, `    .filter(s -> named(s))` and `    .unique()`, never the
    receiver alone on the header's line or the first call's arguments broken there with the other
    calls hanging under them. Otherwise the value stays after the `=`, broken as decision 215 breaks
    it: a bracketed list or call keeps its `(` or `[` on the `=` line, and a chain whose first
    operand fits after the `=` breaks there. Each layout is measured by writing it, so the choice
    holds for whatever the value holds; a value written under its `=` that fits after it is joined.
    A `match` and an `if` keep their own placement (decisions 215, 262).
266. **One user in one group: the kind `groupMember`, Ansible's `user` with `append: yes`**
    (2026-12-16). (a) **Shape**: `groupMember "docker"` with `user = "deploy"`; the title is the
    group, `user` (required) the account, and `present`. `user`'s `groups` (exclusive, 43) stays
    for a user the program declares whole, and `group` has no member list; this kind puts one user
    in one group without owning either, as `usermod -aG docker deploy` does: a package's group for
    an account it did not make, a cloud image's `ubuntu`, `root`. It is 245's pattern: one item
    beside an exclusive list. (b) **Identity**: the group and the user, so one group holds several
    members and one user is in several groups; it is named `groupMember docker deploy`, the user
    unquoted as the group is. Two declarations of one membership merge when identical and are
    `E0401` when they differ (`E0218` in a role). (c) **The probe** reads the user's entry and
    the group's with `getent` (or `/etc/passwd` and `/etc/group`), as `user` and `group` do. The
    user is a member when the group's member list names it, or when the group is its primary
    group, which is what the kernel grants. (d) **Present**: a user not a member is added
    (`+ groupMember docker deploy`), by `usermod -a -G docker deploy` with the shadow utilities
    (Debian, Ubuntu, Fedora, Rocky, Alpine with `shadow`) and `addgroup deploy docker` with
    busybox (Alpine). (e) **Absent**: a listed member is removed (`-`), by `gpasswd -d deploy docker` or `delgroup deploy docker`; the
    group's other members and the user's other groups stay. A missing user or group has no
    membership, so it is in sync. A primary group is never taken away: it is the user's `group`
    field's to change, so an absent membership of the user's primary group cannot be planned
    (`docker is the primary group of deploy, which a groupMember does not take away`), whether or
    not the member list names it too, as removing it from the list would leave it a member still.
    (f) **A user or group not there yet**: a membership comes after the `group` of its
    title and the `user` it names. A present membership whose user or group the host lacks is
    planned as `+ … no user deploy yet` (or `no group docker yet`, or both) while a resource
    before it that may make it is still to apply, and the apply's probe, made again, finds it; else it
    cannot be planned, naming what to declare (`there is no group docker on the host, and a
    groupMember does not create one: declare group "docker", or the package that makes it`). What
    may make a user is a `user` of that name, a `package` or a `command`; a group a `group` of that
    name, a `package` or a `command`, as 259 counts them, since packages' scripts make accounts and
    groups (Docker's makes `docker`). (g) **The hosts**: what `user` and `group` support, so a host
    with neither the shadow utilities nor busybox (macOS) cannot be planned when a membership must
    change, in the words `user` uses. (h) **Beside `user`'s `groups`**: both would own the user's
    supplementary groups, one setting them to its list on every run and the other adding to it, so
    the graph refuses a membership of a present `user` of that name that declares `groups`
    (`E0465`, both positions shown), present or absent and whether or not the list names the
    group, as 245(i) refuses a key beside `authorizedKeys`. A `user` that leaves `groups` unset,
    or only sets its primary `group`, is fine.
267. **A list in `sh"…"` splices as words; a `path` widens to a `string`; a statement arm may be
    `fail …`** (user, 2026-12-16; three gaps met writing the Docker package). (a) **A list in shell
    text**: an interpolation of a list in `sh"…"` or `sh"""…"""` that is a whole word outside quotes
    (the text's start or unescaped white space before it, the text's end or white space after it)
    stands for its elements, each quoted as one word as an interpolation is (decision 27), with a
    space between, as `cmd"…"` splices one (decisions 208, 213, 217); an empty list stands for no
    word. So `val args = ports.map(p -> "--publish=$p")` and `docker run -d --name $name $args nginx`
    run `docker run -d --name web '--publish=80:80' nginx`, and `fettle graph` shows the run as
    that text. The elements are what a single interpolation may be, `[string]`, `[path]`, `[int]`
    and the like; a list of lists is E0203. A list inside `"…"` or `'…'`, or joined to other text
    (`x$args`, `$a$args`), has no one place for its words and is E0287, as in `cmd"…"`, labelled
    `inside quotes` or `joined to other text`, whose help writes white space around it or a
    `mkString` for one word. A secret in a list is E0209, as a secret anywhere in a command's
    arguments is. (b) **A `path` widens to a `string`** wherever a string is wanted, the converse
    of decision 11: a `string` parameter, a record's field, a kind's `string` field (and `content`,
    a string or secret), `+` beside a string, and an interpolation take a path as its text, and a
    `[path]` is a `[string]`, at any depth. A list of a path and a string, `["--env-file", f]`, is
    a `[string]` in either order, and the join of a path and a string in the branches of an `if`
    and the arms of a `match` (decision 264) is a `string`, as is that of `[path]` and `[string]`:
    the later items, branches and arms are checked against the first's type with each `path` read
    as `string`, so a literal there is a string and need not be absolute. A path equals and orders
    against the string of its text, and a string's methods take a path. Two paths stay a `path`,
    where a path is wanted a path stays one (a `file` title, `p.dirname()`), and two paths are not
    joined by `+` (`pathJoin` does that). `.stdin(…)` and `secret.concat` keep taking a string or a
    secret only. (c) **A `match` statement's arm may be `pattern -> fail message`** on the arm's
    own line, `fail(…)` alike, in any place among the arms: where it is taken the host's plan stops
    with the message (E0315), as a failing arm of a `match` expression does, and it adds no value.
    Its message is a `string` (E0203), the arm's pattern binds names the message may use, and the
    `match` must still cover every value (E0204). `fettle fmt` keeps it on its line; an arm with a
    block still ends its line at the `->`.
268. **A kind names the parameters that identify it beside its title: `key`** (user, 2026-12-16;
    revises 203's "its identity is kind and title"). (a) **Syntax**: a kind's parameter written
    `key name: T` identifies its resources together with the title, so
    `kind pgExtension(name: string, key database: string)` lets one host hold `pgExtension
    "pgcrypto"` in several databases. `key` is a word only before a parameter's name, so a
    parameter may still be named `key` (`key key: string`); `fettle fmt` keeps it; only a kind's
    parameters take it. A kind with none is identified by its title alone, as before. (b) **Types**:
    a `key` parameter is a `string`, a `path` (made normal) or an `int` (`E0332`), the text a plan
    names it by, so never a secret, an optional value or a collection; it may have a default,
    which a resource leaving it unset is identified by. The title is marked by nothing: it
    identifies already (`E0333`). (c) **Names**: a keyed resource is named by its kind, its title
    and each `key` parameter as `name=value` in the kind's order, the value quoted when it is empty
    or holds a space, a quote, a backslash or a control character, and cut short past 40
    characters in messages as a long key is: `~ pgExtension pgcrypto database=app`, `E0218`,
    `E0401`, `fettle graph`'s edges and triggers. The comparison uses every value whole, quoted the
    same way, so no two lists of values make one identity. (d) **Clashes**: two declarations clash
    only when the kind, the title and every `key` value match; then they merge when identical and
    are `E0401` when they differ, `E0218` in a role where each value is written as a literal (or
    left to a literal default), the graph comparing the rest once evaluated. (e) **References**: a
    resource is named from `on … -> action` and `after …` by the `val` bound to it, which holds
    its whole identity, so `val app = pgExtension "pgcrypto"` with `database = "app"` and then
    `on app -> restart` is that resource and no other of its title; a pending action records the
    key beside the title (decision 214) and is read back as the same resource.
269. **A probe takes a secret on its standard input** (user, 2026-12-16; revises 205's "never a
    secret" and retires `E0281`). (a) **Syntax**: as `apply` does, `probe = cmd("pgcheck",
    name).stdin(password)`; a secret stays refused in a probe's arguments (`E0209`) and in `show`
    (`E0210`). (b) **The batch probe** (decision 28): the probe script holds no secret. Each
    command given one reads it from the script's own standard input, the transport's `input`
    (decision 29), which after decision 211's script, or `sudo`'s password, carries one line per
    such command in the script's order: printable ASCII but `\` as it is, every other byte as `\0`
    and three octal digits. The script reads every line with `IFS= read -r fettle_in<n>` before
    `begin` (exiting with 125 where one is missing, so no command runs on a short input), and pipes
    each back to its command with the shell's own `printf '%b'`, a builtin, so the secret is in no
    process's arguments and in no environment, `ps` showing only `/bin/sh -c <script>`. One command
    given two secrets is two probes, never answered from the other's run. (c) **Reports**: the plan
    still shows the parameter as `(secret)`; a probe's output may repeat what it read, so the text
    of the secret is written `(secret)` wherever the resource's `show` and a part that stops
    (`its `ok` stopped: …`, `it did not converge: …`) would hold it, and a probe given a secret that
    cannot be run (126, 127) has its error output withheld, as `apply`'s is. Inside `as "user"` the
    probe runs through `su` with the secret on its input, as `apply` does.
270. **A shell word ends at an operator; `fail` may stand under its arm's `->`; a binding may share
    a kind's name; `fmt` breaks a function value's body** (2026-12-16; four bugs met writing the
    Docker package, each against a rule already decided). (a) **Word boundaries in shell text**
    (completes 267 (a)): a list in `sh"…"` is a whole word where, outside quotes, the text's start,
    white space or a character after which a command starts (`;`, `&`, `|`, `(`) stands before it,
    and the text's end, white space or a character that ends a word (`;`, `&`, `|`, `)`, `<`, `>`)
    after it, so `for x in $xs; do echo "$$x"; done`, `($xs)` and `$xs | wc -w` splice it. After
    `<` or `>` it is a redirection's one target and after `)` it is joined, so both stay E0287, as
    does an escaped `\;`. (b) **`fail` under its `->`** (completes 267 (c) by 262 (b)'s rule for
    an arm over lines): a `match` statement's arm whose line ends at `->` may hold `fail message`
    alone in the indented block under it, the same arm as one written after the `->`; a statement
    after that `fail` in the block is a syntax error. `fettle fmt` writes it after the `->` where
    the line fits and under it where only that fits, as it places an expression arm's value. (c)
    **A binding may take a kind's name** (narrows 76): a kind is named only before a resource's
    title, where no value stands, so a parameter, a `val`, a lambda's parameter or a pattern's
    binding named as a resource kind of the module or an imported one is no shadowing:
    `kind container(name: string, image: string)` beside `kind image(name: string)`, as `user`'s
    field `group` beside the kind `group`. Every other top-level name stays E0246. (d) **A function
    value over lines** (completes 265): `fettle fmt` writes a function value too long for its line
    with its parameters and `->` on the line and its body after them broken as a value after `=`
    is: a call at its arguments, an operator chain at its operators, a method chain before each
    call; a body that cannot break (a long string) stays on its line. A function value inside a
    call that breaks stands on its own line among the arguments. One after a field's `=`
    (`replacement`) is never moved under the `=`, where no line end may follow outside brackets.
271. **`private data`** (user, 2026-12-16; extends 262 (a)). (a) **Meaning**: `private` before
    `data` (`private data Opts(mode: Mode)`, `private data Mode` with its variants) keeps the type
    inside its module as it keeps a role, a kind, a function or a `val`: every file of the module
    names it, builds it and matches its variants; importing it from elsewhere is `E0232`, and its
    variants are not found by name outside the module, where a variant of a type no import names is
    otherwise found (decision 250). `fettle fmt` keeps the word. (b) **A private type in a public
    signature** is `E0334` at the type that names it: a declaration other modules may import (a
    function's parameters and result, a role's or a kind's parameters, a type's fields and its
    variants' fields, and a top-level `val`'s value) may not hold a type private to its module, at
    any depth (`[Mode]`, `Mode?`, `{string: Mode}`). A user would be handed a value whose type it
    cannot write in its own parameters and whose variants it cannot match, so the type would be
    private in name only. The message names the declaration, the part and the type (`the function
    `pick` is not private, but its parameter `m` is of the private type `Mode``), and the help
    gives both ways out: make the declaration private too, or the type not private. A private
    declaration may hold a private type anywhere.
272. **A backslash ending a line of `sh"""…"""` or `cmd"""…"""` is the shell's line continuation**
    (user, 2026-12-16; narrows `E0112` in those two forms). (a) In `sh"""…"""` a `\` that ends a
    line passes to the shell as written, the `\` and the line end in the script, so a command copied
    from a shell script reads the same: `docker run -d \` then `  --name web nginx`. The shell joins
    the lines; an interpolation's place (decision 267 (a), 270 (a)) is read as the shell reads it,
    the `\` and line end taken out, so `$args \` then `  nginx` keeps `$args` a whole word and
    `x\` then `$args` joins it to `x` (`E0287`). An escaped `\\` before a line end is the same text,
    and `fettle fmt` writes it as the bare `\`. (b) In `cmd"""…"""`, which runs no shell, the same
    `\` does what the shell would: the `\` and the line end are left out and the line meets the next
    past its margin, so `ab\` then `cd` is the word `abcd` and `run \` then `  -d` two words. In
    single quotes both are text, as in the shell; a `\` before anything else stays text, as
    before. (c) A `\` ending the line before the closing quotes has no line to continue onto and is
    `E0112` `a backslash ends the text`; in a plain `"""…"""` text and on any one-line string it
    stays `E0112` `a backslash ends the line`, as those hold no command.
273. **`json`, a value of any JSON type** (user, 2026-12-16; a gap met writing the Docker package,
    whose `daemon.json` mixes strings, bools and objects, which a map, its values one type, cannot
    hold). (a) **The type** `json` is a string, int, bool, `none` (null), or a list or map of them,
    nested; `daemon: {string: json} = {}` takes `{ "storage-driver": "vfs", "live-restore": true,
    "log-opts": { "max-size": "10m" } }`. (b) **A literal becomes one by the expected type only**
    (decision 11's path): where a `json` (or `json?`) is expected, a list literal's items and a map
    literal's values are each checked against `json`, so each may be of its own type, and a map
    literal's keys against `string`; the branches of an `if` and the arms of a `match` that 264's
    `joined()` cannot join are a `json` where one is expected and each is one. Where no `json` is
    expected a literal infers exactly as before (`{ "a": "x", "b": true }` stays E0203). (c) **What
    converts**: a value whose type is `string`, `int` (fettle's one number type), `bool`, `path` (its
    text, as 267b widens it), `none`, `json`, an optional one of these (`none` is null), and lists
    and maps by `string` keys of them at any depth; a value keeps its own representation, so nothing
    is copied. Refused, E0203 with help naming what converts: `mode`, `duration`, `size`, `version`
    (each would be a string whose type the reader loses; write the string), a `data` record or
    variant (a record's JSON shape is the encoders' business, decision 188; a `json` is plain data a
    program writes as a literal), `Set`, a tuple, a map by `int` keys (JSON's keys are strings), a
    `Command`, a reference. A `secret` at any depth is E0210, whose message says a `json` is written
    as plain text, as every encoder refuses one (188): a `json` has no secret
    place to go. (d) **Uses**: passed on as itself; `==` and `!=` against a `json` or any value that
    converts (by value); `toJson`, `toPrettyJson`, `toYaml` write it, and `toToml`, `toIni` take it
    with its shape checked when written (E0272 at evaluation for a non-table). Not ordered, not
    interpolated (E0203, help `${x.toJson()}`), and not read into: no `get`, as nothing yet needs a
    value back out of a `json` a program built itself; reading arrives with a use that needs it.
    (e) **Key order** is the map's own, the order its literal is written in, as every fettle map
    keeps it: stable across runs, so a file of `toPrettyJson` replans clean, and it is the order the
    author chose for a file a person reads; sorting would reorder what the user wrote for no gain.
275. **A repository's signing key is fetched by fettle, not by the host** (user, 2026-12-16; revises
    53's and 241(b)'s "the host fetches `key` with `curl`, else `wget`"). A minimal host has neither,
    and declaring `package "curl"` first cannot help, as every package comes after every repository
    (E0402). (a) **An `https://` or `http://` key** of an `aptRepository` or `rpmRepository` is
    fetched at apply by the machine running fettle, with avin's own HTTP client (no `curl`, no new
    dependency): redirects followed, a status other than `2xx` an error as `curl -f` makes it, 30
    seconds to connect and 60 for the whole fetch, at most 1 MiB. Its SHA-256 is checked there
    against `keySha256`, and an rpm key's armor too, before any step runs, so a key that is not the
    pin writes nothing. The step that writes the repository reads the key from its standard input
    (`cat >"$t"`) and never names the URL; apt's `.asc` or `.gpg` is chosen by the same first 64
    bytes the host once read. (b) **Errors name the URL**: `the key at <url> cannot be fetched:
    <why>` (the server's status, a timeout, a refused connection), `the key at <url> has SHA-256
    <actual>, not the pinned <expected>`, `the key at <url> is not ASCII-armored, as rpm imports a
    key`. (c) **A `file:///` key is a file on the host**, as a `file:///` repository is to apt and
    dnf: the host copies it with `cat` and checks it with its own SHA-256 tool, the one the probe
    already uses, so it serves a host that reaches no vendor, the key put there by a `file`. (d)
    **Probing stays on the host**: the key file's hash is read there, the plan line is unchanged,
    and a key already matching its pin is not fetched. (e) `download`, `archive` with a `url` and a
    `waitFor` URL still fetch on the host, by their own decisions (48, 101, 235): they are about
    what the host reaches, and their plan says so when the host has no fetcher.
278. **Fragments: a template renders another with `render(…)`, Jinja's `include` and `macro`**
    (user, 2026-12-16; extends 17). (a) **`render("part.tmpl", name = value, …)` is an expression
    like any other**, so it stands inside a template's `${…}` too; its path is read relative to the
    file that calls it, a template's own directory for a template, and its arguments are checked
    against the fragment's `@params` at `fettle check`, a wrong one reported at the calling line.
    That is Jinja's `include` and, as a fragment's parameters are typed, its `macro`: there is no
    `@include` or `@macro`. Jinja's inheritance (`extends`, `block`) is not provided: a page made
    of a common skeleton is the skeleton rendering fragments, or each page rendering the shared
    head and foot. (b) **A template that renders itself**, directly or through other templates or
    functions, is `E0345` `this template renders itself, and a template's text must come to an
    end: a.tmpl -> b.tmpl -> a.tmpl`, at its first `render`, each later step labelled; templates
    join the call graph of 215's cycle check under their paths. (c) **An interpolation alone on its
    line** (only blanks before it, a line end or the end of the template after it) indents every
    line of its text after the first by those blanks, so a fragment dropped into YAML, nginx or
    Caddyfile nesting lines up; a line of the text that is empty stays empty, and one line end
    ending the text (`\n` or `\r\n`) is left out, as the template's line has its own; on a last
    line with no line end of its own, the text's stays, so `# head` then `${cfg.toYaml()}` at the
    end of a template still ends with one. Anywhere
    else an interpolation's text goes in as it is. `@if` and `@for` blocks are not interpolations
    of the text and are not indented; a `${…}` alone on a line inside one is. (d) **`indent(n)`**
    is Jinja's `indent`: `n` spaces before each line after the first, empty lines left empty; a
    width below zero is `E0346`, at `check` for a literal and at evaluation otherwise.
279. **The functions an Ansible user reaches for in Jinja** (user, 2026-12-16; extends 3.6's
    functions). Each is a method in fettle's camelCase, and each Jinja name the user might write
    is in E0202's map, whose help says `fettle calls it …`. (a) **New on `string`**: `sha1()`,
    `sha512()`, `md5()` (hex digests, beside `sha256()`); `passwordHash(salt)`, crypt(3)'s
    SHA-512 hash `$6$salt$…` with 5000 rounds, as glibc and `openssl passwd -6` write it, the salt
    1 to 16 characters of `./0-9A-Za-z` (`E0347`), and on a `secret` it is a `secret` whose hash
    is made from the password's text when a run needs it; `splitLines()` (Python's
    `splitlines`); `shellQuote()` (Python's `shlex.quote`); `urlEncode()` (percent-encoding, `/`
    kept); `toBool()` (`true`/`yes`/`on`/`1`, `false`/`no`/`off`/`0`, any case, anything else
    `E0349`, never a quiet false); `fromJson()` to a `json` (273), a number with a fraction
    refused as fettle has no fractions (`E0353`); `isIpv4()`, `isIpv6()`, `network()` (`10.1.2.3/24`
    to `10.1.2.0/24`) and `inNetwork(cidr)`, a malformed address or network `E0348`. Each reading
    of a literal is checked at `fettle check`, computed text at evaluation, as `toInt` is. (b)
    **New on maps**: `mergeDeep(other)` (Ansible's `combine(recursive=true)`; `merge` is
    `combine`), `entries()` (`dict2items`, as `(key, value)` pairs), `urlEncode()` (a query
    string, a space `+`). **On lists**: `toMap()` of pairs (`items2dict`, a later key winning),
    `min()`, `max()` (`T?`, `none` for an empty list, as `get` is), `sum()` of ints, `zip(other)`.
    (c) **Already there under fettle's names**: `toBase64`/`fromBase64`, `sha256` (`hash`),
    `merge` (`combine`), `orElse` (`default`), `unique`, `sort`, `sortBy` (`sort(attribute=…)`),
    `flatten`, `get(0)`/`get(-1)` (`first`/`last`), `length` (`length`, `count`), `trim`,
    `replace`, `split`, `basename`, `dirname`, `toPrettyJson`, `toYaml`, `toInt`, the regex
    functions (`regex_search` is `find`, `regex_findall` `findAll`, `regex_replace` `replaceAll`);
    `selectattr`, `rejectattr` and `map(attribute=…)` are `filter` and `map` with a function
    (`users.filter(u -> u.admin).map(u -> u.name)`). (d) **Deliberately absent**: `random`,
    `shuffle` and a random salt, as a plan must say the same thing every time it is made: a
    random value would change a file or a password on every run; `float`, as fettle's one number
    type is the int; `from_yaml`, as avin has no YAML reader yet.
276. **A kind's parameter may name another resource: `ref K`** (user, 2026-12-16; a gap met by
    the Docker package, whose containers' networks were removed before the containers on them).
    (a) **Syntax**: a kind's parameter's type may be `ref K`, `K` a resource kind, or a list or an
    optional value of one at any depth (`networks: [ref network] = []`, `main: ref network?`).
    `ref` is a word only where a type is written and a name follows it, so a parameter, a value or
    a type may still be called `ref`; `fettle fmt` writes `ref K` with one space. (b) **Values**:
    a reference is written as the named resource's title, `networks = ["n2"]`, and is a `string`
    everywhere: a resource's field takes one, and inside the kind's body the parameter is its title
    (a list of them a `[string]`), so `sh"…"`, `cmd"…"` and interpolation use it as before; a
    `path` given widens to its text (267b). (c) **Order**: the resource comes after every resource
    of the kind `K` the host declares with that title, declared before or after it; `fettle
    graph` gives the edge as ``its `networks` names it``. It is an edge the program wrote, as
    `after` is, so a directory's copied entries follow it (163), and a removal turns it round by
    4.4's rule 5 as every edge does (135): both removed, the referring one goes first (the
    container, then its network); the named one removed and the referring one kept, the referring
    one first; the referring one removed, after the named one, as every removal comes last. A
    title of a kind whose title is a `path` is made normal before it is compared. A resource
    naming itself is no edge; two naming each other are E0402's cycle. (d)
    **A title the host does not declare names nothing and is no error or warning**: the resource
    may exist outside the program (Docker's own `bridge` network), as a built-in's `owner` naming
    an undeclared user, or a path in an undeclared directory, orders after nothing and says nothing.
    (e) **A kind with `key` parameters** (268) is named by its title alone: where several of its
    resources on the host share that title, the reference orders after each of them. The order is
    then never wrong, only stricter than one of them needs, and no syntax is needed for the case;
    one that must name exactly one keyed resource uses `after` and the `val` bound to it (268 (e)).
    (f) **Errors**: `K` that is no kind the module sees, built-in, its own or imported, is E0335
    (`there is no resource kind `netwrk` for `ref` to name`, help the nearest kind's name or what
    `ref` names); `ref` anywhere but a kind's parameter, a list or an optional of one (a role's,
    a function's or a type's parameter, a function's result, a map's key or value) is E0336, its
    help to write `string`, since only a resource's field orders anything.
290. **A function's parameters take a tuple apart, as `for`'s pattern does** (user, 2026-12-16;
    a gap met writing the template tests). `env.entries().map((k, v) -> "$k=$v")`. (a) **Syntax**:
    a parameter is a name, `_`, or, in parentheses, a tuple of parameters at any depth:
    `x -> …`, `_ -> …`, `(k, v) -> …`, `((host, port), weight) -> …`, `((k, v)) -> …`. Only these
    shapes: a parameter cannot test a value (no literal, variant or `|`), as a function given to
    `map` must take every element. (b) **Telling one parameter from several, by `for`'s rule**: a
    collection function gives its function one value, the element. One parameter binds it whole, a
    tuple too, as `for x in` does (`(x) -> …` is `x -> …`); several bind the parts of a tuple
    element, as `for (k, v) in` does, so `(k, v) -> …` is `((k, v)) -> …`. Parameters that do not fit
    the element are `for`'s error, E0203 (`a pattern of 3 values cannot match a `(string, int)``);
    no parameters at all is E0239. (c) **A `replacement` function** (`replaceAll`, `replaceInFile`)
    is given one `string` for each group, not a tuple: each parameter is a name or `_` for a group
    it does not read; a tuple there is E0381. (d) `fettle fmt` writes the parameters as they were
    written, one name without parentheses.
291. **A `val` may have its type written: `val ports: [int] = []`** (user, 2026-12-16; a gap met
    writing the template tests, where a function `nothing() -> [int] = []` stood in for it).
    Everywhere a `val` binds a value: at the top of a file, `private` or not, in a role's or a
    function's block, and in a kind's block. (a) The type is checked by a function's result
    type's rule: the value is checked expecting it, so an empty list, an empty map and `none` take
    it, a map literal written for a `json` is a `json` (273), and a value it does not accept is
    E0203 (``ports` is a `[int]`, but this is a `[string]``). The name has the written type, not the
    value's, and a list given for a `Set[T]` becomes that set, as it does for a parameter. (b) A
    `val` that names a resource or a role call (`val site = file "/a"`, `val db = postgres() after
    x`) has no type to write; one written before such a value does not parse. (c) A pattern that is
    a tuple takes a tuple's type, `val (a, b): (string, int) = …` (293). (d) `fettle fmt` writes
    `name: T` as written.
292. **An expression's type may be written: `(e: T)`** (user, 2026-12-16): `([]: [int])`,
    `(none: string?)`, `(base: json)`. In parentheses only, so it never reads as a map literal's
    `key: value`. (a) `T` must accept `e` by 291's rule, the value checked expecting `T`; one it
    does not accept is E0380, naming both types (`a `string` cannot be given the type `int``),
    its help what a `json` holds where `T` is one; a secret given a `json` stays E0210. (b) The
    other forms in parentheses keep their meaning: `(x)` is `x`, `(a, b)` and `(a,)` tuples,
    `(k, v) -> …` a function, `name = (e: T)` a named argument; a tuple's item cannot be ascribed
    without its own parentheses (`(1: int, 2)` does not parse; `((1: int), 2)` does). (c) Its value
    is `e`'s, a list given for a `Set[T]` becoming that set. (d) `fettle fmt` writes `(e: T)`.
277. **Every kind's resource has `present`; a kind may say whether its resource exists and how
    to remove it** (user, 2026-12-16; the Docker package's containers planned `~` when made and
    when removed). (a) **`present`**: a resource of a declared kind has `present: bool = true`, as
    a built-in kind's does, read by a reference (`s.present`) and ordering a removal by 4.4's
    rule 5 as every removal does, a `ref K` (276) included. A kind that declares a parameter
    `present` is E0370, its help to remove it. (b) **`exists`**: an optional part, a `bool` over
    the parameters and the probe's result as `ok` is (`exists = probe.exit == 0`). A resource
    declared present whose `ok` is false plans `+ kind title show` where `exists` is false, the
    count "to create", and `~ kind title show` where it is true, "to change"; a kind without
    `exists` plans every such resource `~`, as 204 says. (c) **`remove`**: an optional part, a
    `Command` over the parameters and the probe's result as `apply` is (`remove = cmd"docker rm
    -f $name"`). It needs `exists`, E0371 at `remove` without it, as only `exists` says whether
    there is anything to remove. (d) **`present = false`**: the resource is judged by `exists`
    alone: where it holds, `- kind title`, no `show`, counted "to remove", applied by running
    `remove` as one step, probed again, and failed "it did not converge: present" where `exists`
    still holds; where it does not, nothing. `ok`, `apply` and `show` are not evaluated, and
    `remove` is evaluated only for this. `present = false` written on a resource of a kind without
    `remove` is E0372 at its line, its help naming `remove` and `exists`; a computed `false` leaves
    the resource unplanned in the same words.
285. **The keys of an SSH server: the kind `knownHost`, Ansible's `known_hosts`** (user, 2026-12-16).
    (a) **Shape**: `knownHost "github.com"` with `key = "ssh-ed25519 AAAA…"`; `key` is one host key,
    a list of them, or lines as `ssh-keyscan` prints them (`github.com ssh-ed25519 AAAA…`, whose
    host names must include the server; blank lines and `#` comments skipped), so the frequent form
    is a paste. There is no key scan and no trust on first use: the program pins the key. `port`
    (`22`) names the server `[host]:port` as `ssh` looks it up; `user = "deploy"` edits that user's
    `~/.ssh/known_hosts`, else the host's `/etc/ssh/ssh_known_hosts`. The title is the host as `ssh`
    is given it, in lower case, with no port, pattern or hashing (`E0360`); `port` is 1 to 65535
    (`E0361`); a key that is not a public host key is `E0362`, a private one `E0363`; `key` is
    required (`E0245`) unless `present = false`, which removes every key of the server and takes
    none (`E0365`). (b) **Identity**: the host, the user and the port, named like a program's own
    kind's `key` parameters (268): `knownHost github.com`, `knownHost github.com user=deploy
    port=2222`; port 22 is the port left out. (c) **The declared keys are the server's whole** in
    that file: a line naming the server, written out or hashed (`|1|salt|hash`, the HMAC-SHA1 of the
    name, as `HashKnownHosts` writes it), whose key is declared is kept as it is, the first of each
    key; any other line naming it is removed, or, when it names other hosts too, loses the server's
    name and keeps the rest. Each declared key no line holds is added at the end, `<name> <type>
    <key> [comment]`, written out (fettle does not hash: the program names the host anyway). So a
    hashed line of a declared key is left alone and a hashed line of another key is removed, which
    is what pinning means: a stale key is the risk the kind exists to remove. Lines marked
    `@cert-authority` or `@revoked`, patterns, comments and other servers' lines are never touched.
    (d) **Editing** is an `authorizedKey`'s (245): the probe sends the file and its checksum, the
    edit is made on the control machine as line swaps shown as hunks (`~ knownHost github.com 1 key
    added, 1 key removed`), and the step writes while the checksum still holds. A user's file and
    `~/.ssh` are made as 245's are, owned by the user, 0600 and 0700, and either with another owner
    or mode is a change; the host's file is made 0644 root's (and `/etc/ssh` 0755 when missing), and
    an existing one keeps its owner and mode, which a `file` of that path may manage. A user that
    does not exist, or whose home does not, is left to a `user` or `directory` still to apply before
    it, else cannot be planned. (e) **Order**: after the `user` it names and the directory holding
    the file; a `file` of that path declaring only attributes goes first, one declaring its content
    is `E0364` (both positions shown). A `gitCheckout` whose `repo` is on that server (`ssh://`,
    `git+ssh://`, scp's `git@host:path`, with its port) comes after it, as after 259's credentials,
    whatever its user: the order costs nothing when the file is another account's.
286. **A `waitFor` URL takes a list of statuses and `insecure`** (user, 2026-12-16; extends 235).
    The URL stays the title, as 235 decided, so a health check is still one line
    (`waitFor "http://127.0.0.1:3000/health"`); there is no `url` field. (a) `status` is one status or
    a list, any of which holds (`status = [200, 401]`); each is 100 to 599 (`E0298`), and an empty
    list is `E0366`. (b) `insecure = true` fetches an `https://` URL without verifying its
    certificate (`curl -k`, `wget --no-check-certificate`), for a service on the host with a
    self-signed one; on an `http://` URL, a port or a path it is `E0297`. (c) The fetch runs on the
    host, so `127.0.0.1` is the application there; a host with neither `curl` nor `wget` cannot plan
    the wait unless a resource before it may install one, and at apply fails naming both and the
    resource that failed to install it (229), never passing silently.
287. **Ansible's `file state=touch` is a `file` with neither `content` nor `source`** (user,
    2026-12-16; confirms 35). Probed: `file "/x" { mode = 0o644 }` on an existing file holding
    `kept` planned ` ~ file /x mode 0600 -> 0644`, changed the mode in place (the same inode) and left
    `kept`; on a missing path it made an empty file; a second plan was empty. `content = ""` is a
    different declaration, the file empty, and plans ` ~ file /x` with the hunk removing `kept`. So
    no `touch` field is added: the touch is the form that declares no content, its `owner`, `group`
    and `mode` still managed. Unlike Ansible's, it does not update the time stamps, which would make
    every run a change.
288. **A field may take one value or a list of them** (2026-12-16; met by 285's `key` and 286's
    `status`). The checker's field type `T or [T]` takes a `T` or a `[T]` (`E0207` otherwise, naming
    `string or [string]`), and a list literal there types its items as `T`. Where a list is the
    frequent form for some and one value for most, one field serves both, as Ansible's modules
    accept `key: …` or a list, rather than two fields or a list always written.
294. **One apply at a time per host: an apply holds the host's lock, and a second waits, then fails**
    (user, 2026-12-17). Two applies on one host at once each rewrite the pending record whole, and
    one loses the other's pending actions. An apply takes the lock once the program is evaluated
    for the host, before its plan reads the record, and holds it until its transport is closed,
    after its last write; the confirmation at the terminal falls inside it. `plan` takes no lock.
    The lock is `flock` on `lock` beside the record (`/var/lib/fettle/lock`, or
    `~/.local/state/fettle/lock` for a non-root login), taken as the account the record belongs to
    by a script fettle keeps running on the host for the whole run, on an SSH channel of its own
    (`Transport.hold`; through sudo or doas as every script is, on a terminal where sudo wants one).
    The script holds the lock until its input ends, which happens when fettle closes it and when the
    connection drops however the run ended, so the kernel lets go of a killed run's lock and no
    stale file ever blocks. On this machine fettle locks the file itself (`fs.lock`), which also
    ends with the process. The holder writes `<controller>, pid <pid>, since <UTC time>` in the
    file. A second apply says once, at once, on standard error, `fettle: waiting for another fettle
    apply on web1 (ctl1, pid 4242, since 2026-12-17T10:00:00Z)…`, and where the wait runs out the
    host is not planned: `another fettle apply holds its lock (…), and did not let it go in 10m`.
    The wait is ten minutes, or half `--host-timeout` where that is shorter, so the failure names
    the holder before the host's timeout ends and the other half is left for the plan; as with a
    package manager's lock (decision 231), what holds it is usually work that ends soon, and a
    whole apply takes longer than one install, hence the longer wait than 231's five minutes and
    no field of its own. `flock` is util-linux's on Debian, Ubuntu, Fedora and Rocky and busybox's
    applet on Alpine; busybox's has no `-w`, so the script tries `flock -n` once a second. A host
    without `flock` is not planned, saying so. After a `reboot`, which ends the holding script, the
    lock is taken again on the new connection before anything else runs. For tests only, the
    controller's `FETTLE_TEST_STATE`, a plain name, puts the record and the lock in a directory of
    that name under the state directory, so integration runs sharing hosts keep their state apart;
    `tests/integration/run.zsh` sets it per run and removes the directories afterwards. It is not
    a user feature and has no page. On the machine running fettle the same is a value the test
    support sets per test (avin has no `setenv`), so no test reads, writes or locks the
    developer's own `~/.local/state/fettle`.
293. **A tuple's type is written as its value is: `(string, int)`** (user, 2026-12-17; a gap: the
    tuples of `zip`, `entries()` and `for (k, v) in` had no type to write, so `[(string, int)]` did
    not parse and 291's `val (a, b): T` could never be satisfied). (a) **Where**: wherever a type
    is written — a `val` (291), a parameter of a function, a role, a kind or a `data`, a function's
    result, an ascription (292) — and inside another type: `[(string, int)]`,
    `{string: (int, int)}`, `(string, int)?`, `[(string, (int, int))]`. (b) **One element**: as
    `(x)` is the expression `x` and `(x,)` a tuple of one, `(T)` is the type `T` in parentheses and
    `(T,)` a tuple of one; `fettle fmt` writes `(T)` as `T`. `()` is not a type. (c) **Typing**: a
    tuple's value fits a tuple type of as many elements, each fitting its own, so a `zip` or an
    `entries()` fits `[(K, V)]` exactly; another number of elements, or an element that does not
    fit, is E0203 (``ps` is a `[(string, int)]`, but this is a `[(int, string)]``). A path given for
    a `string` element is that string, as it is for a `string`. (d) **A kind's parameter** may be a
    tuple, its resource's field shown as written (`addr = ("::", 80)`). A tuple never crosses into
    a command or a string whole: as a command's argument or an interpolation it stays E0203, the
    help saying to take it apart first (`val (h, port) = addr`) and pass its elements. It cannot be
    a kind's `key` (E0332). (e) **A top-level `val` takes a tuple apart** as a block's does,
    `val (host, port): (string, int) = …` included; each name is a top-level value (295). (f) Both
    grammars colour `(A, B)` where a type is written, as they do `[T]` and `{K: V}`; a lambda's
    `(k, v) -> (v, k)` stays an expression.

295. **A top-level `val` takes a value apart as a block's `val` does** (user, 2026-12-17).
    `val (dbHost, dbPort) = ("db.example.com", 5432)` at the top of a file takes any pattern a
    block's `val` takes: tuples, nested ones, `_`, and a written type
    (`val (a, (b, _)): (string, (int, bool)) = …`). (a) **Each name it binds is a top-level value**
    of its module, as `val dbHost = …` is: read from every file of the module, imported by name
    (`import lib.{dbHost}`), declared once in the module (E0230), and not shadowed by a block's
    binding (E0246). `_` binds nothing. A built-in value's name (`host`, `staged`, `none`, `true`,
    `false`) is read as the built-in value before any top-level one, so no top-level `val`, one
    name or a pattern's, may take it (E0394, ``a top-level `val` cannot be named `host`, which
    names a built-in value``); a block's binding of it stays allowed, read where it is bound.
    (b) **`private val (a, b) = …`** makes every name private (E0232 where imported); a public
    name's type may not be private to its module, each name reported at itself. (c) **Its value is computed once**, on the first read of any of its names,
    which all take their parts of it; a value that does not fit a pattern of literals or variants
    stops the host with E0312, as a block's `val` does. (d) As no unread top-level `val` is warned
    about (other files and modules may read it), no unread name of one taking a value apart is: the
    unused-value warning W0216 stays with a block's bindings.
296. **A kind names the service its probe needs, and its resources wait for that service's start**
    (user, 2026-12-17; met by the Docker package: with the daemon down, the role's `service "docker"`
    planned its start while every Docker resource stopped with "the Docker daemon is not answering",
    so the host converged only on the next run). (a) **Syntax**: a kind's part `needs = service
    "docker"`, at most once (E0235), naming one service or several, `needs = service "docker",
    service "containerd"`. Each is written as the service is declared, its kind then its title, so
    the line reads as the resource it waits for and leaves room for another kind should one ever be
    waited for; a part rather than a parameter or an `after` because it is the kind's, true of
    every resource of it, and no resource is named by it. A kind other than `service` is E0395,
    its help naming `service`. The title is a `string` over the parameters and the `val`s before it
    that do not read the probe's result (E0304, as `makes`), evaluated before any probe. `needs` is
    a name everywhere else; a kind's `val` may not take it (E0303). (b) **Order**: each resource of
    the kind comes after every `service` of that title the host declares, wherever it is declared,
    as a `ref K` orders (276), the edge shown by `fettle graph` as "its probe needs that service
    running". A service declared `running = false` or `masked = true` orders nothing, since it is
    never started for the probe, and one the program already orders after the resource stays after
    it, as 259's credentials do. (c) **The wait**: where the plan starts a service the resource's
    kind needs before it (the service's change sets `running` to true, `start`, `start (not
    installed yet)` and a user manager's start included), the resource plans as a change whatever
    its probe found, `~ container web (waits for service docker to start)`, or `(waits for services
    docker and containerd to start)`; `ok`, `exists` and the rest are not evaluated, so a probe that
    stops (`fail`, as the Docker package's does) or reads a stopped daemon as "nothing there" never
    plans a wrong change. A resource declared `present = false` waits the same way: whether there
    is anything to remove is not known until the service runs. At apply the start changes the host,
    so the resource is probed again at its turn, as 229's are, and judged as any other; a start that
    fails skips it (4.4), as it depends on the service. (d) **No wait**: a service already running,
    one declared without `running = true`, one the plan does not start because a run of part of the
    program leaves it out (248), and a service no host declares leave the probe's own answer
    standing, a failure included. `needs` naming a service the host does not declare is not an
    error: the service may be the distribution's or another program's, and is then never waited
    for. (e) **A restart** (a trigger's `restart` or `reload`) does not make the kind's resources
    wait: the service runs at plan time, so their probes answer, and a
    restart before a resource's turn changes the host, so the resource is probed again at its turn
    anyway; one after it leaves what the resource made to the service's own restart (Docker's
    restart policies), and probing such resources again after every restart would rerun probes that
    could not answer differently. (f) The waits use `engine/supply.avin`'s order, as 229's do: the
    services counted are those before the resource in the order apply follows. With the host's lock
    (294) an apply plans and applies under one lock, so the start it plans is the one it applies.
    No other diagnostic code: the waits are plan outcomes, as 229's are.
300. **`kernelModule "br_netfilter"` loads a kernel module now and at every boot** (2026-12-17;
    Ansible's `community.general.modprobe`, which every Kubernetes, hardening and network role
    uses). (a) **The name**: `kernelModule`, not `modprobe`. A kind names what is managed (`package`,
    not `dnf`; `mount`, not `fstab`), and `modprobe` is the program, a verb; Ansible's own name is
    that of its program. `sysctl` is no counterexample: it is the name of the settings themselves.
    (b) **The form**: the frequent one is one line, `kernelModule "br_netfilter"`, loaded now and
    at boot; `params = {"max_loop": "64"}` gives its options, strings as a `sysctl`'s `value` is;
    `persistent = false` loads it now only and leaves the boot files as they are; `present = false`
    unloads it (`modprobe -r`) and removes both files. Persistent is the default, unlike Ansible's
    `disabled`, as a `sysctl` always writes its drop-in: a module loaded until the next reboot is
    rarely what a server wants. (c) **The files**: `/etc/modules-load.d/<name>.conf`, which
    systemd-modules-load and OpenRC's `modules` service read, holding the name; and, where `params`
    are given, `/etc/modprobe.d/<name>.conf` holding `options <name> k=v …`, so the options hold
    whoever loads it. Each starts with fettle's comment; the name is the kernel's (`-` read as
    `_`). With no `params` the options file is left as it is: it may be the distribution's. (d)
    **The probe** reads `/proc/modules`, the running kernel's `modules.builtin`, its
    `/lib/modules/<release>` directory, `kernel.modules_disabled`, the loaded module's parameters
    under `/sys/module`, and both files; it needs no program, and is steady (253). A module built
    into the kernel counts as loaded; `present = false` on one cannot be planned (`… is built into
    the kernel, so it cannot be unloaded`), and nor can `params` on one, whose options go on the
    kernel's command line (`ext4.x=1`). (e) **A host that cannot load modules fails the plan, in
    words saying why**: a missing `/lib/modules/<release>` is a container sharing its host's kernel
    (`… so load the module on the host`), and `kernel.modules_disabled` set loads nothing until a
    reboot. A module already loaded needs neither, so a container's boot files are still managed.
    `modprobe` missing waits for an earlier `package`, `command` or `archive` (229), naming `kmod`.
    (f) **The apply** loads first and writes the files after, so a module that does not load is
    never kept for the next boot, as 236's `sysctl` sets the running value first. A loaded module is
    never reloaded for its options, since unloading one in use breaks what uses it: the apply report
    notes each option the loaded module runs without (230's notes), until it is loaded again. (g) A
    `kernelModule` before a `sysctl` supplies its settings (229): `sysctl
    "net.bridge.bridge-nf-call-iptables"` after `kernelModule "br_netfilter"` plans `(not in the
    running kernel yet)`. (h) `E0411`: a module's name, an option's name or value, an option given
    twice. No blacklisting: a `file` in `/etc/modprobe.d` writes one, and Ansible's module has none.
301. **SELinux is three built-in kinds: `selinux "enforcing"`, `seboolean
    "httpd_can_network_connect"` and `sefcontext "/srv/web(/.*)?"`** (2026-12-17; Ansible's
    `selinux`, `seboolean` and `sefcontext`, which every RHEL-family production role needs). (a)
    **The shapes** follow 236: the identity is the title, and the frequent form one line. The mode
    is the title, as a `timezone`'s zone is, since a host has one; `policy` sets `SELINUXTYPE`
    where given. A boolean's title is its name, `value` defaults to `true` and `persistent` to
    `true` (Ansible's `persistent` defaults to `no`; a boolean lost at the next boot is rarely
    meant), so `seboolean "httpd_can_network_connect"` turns it on for good. A file context's
    title is the expression, its identity in `semanage`; `type` is required unless `present =
    false`. (b) **`selinux`**: `/etc/selinux/config` is rewritten line by line, comments kept, a
    missing `SELINUX=` or `SELINUXTYPE=` line added; then `setenforce` sets the running mode where
    SELinux runs. A change to or from `disabled` takes effect at the next boot: the plan says
    `enforcing -> disabled (from the next boot; permissive until then)`, as a host being disabled
    is set permissive at once; every apply's report then notes `a reboot is required (SELinux is
    disabled from the next boot, and permissive until then)` (230), and the probe of whether a host
    asks for a restart (`rebootNeedLines`) reads the same, before the package manager's own signs, so
    `reboot "if needed"` (255) answers it, and a `selinux` before a `reboot "if needed"` makes the
    plan say `the host may reboot`. (c) **`seboolean`** reads `getsebool` and the policy store's
    `booleans.local` (`/var/lib/selinux/<policy>/active`, or `/etc/selinux/<policy>/active`), and
    sets with `setsebool`, `-P` where the value at boot differs. A boolean the policy lacks cannot
    be planned; with SELinux disabled it waits for a `selinux` that is not `disabled` or a `reboot`
    before it (229), else cannot be planned, saying to declare both. (d) **`sefcontext`** reads
    `semanage fcontext -l -C`, the local rules, and adds (`-a`), changes (`-m`) or deletes (`-d`)
    the rule, then labels the files again with `restorecon -R` where SELinux runs. **The path
    labelled** is `restore` where given, else the root of the paths the expression covers: the path
    it spells before its first part that matches more than itself (a `.` before `*`, `+`, `?` or
    `{`, or any of `^$*+?()[]{}|`; `\.` is a dot), itself where that part is a group beginning with
    `/` (`/srv/web(/.*)?` is `/srv/web`), else its directory (`/srv/a.*` is `/srv`). A root of `/` is
    refused without `restore`: fettle never relabels the whole file system unasked. A root not
    there yet is labelled when it is made, by the rule. (e) **Hosts without SELinux** (Debian,
    Ubuntu, Alpine, and containers whose image has no `/etc/selinux/config`) cannot plan any of
    them: `this host has no SELinux (no /etc/selinux/config): SELinux is the RHEL family's and
    Fedora's, and Debian, Ubuntu and Alpine have AppArmor or nothing in its place`, unless a
    package before it may bring the policy. A program missing waits for an earlier installer
    (229), the plan naming the package to declare: `libselinux-utils` for `getenforce` and
    `getsebool`, `policycoreutils-python-utils` for `semanage`. (f) `E0412` a mode or policy's
    name, `E0413` a boolean's name, `E0414` a file context's expression, its type, and a root of
    `/` without `restore`; `E0245` a `sefcontext` with no `type`. Ansible's `seport` is a `command`
    with `unless`, as it is rare outside custom ports.

297. **`debconf` answers a question a Debian package asks, before the package installs** (user,
    2026-12-17; Ansible's `debconf`). (a) **Shape**: `debconf "tzdata/Areas" { type = "select",
    value = "Etc" }`. The title is the question, because a question's name is unique in debconf's
    database while a package asks several: titled by the package, two answers to one package would
    be one resource twice. `package` names the package that asks it, the question's part before its
    `/` unless set (`shared/accepted-oracle-license` is asked by another). `type` is one of
    `boolean`, `error`, `multiselect`, `note`, `password`, `select`, `string`, `text`, `title`
    (E0407); a title that is no `<owner>/<name>` is E0408; a `boolean` answered other than `"true"`
    or `"false"`, or an answer holding a line end, is E0409. Each is checked where written out, and
    in the same words at plan where computed. `value` takes a `secret`. (b) **Probe**: debconf's
    database, `/var/cache/debconf/config.dat`, and for a `password` question `passwords.dat`, read
    with `awk` rather than `debconf-show` (which omits passwords) or `debconf-get-selections` (in
    `debconf-utils`, which a server rarely has). It prints whether the question has an answer and
    that answer's SHA-256, and the answer itself only when it may be shown; a question with no
    answer yet plans `+ debconf tzdata/Areas set select "Etc"`, another answer `~ … value: "UTC" ->
    "Etc"`. `passwords.dat` is root's; unreadable, the answer cannot be compared and the resource
    cannot be planned, saying so. (c) **Apply**: `debconf-set-selections`, the line `<package>
    <question> <type> <value>` on its standard input, so no answer is part of a command line. A
    secret, and any answer to a `password` question, is shown as `(secret)` in the plan and the
    report, and the step's output is withheld. (d) **Order**: each answer comes before the
    `package` it names, shown by `fettle graph` as "it answers a question the package asks". (e)
    **Hosts**: Debian and Ubuntu; elsewhere the resource cannot be planned, the message naming the
    host's distribution. `debconf` has no `present`: debconf drops a package's answers when the
    package is purged, and fettle never needs to unset one.

298. **`hold = true` keeps a package at its version: apt's hold, dnf's versionlock, apk's pin**
    (user, 2026-12-17; Ansible's `dpkg_selections` and `dnf versionlock`). (a) `package "nginx" {
    hold = true }` installs the package as declared and holds it; `hold = false` releases a hold;
    without `hold` a hold is left as it is. `hold = true` beside `present = false` is E0400 (nothing
    is installed to hold; `hold = false` is allowed and releases it before the removal), and beside
    `version = "latest"` E0406 (the one upgrades on every run, the other forbids it); computed ones
    are refused at plan in the same words. (b) **Probe**: apt's `dpkg-query` prints each package's
    selection (`want:nginx=hold`) in the command it already runs; apk's probe reads each name's
    entry in `/etc/apk/world`, held where it pins one version (`nginx=1.26.2-r0`, a repository tag
    allowed); dnf's runs `dnf versionlock list` only when a package of the host sets `hold`, as it
    costs a dnf start. (c) **Plan**: a hold to make or release is a change of its own, `~ package
    nginx hold` (or `unhold`), or joins the install, `+ package nginx install 1.22.1-9, hold`. (d)
    **Apply**: releases come before the transaction and holds after it, so a package installed in
    the run is held once installed: `apt-mark hold`/`unhold`; `dnf versionlock add`/`delete`;
    on apk, the package added again pinned to its installed version, and released by adding it
    again by name, after the install, as apk's world keeps the last word given. A package held on
    the host whose version the program changes is let through: apt's
    `--allow-change-held-packages` (on a removal too), dnf's lock lifted before the transaction and
    laid again after it. (e) **dnf's plugin**: dnf4 has `versionlock` only from
    `python3-dnf-plugin-versionlock`, dnf5 has it itself. Without it a hold cannot be planned, the
    message naming the package to declare; declared in the program, the held packages come after it.
    (f) **Upgrades**: each manager's own upgrade leaves a held package alone (`apt-get upgrade`'s
    "kept back", versionlock, apk's world), so an `upgrade` (228) never lists it, and every
    `upgrade` comes after the packages held from it, shown as "an upgrade comes after the packages
    held from it", so the hold is in place first.

299. **`host.hasPackage(name)` says whether a package was installed when the host's facts were
    gathered** (user, 2026-12-17; Ansible's `package_facts`). It is a `bool`, matching the
    package's name whole (no provided names, no prefixes), and reflects the host BEFORE the apply:
    a package the same run installs is still `false`, since the program is evaluated once, from the
    facts, before anything changes. The names are gathered by the facts script itself, so no call
    costs a round trip: the first of `dpkg-query` (installed packages only), `rpm -qa`, apk's
    database and `pacman -Qq` the host has prints them on one `packages=` line. They are a fact like
    the others: `fettle facts` shows their count (`packages  612 installed`), `--json` writes them,
    and facts an earlier fettle wrote without them make a call E0490, which says to write them
    again. A host with none of those managers has no packages, so every call is `false`.
302. **`host.file(path)` reads a file on the host at plan time: Ansible's `stat` + `register` +
    `when`** (user, 2026-12-17). (a) **What it gives**: the built-in record `HostFile(path, exists,
    isFile, isDir, isLink, linkTarget, mode, owner, group, size, sha256)`, the last six optional:
    `mode` is four octal digits (`"0644"`), `sha256` a readable regular file's up to 16 MiB. A link
    has its target in `linkTarget` and the other fields of what it leads to; a link to nothing
    `exists` and is neither file nor directory. The path is made absolute and normal, as a
    `file`'s title is. (b) **No plan-time command**: the program cannot run a command of its own
    at plan time; the read is a script fettle writes (`test`, `readlink`, `stat`, `ls -d` and a
    hash), so a plan stays read-only by construction, not by the author's promise. (c)
    **Batching**: evaluation stays pure and total. A path the facts do not hold is noted, and gives
    a missing file meanwhile; after the round, one script reads every noted path in one round trip
    and the program is evaluated again with the reads among its facts. A path built from what a read
    gave takes a round more; a program still asking new paths after 8 rounds is refused. A program
    reading no file costs no call. (d) **Before the apply**: like `hasPackage` (299), a read
    reflects the host as it was before the run changed it: a file an earlier resource of the same
    plan makes still reads as missing. fettle neither refuses nor warns, since a program usually
    reads exactly what decides whether to declare it; the documentation says so. (e) **Errors**: a
    path the login may not look at stops the host's plan (E0421) rather than reading as missing,
    which would be a wrong answer; a secret cannot be the path (the checker's E0267, and E0422 where
    a function hides it), since the path travels on the read's command line. (f) **Offline**: the
    reads are facts: `--json` facts hold them under `files`, and `fettle graph --facts` refuses a
    path its facts lack (E0420), saying to add it or plan against the host. `fettle check` types
    every call with no host. (g) **Parsing**: `.group` after any value reads its `group` field, the
    word the inventory also uses, as a field set by `group = …` always could.
303. **`unless` and `onlyIf` on every resource** (user, 2026-12-17). Every kind, built-in or
    declared, takes the `command` kind's two guards: a command whose success (`unless`), or whose
    failure (`onlyIf`), leaves the resource alone. They run in the host's batch probe (204), after
    the resource's own probe commands, so they cost no round trip; a resource they leave alone is
    as declared: nothing changes it, no trigger's action runs on it, and it stays so at its turn
    in the apply, even once a resource before it has changed the host. A guard that cannot be run
    (status 126 or 127) is treated as a `command`'s is (229), for the same reason: a guard often
    asks the very program an earlier `package` installs. Where a `package`, `command` or `archive`
    before it is still to apply, the resource plans as a change with `(ufw is not installed yet)`,
    and at its turn its guards run again first and decide: left alone, it and the actions on it
    are skipped; let be, it is probed and applied as any other; still unrunnable, it fails with
    the guard's error. With nothing before it to install the program, it cannot be planned, naming
    the guard. Only 126 and 127 wait; any other status is the guard's answer. Guards are the
    engine's, judged at plan time against the host before the apply, so the language stays pure:
    they skip a resource, where `host.file` (302) decides a value. No kind's parameter may take
    either name.

310. **A `download` may take its SHA-256 from the release's published checksum file:
    `sha256From = "https://…/SHA256SUMS"`** (user, 2026-12-17; Ansible's `get_url` with
    `checksum: sha256:<url>`). (a) **The field**: `sha256From` says what it gives (the `sha256`)
    and where it comes from, sits beside `sha256` in the table, and reads as the alternative to it;
    a download declares exactly one of the two: neither is E0245, both is E0442, at `fettle
    check` and in the same words at plan. (b) **Who fetches what**: the machine fettle runs on
    fetches the checksum file, as it fetches a repository's key (275), and finds the line for the
    download's file name, the last segment of `url`'s path without its query or fragment: `sha256sum`'s and
    `shasum`'s `<hash>  <name>` and `<hash> *<name>`, the listed name matched by its last segment
    (`./dist/app.tar.gz` lists `app.tar.gz`), `\r\n` read as `\n`, empty lines and `#` lines
    skipped; a file holding one bare hash is that hash. The host then fetches the download and
    checks it against that hash exactly as against a `sha256` (48). (c) **Trust**: `sha256From`
    is an `https://` URL on one line, or E0443 (computed ones at plan). What it trusts is the
    checksum site's TLS certificate and whoever can publish there: a release replaced together
    with its checksum file is accepted. A `sha256` written in the program pins the file itself and
    stays the stronger form; `sha256From` suits a version that moves with a variable. (d)
    **Errors**: a checksum file that cannot be fetched (with its URL and the status or the cause),
    lists no line for the name, lists it with a hash that is no SHA-256, or lists it with two
    different hashes (`linux/amd64/app` and `linux/arm64/app` under one name) makes the download
    one that cannot be planned, which stops the host's plan; no case falls through to an unchecked
    fetch. A name listed twice with one hash is that hash. (e) **Plan**: the resolved hash's first
    12 digits and the file it came from, `+ download /usr/local/bin/app from https://…/app.tar.gz
    (sha256 0123456789ab from https://…/SHA256SUMS)`; a file to fetch again shows `(sha256 <old>
    -> <new>)` as with `sha256`. (f) **Once a run**: the run's hosts share one table of fetched
    checksum files, so each URL is fetched once a run, by the first host to ask while the others
    asking for it wait, and every host and
    every download naming it checks against the same text even if the file is republished during
    the run; a failed fetch stays failed for the run. It is fetched at every plan, the file in
    sync included, since a new release changes the line.

320. **The managed-file header: `${managed.comment()}`, and a string's `comment(open, close)`**
    (user, 2026-12-17; Ansible's `{{ ansible_managed | comment }}`). (a) **`managed`** is a built-in
    `string`: `Managed by fettle: do not edit this file by hand.` and `Local changes are
    overwritten on the next apply.`, two lines, no line end after the second. It holds no date,
    host, user, run or template path, so it is the same bytes on every run and every host and a
    file holding it changes only when its own content does; a path would rewrite every file when a
    template moves and has no meaning in an inline `content`. The name is one word, as `host` is,
    and a project's own `managed` (a `val`, a function, a role) hides it, so no program breaks.
    `ansible_managed` is E0201 with the help `fettle calls it \`managed\``. (b) **`comment(open =
    "#", close = "")`** takes the file's own comment marker as a plain string, not named styles:
    any marker works (`#`, `//`, `;`, `--`, `%`, `!`, `REM`) and nothing is to learn. Without
    `close` each line becomes `open`, a space and the line; a blank line is `open` alone, so no line
    ends in a blank. With `close` it is a block comment: `open` on its own line, each line indented
    two spaces (a blank line left empty), `close` on its own line, the same shape for `/* */`,
    `<!-- -->`, `{- -}` and `(* *)`. A line end ending the text ends the comment (no empty comment
    line follows), empty text is no comment at all, and a CRLF text keeps its carriage returns.
    Ansible's empty comment lines before and after are not copied: they are decoration, a template
    that wants them writes them, and the header stays two lines. (c) **The typical line** is
    `${managed.comment()}` alone on a template's first text line, 20 characters with no argument
    for the commonest syntax; `${managed.comment("//")}` for another. Alone on its line, its own
    line end ends it, as any such interpolation (decision 278). (d) **Errors**: an empty `open`,
    which would leave the lines uncommented, is E0470; text holding `close`, which would end the
    comment early, is E0471; both at `fettle check` when the marker (and for E0471 the text) are
    literals, in a template too, and at evaluation for computed ones. More than two arguments, a
    non-string or a named argument is E0267, as any built-in function's.
