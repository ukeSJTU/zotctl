///|
fn command() -> @clap.Command {
  @clap.Command::new("zotctl")
  .bin_name("zotctl")
  .version(@sdk.VERSION)
  .about(
    "An independent CLI for Zotero. Diagnose a local service or run an offline demo.",
  )
  .subcommand(
    @clap.Command::new("status")
    .about("Identify the local Zotero service without accessing a library")
    .arg(@clap.Arg::new("verbose").long("verbose").action(SetTrue))
    .arg(@clap.Arg::new("timeout").long("timeout").value_name("MS"))
    .arg(@clap.Arg::new("base-url").long("base-url").value_name("URL"))
    .arg(@clap.Arg::new("json").long("json").action(SetTrue)),
  )
  .subcommand(
    @clap.Command::new("demo")
    .about("Show the version and platform without contacting Zotero")
    .arg(
      @clap.Arg::new("json")
      .long("json")
      .action(SetTrue)
      .help("Print a JSON object instead of a table"),
    ),
  )
}

///|
fn render_offline(cli : @clap.Command, matches : @clap.ArgMatches) -> String {
  guard matches.subcommand() is Some(("demo", demo)) else {
    return cli.render_help(false)
  }
  let platform = match @directories.platform() {
    Darwin => "macOS"
    Linux => "Linux"
    Windows => "Windows"
    _ => "unknown"
  }
  if demo.get_flag("json") {
    let result : Json = {
      "name": "zotctl",
      "version": @sdk.VERSION,
      "platform": platform,
    }
    result.stringify() + "\n"
  } else {
    @tabular.Table::from_rows([
      ["Program", "Version", "Platform"],
      ["zotctl", @sdk.VERSION, platform],
    ]).to_string() +
    "\n"
  }
}

///|
async fn report(
  json : Bool,
  code : String,
  message : String,
  exit : Int32,
  status? : Int32,
  delay? : BigInt,
) -> Unit {
  let fields : Map[String, Json] = { "code": code, "message": message }
  if status is Some(n) {
    fields["http_status"] = Json::number(n.to_double())
  }
  if delay is Some(n) {
    fields["details"] = {
      "retry_after_seconds": Json::number(n.to_double(), repr=n.to_string()),
    }
  }
  let doc : Json = {
    "error": Json::object(fields),
    "meta": { "schema_version": 1 },
  }
  @stdio.stderr.text.write(
    (if json {
      doc.stringify()
    } else if delay is Some(n) {
      "\{message}; retry after \{n} seconds"
    } else {
      message
    }) +
    "\n",
  )
  @env.exit(exit)
}

///|
fn decimal_digits(s : StringView) -> Bool {
  !s.is_empty() && s.iter().all(c => c >= '0' && c <= '9')
}

///|
fn client_from_options(options : @clap.ArgMatches) -> @sdk.Client raise {
  let timeout_ms = match options.get_one("timeout") {
    None => None
    Some(s) => {
      guard decimal_digits(s) else { fail("Invalid timeout") }
      Some(@string.parse_int(s, radix=10))
    }
  }
  @sdk.Client::new(base_url?=options.get_one("base-url"), timeout_ms?)
}

///|
async fn main {
  let args = @env.args()
  // clap parses a separate negative value as a short option. Keep genuine
  // unknown options on the usage-error path.
  for i in 2..<args.length() {
    if args[i - 1] == "--timeout" &&
      args[i].strip_prefix("-") is Some(digits) &&
      decimal_digits(digits) {
      args[i - 1] = "--timeout=" + args[i]
      ignore(args.remove(i))
      break
    }
  }
  let cli = command()
  let matches = cli.try_get_matches_from(args) catch {
    e => {
      if e.use_stderr() {
        @stdio.stderr.text.write(e.message())
        @env.exit(e.exit_code())
      }
      @stdio.stdout.text.write(e.message())
      return
    }
  }
  if matches.subcommand() is Some(("status", options)) {
    let json = options.get_flag("json")
    let client = client_from_options(options) catch {
      _ =>
        return report(
          json, "INVALID_CONFIG", "Invalid local API URL or timeout", 2,
        )
    }
    let info = client.server_info() catch {
      @sdk.ClientError(f) => {
        let (code, message, exit) = match f.reason {
          Connection => ("CONNECTION_FAILED", "Could not connect to Zotero", 1)
          Timeout => ("TIMEOUT", "Zotero request timed out", 1)
          ApiDisabled =>
            ("API_DISABLED", "Enable the local API in Zotero settings", 1)
          AuthRequired => ("AUTH_REQUIRED", "Authorization required", 3)
          UnsupportedVersion =>
            ("UNSUPPORTED_VERSION", "Expected Zotero 10 and Local API v3", 1)
          InvalidResponse => ("INVALID_RESPONSE", "Invalid Zotero response", 1)
          _ => ("HTTP_ERROR", "Local API request failed", 1)
        }
        return report(
          json,
          code,
          message,
          exit,
          status?=f.http_status,
          delay?=f.retry_after_seconds,
        )
      }
      e => raise e
    }
    if !json {
      @stdio.stdout.text.write(
        "Zotero: \{info.desktop_version}\nAPI: \{info.api_version}\nSchema: \{info.zotero_schema_version}\nServer: \{info.server_id.0}\n",
      )
      return
    }
    let data : Json = {
      "desktop_version": info.desktop_version,
      "api_version": info.api_version,
      "zotero_schema_version": info.zotero_schema_version,
      "server_id": info.server_id.0,
    }
    let result : Json = { "data": data, "meta": { "schema_version": 1 } }
    @stdio.stdout.text.write(result.stringify() + "\n")
  } else {
    @stdio.stdout.text.write(render_offline(cli, matches))
  }
}
