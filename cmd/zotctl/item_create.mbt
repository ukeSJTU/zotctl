///|
fn parsing_item_action(args : Array[String], action : String) -> Bool {
  let mut skip = false
  let mut item = false
  for arg in args[1:] {
    if skip {
      skip = false
      continue
    }
    if arg == "--config" {
      skip = true
      continue
    }
    if arg == "--" {
      break
    }
    if arg.has_prefix("-") {
      continue
    }
    if item {
      return arg == action
    }
    if arg != "item" {
      return false
    }
    item = true
  }
  false
}

///|
fn item_create_command() -> @clap.Command {
  local_options(
    @clap.Command::new("create").about(
      "Create one bibliographic item in the selected library. Use --dry-run for a read-only preview. This is not an import or duplicate check. Do not retry a WRITE_UNKNOWN blindly.",
    ),
  )
  .arg(@clap.Arg::new("library").long("library").value_name("TARGET"))
  .arg(@clap.Arg::new("dry-run").long("dry-run").action(SetTrue))
  .arg(
    @clap.Arg::new("stdin")
    .long("stdin")
    .action(SetTrue)
    .help("Read one UTF-8 JSON data object instead of field options"),
  )
  .arg(@clap.Arg::new("type").long("type").value_name("TYPE"))
  .arg(@clap.Arg::new("title").long("title"))
  .arg(@clap.Arg::new("date").long("date"))
  .arg(@clap.Arg::new("doi").long("doi"))
  .arg(@clap.Arg::new("url").long("url"))
  .arg(@clap.Arg::new("abstract").long("abstract"))
  .arg(
    @clap.Arg::new("set").long("set").value_name("FIELD=VALUE").action(Append),
  )
  .arg(@clap.Arg::new("tag").long("tag").value_name("TAG").action(Append))
  .arg(
    @clap.Arg::new("collection")
    .long("collection")
    .value_name("KEY")
    .action(Append),
  )
}

///|
async fn item_create_input(options : @clap.ArgMatches) -> String {
  let json = options.get_flag("json")
  guard valid_note_args() else {
    return report(json, "INVALID_INPUT", "Options must be valid UTF-8", 2)
  }
  let fields : Map[String, Json] = Map([])
  for
    (option, field) in [
      ("type", "itemType"),
      ("title", "title"),
      ("date", "date"),
      ("doi", "DOI"),
      ("url", "url"),
      ("abstract", "abstractNote"),
    ] {
    if options.get_one(option) is Some(value) {
      fields[field] = Json::string(value)
    }
  }
  let entries = options.get_many("set").unwrap_or([])
  let tags = options.get_many("tag").unwrap_or([])
  let collections = options.get_many("collection").unwrap_or([])
  if options.get_flag("stdin") {
    guard fields.is_empty() &&
      entries.is_empty() &&
      tags.is_empty() &&
      collections.is_empty() else {
      return report(
        json, "INVALID_INPUT", "--stdin cannot use field options", 2,
      )
    }
    let text = @utf8.decode(@stdio.stdin.read_all()) catch {
      _ =>
        return report(
          json, "INVALID_INPUT", "Expected one UTF-8 JSON data object on stdin",
          2,
        )
    }
    let input = @json.parse(text, reject_duplicate_keys=true) catch {
      _ =>
        return report(
          json, "INVALID_INPUT", "Expected one JSON data object with unique keys on stdin",
          2,
        )
    }
    guard input is Object(_) else {
      return report(
        json, "INVALID_INPUT", "Expected one JSON data object on stdin", 2,
      )
    }
    return text
  }
  guard fields.get("itemType") is Some(String(_)) else {
    return report(json, "INVALID_INPUT", "Choose a bibliographic --type", 2)
  }
  for entry in entries {
    guard entry[:].split_once("=") is Some((name, value)) &&
      !name.is_empty() &&
      !fields.contains(name.to_owned()) &&
      !(name is ("tags" | "collections" | "creators")) else {
      return report(
        json, "INVALID_INPUT", "Use --set FIELD=VALUE once per string field", 2,
      )
    }
    fields[name.to_owned()] = Json::string(value.to_owned())
  }
  if !tags.is_empty() {
    fields["tags"] = Json::array(tags.map(tag => { "tag": tag }))
  }
  if !collections.is_empty() {
    fields["collections"] = Json::array(collections.map(Json::string))
  }
  Json::object(fields).stringify()
}

///|
async fn[T] report_item_create_input(
  json : Bool,
  f : @sdk.Failure,
  library : String,
  storage? : String,
) -> T {
  if f.reason is InputError &&
    f.operation.strip_prefix("new_bibliography.") is Some(field) {
    return report(
      json,
      "INVALID_INPUT",
      "Invalid bibliography input: " + field.to_owned(),
      2,
      details={ "field": Json::string(field.to_owned()) },
      storage?,
    )
  }
  report_failure(json, f, library~, storage?)
}

///|
async fn run_item_create(options : @clap.ArgMatches) -> Unit {
  let json = options.get_flag("json")
  let text = item_create_input(options)
  let settings = request_item_settings(options)
  let client = request_client(settings)
  let (items, library) = item_target(settings, client~)
  let draft = client.schema().new_item(text) catch {
      @sdk.ClientError(f) => return report_item_create_input(json, f, library)
      e => raise e
    }
  let plan = items.preview_create(draft) catch {
    @sdk.ClientError(f) => return report_item_create_input(json, f, library)
    e => raise e
  }
  if !options.get_flag("dry-run") {
    let op = items.create_after_preview(draft, plan) catch {
      @sdk.ClientError(f) => return report_failure(json, f, library~)
    }
    return submit_create_operation(client, op, plan, options, bibliography=true)
  }
  print_note_preview(
    { "action": "create", "after": plan.after },
    plan.server_id,
    plan.library,
    description="create bibliographic item",
    json~,
    escape_bidi=true,
    escape_json=true,
  )
}
