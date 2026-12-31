///|
fn connection_options(cmd : @clap.Command) -> @clap.Command {
  cmd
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
    "An independent CLI for Zotero. Read items, diagnose the service or run an offline demo. Help and version queries work offline.",
  )
  .arg(@clap.Arg::new("config").long("config").global(true).value_name("PATH"))
  .arg(
    @clap.Arg::new("verbose")
    .long("verbose")
    .global(true)
    .action(SetTrue)
    .help("Print the successful command name on stderr outside JSON mode"),
  )
  .arg(
    @clap.Arg::new("quiet")
    .long("quiet")
    .conflicts_with("verbose")
    .global(true)
    .action(SetTrue)
    .help("Suppress library change warnings; conflicts with --verbose"),
  )
  .arg(
    @clap.Arg::new("no-color")
    .long("no-color")
    .global(true)
    .action(SetTrue)
    .help("Keep CLI output uncolored (the default)"),
  )
  .arg(
    @clap.Arg::new("non-interactive")
    .long("non-interactive")
    .global(true)
    .action(SetTrue)
    .help("Never request a desktop authorization prompt"),
  )
  .subcommand(config_command())
  .subcommand(library_command())
  .subcommand(collection_command())
  .subcommand(tag_command())
  .subcommand(trash_command())
  .subcommand(note_command())
  .subcommand(annotation_command())
  .subcommand(attachment_command())
  .subcommand(fulltext_command())
  .subcommand(read_command())
  .subcommand(check_command())
  .subcommand(parent_open_command())
  .subcommand(schema_command())
  .subcommand(
    @clap.Command::new("auth")
    .about("Manage local write permission")
    .subcommand(
      local_options(
        @clap.Command::new("request").about(
          "Request permission for editable libraries at a trusted local instance. Requires terminal stdin and stderr. Storage unavailable means saving was not confirmed. Revoke remembered grants in Zotero.",
        ),
      ),
    )
    .subcommand(
      local_options(
        @clap.Command::new("clear").about(
          "Use a trusted loopback service. Forget only its local credential; does not revoke Zotero permission",
        ),
      ),
    )
    .subcommand_required(true)
    .subcommand(
      local_options(
        @clap.Command::new("status").about(
          "Check for a saved credential without testing its validity",
        ),
      ),
    ),
  )
  .subcommand(search_command())
  .subcommand(export_command())
  .subcommand(import_command())
  .subcommand(
    local_options(
      @clap.Command::new("status").about(
        "Identify the local Zotero service without accessing a library",
      ),
    ),
  )
  .subcommand(
    @clap.Command::new("item")
    .about("Inspect, create, or update items in a Zotero library")
    .subcommand_required(true)
    .subcommand(item_create_command())
    .subcommand(item_update_command())
    .subcommand(trash_write_command(false, "items"))
    .subcommand(list_command())
    .subcommand(children_command())
    .subcommand(
      selection_options(
        @clap.Command::new("get")
        .about(
          "Read one item or report multiple keys in input order. Select personal (default) or group:<id> with --library, ZOTCTL_LIBRARY, or config library.",
        )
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
  details~ : Map[String, Json] = {},
  storage? : String,
) -> T {
  let fields : Map[String, Json] = { "code": code, "message": message }
  if status is Some(n) {
    fields["http_status"] = Json::number(n.to_double())
  }
  if delay is Some(n) {
    details["retry_after_seconds"] = Json::number(
      n.to_double(),
      repr=n.to_string(),
    )
  }
  if storage is Some(state) {
    details["storage"] = Json::string(state)
  }
  if !details.is_empty() {
    fields["details"] = Json::object(details)
  }
  let doc : Json = {
    "error": Json::object(fields),
    "meta": { "schema_version": 1 },
  }
  let message = match storage {
    Some(state) => message + "; credential: " + state
    None => message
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
async fn[T] report_failure(
  json : Bool,
  f : @sdk.Failure,
  include_code_and_status~ : Bool = false,
  library~ : String = "personal",
  storage? : String,
) -> T {
  let (code, message, exit) = failure_label(f)
  let message = if include_code_and_status {
    let suffix = match f.http_status {
      Some(status) => " (HTTP \{status})"
      None => ""
    }
    code + ": " + message + suffix
  } else {
    message
  }
  let details : Map[String, Json] = if f.reason is NotFound &&
    f.item_key is Some(key) {
    { "library": library, "key": key.0 }
  } else {
    {}
  }
  report(
    json,
    code,
    message,
    exit,
    details~,
    status?=f.http_status,
    delay?=f.retry_after_seconds,
    storage?,
  )
}

///|
fn failure_label(f : @sdk.Failure) -> (String, String, Int32) {
  match f.reason {
    InputError => ("INVALID_INPUT", "Invalid input", 2)
    LibraryMismatch =>
      ("LIBRARY_MISMATCH", "Cached item belongs to a different library", 2)
    InstanceChanged => ("INSTANCE_CHANGED", "Zotero instance changed", 4)
    VersionConflict =>
      ("VERSION_CONFLICT", "Zotero version changed during the read", 4)
    NotFound => ("ITEM_NOT_FOUND", "Item not found", 1)
    Connection => ("CONNECTION_FAILED", "Could not connect to Zotero", 1)
    Timeout => ("TIMEOUT", "Zotero request timed out", 1)
    ApiDisabled =>
      ("API_DISABLED", "Enable the local API in Zotero settings", 1)
    ReadOnly => ("READ_ONLY", "Library is read-only", 3)
    AuthDenied => ("AUTH_DENIED", "Authorization denied", 3)
    AuthRequired => ("AUTH_REQUIRED", "Authorization required", 3)
    UnsupportedVersion =>
      ("UNSUPPORTED_VERSION", "Expected Zotero 10 and Local API v3", 1)
    InvalidResponse => ("INVALID_RESPONSE", "Invalid Zotero response", 1)
    _ => ("HTTP_ERROR", "Local API request failed", 1)
  }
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
fn item_details(item : @sdk.Item, library : String) -> String {
  let header = "Library: \{library}\nKey: \{item.key.0}\nVersion: \{item.version.0}\nType: \{item.item_type}\n"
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
    if arg.has_prefix("--config=") ||
      arg
      is ("--non-interactive"
      | "--json"
      | "--no-color"
      | "--quiet"
      | "--verbose") {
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
    if args[i - 1]
      is ("--timeout"
      | "--start"
      | "--limit"
      | "--since"
      | "--offset"
      | "--length") &&
      negative_decimal(args[i]) {
      args[i - 1] = args[i - 1] + "=" + args[i]
      ignore(args.remove(i))
    }
  }
  normalize_set_value(args)
  if parsing_tag_command(args) {
    normalize_tag_values(args)
  }
  let cli = command()
  let matches = cli.try_get_matches_from(args) catch {
    e => {
      if e.use_stderr() {
        if parsing_import(args) {
          let json = args
            .iter()
            .take_while(arg => arg != "--")
            .any(arg => arg == "--json")
          return report(
            json, "INVALID_INPUT", "Invalid import options; see zotctl import --help",
            2,
          )
        }
        if parsing_item_action(args, "update") {
          @stdio.stderr.text.write(
            "Usage: zotctl item update [OPTIONS] [KEY]...; see zotctl item update --help\n",
          )
          @env.exit(2)
        }
        if parsing_item_action(args, "create") {
          let json = args
            .iter()
            .take_while(arg => arg != "--")
            .any(arg => arg == "--json")
          return report(
            json, "INVALID_INPUT", "Invalid item create options; see zotctl item create --help",
            2,
          )
        }
        if check_usage(args) is Some(usage) {
          @stdio.stderr.text.write(usage)
          @env.exit(2)
        }
        @stdio.stderr.text.write(
          attachment_usage(args).unwrap_or(
            note_usage(args).unwrap_or(
              annotation_usage(args).unwrap_or(e.message()),
            ),
          ),
        )
        @env.exit(e.exit_code())
      }
      @stdio.stdout.text.write(e.message())
      return
    }
  }
  guard matches.subcommand() is Some((name, sub)) else {
    return @stdio.stdout.text.write(cli.render_help(false))
  }
  let (command, leaf) = if sub.subcommand() is Some((action, options)) {
    (name + " " + action, options)
  } else {
    (name, sub)
  }
  if leaf.get_flag("quiet") && leaf.get_flag("verbose") {
    return report(
      leaf.get_flag("json"),
      "INVALID_INPUT",
      "INVALID_INPUT: --quiet conflicts with --verbose",
      2,
    )
  }
  if name == "help" {
    return @stdio.stdout.text.write(cli.render_help(false))
  }
  if sub.subcommand() is Some(("help", _)) {
    return @stdio.stdout.text.write(
      cli.find_subcommand(name).unwrap().render_help(false),
    )
  }
  if name == "check" &&
    sub.subcommand() is Some(_) &&
    check_has_parent_options(sub) {
    @stdio.stderr.text.write(CHECK_USAGE)
    @env.exit(2)
  }
  if name != "demo" {
    let mut seen = false
    for arg in args {
      if arg == "--" {
        break
      }
      if arg == "--config" || arg.has_prefix("--config=") {
        if seen {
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
  }
  let strict_findings = if name == "check" {
    if command == "check duplicates" {
      run_check_duplicates(leaf)
    } else {
      run_library_check(leaf, command)
    }
  } else {
    dispatch(cli, matches)
    false
  }
  if leaf.get_flag("verbose") && !leaf.get_flag("json") {
    @stdio.stderr.text.write(command + ": ok\n")
  }
  if strict_findings {
    @env.exit(6)
  }
}

///|
priv enum StatusAction {
  Service
  Saved
  Clear
}

///|
async fn run_status(options : @clap.ArgMatches, action : StatusAction) -> Unit {
  let json = options.get_flag("json")
  let client = request_client(request_settings(options))
  let info = client.server_info() catch {
    @sdk.ClientError(f) => return report_failure(json, f)
    e => raise e
  }
  match action {
    Service => ()
    Saved | Clear => return run_credential_action(info, json, action)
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

///|
async fn dispatch(cli : @clap.Command, matches : @clap.ArgMatches) -> Unit {
  match matches.subcommand() {
    Some(("note", note)) =>
      match note.subcommand() {
        Some(("get", options)) => run_note_get(options)
        Some(("list", options)) => run_note_list(options)
        Some(("create", options)) => run_note_create(options)
        Some(("update", options)) => run_note_edit(options, Update)
        Some(("append", options)) => run_note_edit(options, Append)
        Some(("trash", options)) =>
          run_trash_write(options, false, Some("note"))
        _ =>
          @stdio.stdout.text.write(
            cli.find_subcommand("note").unwrap().render_help(false),
          )
      }
    Some(("annotation", annotation)) => {
      let (action, options) = annotation.subcommand().unwrap()
      if action == "list" {
        run_annotation_list(options)
      } else {
        run_annotation_get(options)
      }
    }
    Some(("attachment", options)) => run_attachment(options)
    Some(("fulltext", options)) =>
      run_fulltext_get(options.subcommand().unwrap().1)
    Some(("read", options)) => run_read(options)
    Some(("open", options)) => run_parent_open(options)
    Some(("schema", schema)) => {
      let (action, options) = schema.subcommand().unwrap()
      if action == "get" {
        run_schema(options)
      } else {
        run_schema_catalog(action, options)
      }
    }
    Some(("auth", auth)) => {
      let (name, options) = auth.subcommand().unwrap()
      if name == "request" {
        return request_authorization(options)
      }
      run_status(options, if name == "clear" { Clear } else { Saved })
    }
    Some(("config", options)) => run_config(options)
    Some(("trash", trash)) => {
      let (action, options) = trash.subcommand().unwrap()
      match action {
        "restore" => run_trash_write(options, true, None)
        "delete" => run_trash_delete(options)
        _ => run_trash_list(options)
      }
    }
    Some(("tag", tag)) => {
      let (action, options) = tag.subcommand().unwrap()
      match action {
        "add" => run_tag_membership(options, true)
        "remove" => run_tag_membership(options, false)
        "delete" => run_tag_delete(options)
        "list" => run_tag_list(options)
        _ => run_tag_get(options)
      }
    }
    Some(("collection", collection)) => {
      let (action, options) = collection.subcommand().unwrap()
      match action {
        "list" => run_collection_list(options)
        "get" => run_collection_get(options)
        "tree" => run_collection_tree(options)
        "create" => run_collection_create(options)
        "update" => run_collection_update(options, moving=false)
        "move" => run_collection_update(options, moving=true)
        "delete" => run_collection_delete(options)
        "add" => run_collection_membership(options, true)
        "remove" => run_collection_membership(options, false)
        _ => run_collection_items(options)
      }
    }
    Some(("library", library)) => {
      let (action, options) = library.subcommand().unwrap()
      if action == "get" {
        run_library_get(options)
      } else {
        run_library_list(options)
      }
    }
    Some(("search", options)) => run_search(options)
    Some(("export", options)) => run_export(options)
    Some(("import", options)) => run_import_command(options)
    Some(("item", item)) => {
      let (action, options) = item.subcommand().unwrap()
      if action == "create" {
        return run_item_create(options)
      }
      if action == "update" {
        return run_item_update(options)
      }
      if action == "trash" {
        return run_trash_write(options, false, None)
      }
      if action == "list" {
        return run_list(options)
      }
      if action == "children" {
        return run_children(options)
      }
      let json = options.get_flag("json")
      let keys = options.get_many("key").unwrap()
      if keys.length() > 1 {
        return run_many(options, keys)
      }
      let key = @sdk.ItemKey::parse(keys[0]) catch {
        _ => return report(json, "INVALID_INPUT", "Invalid item key", 2)
      }
      let (items, library) = item_target(request_item_settings(options))
      let value = items.get(key) catch {
        @sdk.ClientError(f) => return report_failure(json, f, library~)
        e => raise e
      }
      if selecting(options) {
        let user_id = if options.get_flag("refs") && library == "personal" {
          guard value.raw is { "library": { "id": id, .. }, .. } else {
            panic()
          }
          Some(@string.parse_int64(id.stringify(), radix=10)) catch {
            _ => panic()
          }
        } else {
          None
        }
        return print_selection(
          options,
          value.server_id,
          [value.key.0],
          library~,
          user_id?,
        )
      }
      if !json {
        return @stdio.stdout.text.write(item_details(value, library))
      }
      let result : Json = {
        "data": value.raw,
        "meta": {
          "schema_version": 1,
          "library": library,
          "server_id": value.server_id.0,
        },
      }
      @stdio.stdout.text.write(result.stringify() + "\n")
    }
    Some(("status", options)) => run_status(options, Service)
    _ => @stdio.stdout.text.write(render_offline(cli, matches))
  }
}
