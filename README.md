# Zotctl

[![Native CI](https://github.com/ukeSJTU/zotctl/actions/workflows/stable_check.yml/badge.svg)](https://github.com/ukeSJTU/zotctl/actions/workflows/stable_check.yml)

Zotctl is an independent command-line tool and MoonBit SDK in development for
[Zotero’s local API](https://www.zotero.org/support/dev/web_api/v3/local_api).

The SDK and CLI can identify a local Zotero service. The offline demo does
not require Zotero. Neither command accesses a library or credentials.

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

## Identify a local service

Enable communication with other applications in Zotero's advanced settings.
Run `zotctl status` for details or use JSON in scripts:

```sh
moon run cmd/zotctl -- status --json --timeout 10000 --base-url http://localhost:23119/api/
```

Example response (synthetic):

```json
{"data":{"desktop_version":"10.0.11","api_version":3,"zotero_schema_version":44,"server_id":"fixture-01"},"meta":{"schema_version":1}}
```

The defaults above use IPv4 loopback for localhost. Explicit HTTP endpoints
accept 127.x.x.x or [::1] and the /api/ path. No proxies or redirects are
used. Transient failures may be retried twice; timeout is per attempt in ms.
A server delay over 30 seconds stops the command instead.

Success exits 0. With `--json`, runtime errors go to stderr as a single
document with `error.code`, `error.message` and, when available,
`error.http_status`. Exit 1 distinguishes `API_DISABLED`, `CONNECTION_FAILED`,
`TIMEOUT`, `UNSUPPORTED_VERSION`, `INVALID_RESPONSE` and `HTTP_ERROR` by code.
Invalid settings exit 2; invalid syntax prints usage instead of JSON.
HTTP 401 exits 3.

Import `"ukeSJTU/zotctl" @sdk` in a Native package. Construction is offline.
Only the async call contacts the service. Catch `@sdk.ClientError(failure)`
to inspect the operation, reason, HTTP status and optional retry delay.
Reuse a client to detect an instance change. Zotero 10 with API v3 is
required; the reference version is 10.0.11.

```moonbit
fn main {
  let client = @sdk.Client::new()
  let info = client.server_info()
  println(info.desktop_version)
}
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
moon test tests/status.mbtx --deny-warn  # exercises the release binary on loopback
```

The release build prints the executable path. Run that file with `demo` or
`demo --json` to use the CLI directly.

## License

[Apache-2.0](LICENSE). Zotctl is an independent project unaffiliated with Zotero.
