///|
fn connection_options(cmd : @clap.Command) -> @clap.Command {
  cmd
  .arg(@clap.Arg::new("verbose").long("verbose").action(SetTrue))
  .arg(@clap.Arg::new("timeout").long("timeout").value_name("MS"))
  .arg(@clap.Arg::new("base-url").long("base-url").value_name("URL"))
}

///|
fn local_options(cmd : @clap.Command) -> @clap.Command {
  connection_options(cmd).arg(
    @clap.Arg::new("json").long("json").action(SetTrue),
  )
}

///|
fn command() -> @clap.Command {
  @clap.Command::new("zotctl")
  .bin_name("zotctl")
  .version(@sdk.VERSION)
  .about(
    "An independent CLI for Zotero. Read items, diagnose the service or run an offline demo.",
  )
  .arg(@clap.Arg::new("config").long("config").global(true).value_name("PATH"))
  .subcommand(config_command())
  .subcommand(search_command())
  .subcommand(export_command())
  .subcommand(
    local_options(
      @clap.Command::new("status").about(
        "Identify the local Zotero service without accessing a library",
      ),
    ),
  )
  .subcommand(
    @clap.Command::new("item")
    .about("Inspect personal library items")
    .subcommand_required(true)
    .subcommand(list_command())
    .subcommand(
      selection_options(
        @clap.Command::new("get")
        .about("Read one item or report multiple keys in input order")
        .arg(
          @clap.Arg::new("key")
          .index(1)
          .required(true)
          .num_args(@clap.ValueRange::at_least(1)),
        ),
      ),
    ),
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
async fn[T] report(
  json : Bool,
  code : String,
  message : String,
  exit : Int32,
  status? : Int32,
  delay? : BigInt,
  key? : String,
) -> T {
  let fields : Map[String, Json] = { "code": code, "message": message }
  if status is Some(n) {
    fields["http_status"] = Json::number(n.to_double())
  }
  if key is Some(k) {
    fields["details"] = { "library": "personal", "key": k }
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
fn number(options : @clap.ArgMatches, name : String) -> Int32? raise {
  options
  .get_one(name)
  .map(s => {
    guard decimal_digits(s) else { fail("invalid number") }
    @string.parse_int(s, radix=10)
  })
}

///|
fn client_from_options(options : @clap.ArgMatches) -> @sdk.Client raise {
  let timeout_ms = number(options, "timeout")
  @sdk.Client::new(base_url?=options.get_one("base-url"), timeout_ms?)
}

///|
async fn configured_client(options : @clap.ArgMatches) -> @sdk.Client {
  client_from_options(options) catch {
    _ =>
      report(
        options.get_flag("json"),
        "INVALID_CONFIG",
        "Invalid local API URL or timeout",
        2,
      )
  }
}

///|
async fn report_failure(
  json : Bool,
  f : @sdk.Failure,
  include_code_and_status~ : Bool = false,
) -> Unit {
  let (code, message, exit) = match f.reason {
    InputError => ("INVALID_INPUT", "Invalid input", 2)
    InstanceChanged => ("INSTANCE_CHANGED", "Zotero instance changed", 4)
    NotFound => ("ITEM_NOT_FOUND", "Item not found", 1)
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
  let message = if include_code_and_status {
    let suffix = match f.http_status {
      Some(status) => " (HTTP \{status})"
      None => ""
    }
    code + ": " + message + suffix
  } else {
    message
  }
  report(
    json,
    code,
    message,
    exit,
    key?=if f.reason is NotFound { f.item_key.map(k => k.0) } else { None },
    status?=f.http_status,
    delay?=f.retry_after_seconds,
  )
}

///|
fn creator_names(b : @sdk.BibliographicData) -> String {
  b.creators
  .map(c => {
    match c {
      Person(_, first, last) =>
        if first.is_empty() {
          last
        } else {
          first + " " + last
        }
      Institution(_, name) => name
    }
  })
  .join(", ")
}

///|
fn item_details(item : @sdk.Item) -> String {
  let header = "Library: personal\nKey: \{item.key.0}\nVersion: \{item.version.0}\nType: \{item.item_type}\n"
  guard item.data is Bibliography(b) else { return header }
  let names = creator_names(b)
  let doi = b.doi.unwrap_or("(missing)")
  header +
  "Title: \{b.title}\nCreators: \{names}\nDate: \{b.date}\nDOI: \{doi}\n"
}

///|
fn negative_decimal(value : String) -> Bool {
  value.strip_prefix("-") is Some(n) && decimal_digits(n)
}

///|
// clap treats negative positionals as flags. Find the actual command and
// field before moving its numeric value behind an option terminator.
fn normalize_set_value(args : Array[String]) -> Unit {
  let positional : Array[String] = []
  for i = 1; i < args.length(); i = i + 1 {
    let arg = args[i]
    if arg == "--" {
      return
    }
    if arg == "--config" {
      continue i + 2
    }
    if arg.has_prefix("--config=") || arg == "--json" {
      continue
    }
    if positional.length() == 3 {
      if positional is ["config", "set", field] &&
        numeric_setting(field) &&
        negative_decimal(arg) {
        ignore(args.remove(i))
        if !args.contains("--") {
          args.push("--")
        }
        args.push(arg)
      }
      return
    }
    positional.push(arg)
  }
}

///|
async fn main {
  let args = @env.args()
  // clap parses a separate negative value as a short option. Keep genuine
  // unknown options on the usage-error path.
  for i = 2; i < args.length(); i = i + 1 {
    if args[i - 1] == "--" {
      break
    }
    if args[i - 1] is ("--timeout" | "--start" | "--limit" | "--since") &&
      negative_decimal(args[i]) {
      args[i - 1] = args[i - 1] + "=" + args[i]
      ignore(args.remove(i))
    }
  }
  normalize_set_value(args)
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
  if matches.get_one("config") is Some(_) &&
    matches.subcommand() is Some((name, sub)) &&
    name != "config" &&
    name != "demo" {
    let options = if sub.subcommand() is Some((_, leaf)) { leaf } else { sub }
    return report(
      name != "export" && options.get_flag("json"),
      "INVALID_CONFIG",
      "INVALID_CONFIG: --config is only available for config commands",
      2,
    )
  }
  match matches.subcommand() {
    Some(("config", options)) => {
      let mut seen = false
      for arg in args {
        if arg == "--" {
          break
        }
        if arg == "--config" || arg.has_prefix("--config=") {
          if seen {
            let (_, leaf) = options.subcommand().unwrap()
            return report(
              leaf.get_flag("json"),
              "INVALID_CONFIG",
              "INVALID_CONFIG: repeated --config",
              2,
            )
          }
          seen = true
        }
      }
      run_config(options)
    }
    Some(("search", options)) => run_search(options)
    Some(("export", options)) => run_export(options)
    Some(("item", item)) => {
      let (action, options) = item.subcommand().unwrap()
      if action == "list" {
        return run_list(options)
      }
      let json = options.get_flag("json")
      let keys = options.get_many("key").unwrap()
      if keys.length() > 1 {
        return run_many(options, keys)
      }
      let key = @sdk.ItemKey::parse(keys[0]) catch {
        _ => return report(json, "INVALID_INPUT", "Invalid item key", 2)
      }
      let client = configured_client(options)
      let value = client.personal_library().items().get(key) catch {
          @sdk.ClientError(f) => return report_failure(json, f)
          e => raise e
        }
      if selecting(options) {
        return print_selection(options, value.server_id, [value.key.0])
      }
      if !json {
        return @stdio.stdout.text.write(item_details(value))
      }
      let result : Json = {
        "data": value.raw,
        "meta": {
          "schema_version": 1,
          "library": "personal",
          "server_id": value.server_id.0,
        },
      }
      @stdio.stdout.text.write(result.stringify() + "\n")
    }
    Some(("status", options)) => {
      let json = options.get_flag("json")
      let client = configured_client(options)
      let info = client.server_info() catch {
        @sdk.ClientError(f) => return report_failure(json, f)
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
    }
    _ => @stdio.stdout.text.write(render_offline(cli, matches))
  }
}
