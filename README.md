<p align="center">
  <a href="https://fettleops.sh">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="https://fettleops.sh/fettle-wordmark-dark.svg">
      <img src="https://fettleops.sh/fettle-wordmark.svg" alt="fettle" width="280">
    </picture>
  </a>
</p>

<p align="center">
  Configuration management with a plan before every change.<br>
  <a href="https://fettleops.sh">Documentation</a> ·
  <a href="https://fettleops.sh/getting-started/">Getting started</a> ·
  <a href="https://fettleops.sh/reference/">Reference</a>
</p>

fettle is an agentless, push-based configuration management tool with a statically typed language.
It reaches machines the way Ansible does, over SSH from your own machine with nothing installed on
them, and works the way Terraform does: `fettle plan` shows what differs as a diff, and
`fettle apply` changes only that. A program in `.fettle` files replaces YAML and Jinja, and
`fettle check` rejects type errors, unknown fields and bad references before any host is touched.

## Install

On macOS with Apple silicon:

```sh
brew install fettleops/tap/fettle
```

## A program

```fettle
connect all
  user = "deploy"
  become = Sudo

group web
  host web1 at "203.0.113.10"

apply web -> nginx("example.com")

role nginx(domain: string)
  package "nginx"

  val conf = file "/etc/nginx/conf.d/$domain.conf"
    content = "server {\n  server_name $domain;\n  root /srv/www;\n}\n"

  service "nginx"
    running = true
    on conf -> reload
```

```sh
fettle plan web
fettle apply web
```

`plan` shows what would change on each host of `web` and exits 2 when something would; `apply`
shows the same plan, asks once, and changes only what differs.

## Documentation

- [Getting started](https://fettleops.sh/getting-started/) — install, a first program, check,
  plan and apply.
- [Coming from Ansible](https://fettleops.sh/coming-from-ansible/) — one playbook beside the same
  program in fettle.
- [Reference](https://fettleops.sh/reference/) — the command line, reaching a host, plan and apply
  and every resource kind, custom kinds, secrets, functions, the language and packages.
- [Examples](https://fettleops.sh/examples/) — whole programs for an Ubuntu and a RHEL server,
  applied to real machines; their source is in [`examples/`](examples/).

The language is specified in [`docs/design.md`](docs/design.md). Building from source and running
the tests are in [`CONTRIBUTING.md`](CONTRIBUTING.md).

## License

fettle is released under the [ISC License](LICENSE).
