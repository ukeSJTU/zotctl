# Zotctl

[![Native CI](https://github.com/ukeSJTU/zotctl/actions/workflows/stable_check.yml/badge.svg)](https://github.com/ukeSJTU/zotctl/actions/workflows/stable_check.yml)

Zotctl is an independent command-line tool and MoonBit SDK in development for
[Zotero’s local API](https://www.zotero.org/support/dev/web_api/v3/local_api).

**Current status** — The CLI runs an offline demo that prints its version and
the operating system. The SDK currently exposes only the version. No commands
connect to Zotero, read credentials or modify a library.

## Try the demo

Install the [MoonBit toolchain](https://www.moonbitlang.com/download) and a
native C toolchain for your platform. Zotero is optional for this demo.

```sh
git clone https://github.com/ukeSJTU/zotctl.git
cd zotctl
moon update
moon run cmd/zotctl -- --help
moon run cmd/zotctl -- demo
moon run cmd/zotctl -- demo --json
```

On macOS, the last command prints one JSON object on stdout.

```json
{"name":"zotctl","version":"0.1.0","platform":"macOS"}
```

## Development

The default build target is Native. The root package contains the SDK.
The CLI in [cmd/zotctl](cmd/zotctl) uses clap for argument parsing, tabular
for tables, directories for platform detection and MoonBit's async standard
I/O. The module declares keyring for future credential storage.

```sh
moon fmt --check
moon check --deny-warn
moon test
moon build --release
```

The release build prints the executable path. Run that file with `demo` or
`demo --json` to use the CLI directly.

## License

[Apache-2.0](LICENSE). Zotctl is an independent project unaffiliated with Zotero.
