///|
fn attachment_usage(args : Array[String]) -> String? {
  for i = 1; i < args.length(); {
    match args[i] {
      "--config" => continue i + 2
      "--" => break None
      arg if arg.has_prefix("-") => continue i + 1
      "attachment" =>
        break Some(
          "Usage: zotctl attachment <list|get|path|open|create|link|update|trash> [OPTIONS]\n",
        )
      "open" =>
        break Some("Usage: zotctl open PARENT [--attachment KEY] [OPTIONS]\n")
      _ => break None
    }
  } nobreak {
    None
  }
}

///|
fn attachment_command() -> @clap.Command {
  @clap.Command::new("attachment")
  .about("Inspect and manage local Zotero attachment records")
  .subcommand_required(true)
  .subcommand(trash_write_command(false, "attachments"))
  .subcommand(
    local_options(
      @clap.Command::new("create")
      .about("Create an attachment record. Does not upload a file.")
      .arg(@clap.Arg::new("mode").long("mode").required(true))
      .arg(@clap.Arg::new("title").long("title").required(true))
      .arg(@clap.Arg::new("url").long("url"))
      .arg(@clap.Arg::new("filename").long("filename"))
      .arg(@clap.Arg::new("library").long("library"))
      .arg(@clap.Arg::new("parent").long("parent"))
      .arg(@clap.Arg::new("content-type").long("content-type"))
      .arg(@clap.Arg::new("dry-run").long("dry-run").action(SetTrue)),
    ),
  )
  .subcommand(
    local_options(
      @clap.Command::new("link")
      .about(
        "Store a local path in the personal Zotero library. Does not upload the file.",
      )
      .arg(@clap.Arg::new("path").index(1).required(true).value_name("PATH"))
      .arg(@clap.Arg::new("title").long("title").required(true))
      .arg(@clap.Arg::new("parent").long("parent"))
      .arg(@clap.Arg::new("content-type").long("content-type"))
      .arg(@clap.Arg::new("library").long("library"))
      .arg(@clap.Arg::new("dry-run").long("dry-run").action(SetTrue)),
    ),
  )
  .subcommand(
    attachment_key_command(
      "update", "Update existing attachment metadata; does not replace the file.",
    )
    .arg(@clap.Arg::new("title").long("title"))
    .arg(@clap.Arg::new("url").long("url"))
    .arg(@clap.Arg::new("content-type").long("content-type"))
    .arg(@clap.Arg::new("dry-run").long("dry-run").action(SetTrue)),
  )
  .subcommand(
    attachment_key_command(
      "get", "Read attachment metadata without reading the file",
    ),
  )
  .subcommand(
    attachment_key_command(
      "open", "Open the specified local PDF in the system reader",
    ),
  )
  .subcommand(
    attachment_key_command(
      "path", "Resolve the path of a readable local attachment",
    ),
  )
  .subcommand(
    selection_options(
      @clap.Command::new("list")
      .about(
        "List direct attachments of a bibliographic item in the selected library",
      )
      .arg(
        @clap.Arg::new("parent").long("parent").required(true).value_name("KEY"),
      ),
    )
    .arg(@clap.Arg::new("all").long("all").action(SetTrue))
    .arg(@clap.Arg::new("start").long("start"))
    .arg(@clap.Arg::new("limit").long("limit")),
  )
}

///|
async fn parse_attachment_key(json : Bool, value : String) -> @sdk.ItemKey {
  @sdk.ItemKey::parse(value) catch {
    _ => report(json, "INVALID_INPUT", "Invalid item key", 2)
  }
}

///|
fn attachment_parent(item : @sdk.Item) -> String? {
  match item.raw {
    { "data": { "parentItem": String(key), .. }, .. } => Some(key)
    _ => None
  }
}

///|
priv enum AttachmentMode {
  ImportedFile
  ImportedUrl
  LinkedFile
  LinkedUrl
  Unsupported
}

///|
fn attachment_mode(item : @sdk.Item) -> AttachmentMode {
  match item.raw {
    { "data": { "linkMode": "imported_file", .. }, .. } => ImportedFile
    { "data": { "linkMode": "imported_url", .. }, .. } => ImportedUrl
    { "data": { "linkMode": "linked_file", .. }, .. } => LinkedFile
    { "data": { "linkMode": "linked_url", .. }, .. } => LinkedUrl
    _ => Unsupported
  }
}

///|
fn AttachmentMode::label(self : AttachmentMode) -> String {
  match self {
    ImportedFile => "imported_file"
    ImportedUrl => "imported_url"
    LinkedFile => "linked_file"
    LinkedUrl => "linked_url"
    Unsupported => "unsupported"
  }
}

///|
fn attachment_summary(item : @sdk.Item, library : String) -> Json {
  let version = item.version.0
  {
    "key": item.key.0,
    "library": library,
    "version": Json::number(version.to_double(), repr=version.to_string()),
    "item_type": "attachment",
    "parent_key": match attachment_parent(item) {
      Some(key) => Json::string(key)
      None => Json::null()
    },
    "link_mode": attachment_mode(item).label(),
  }
}

///|
fn attachment_table(entries : Array[@sdk.Item], library : String) -> String {
  let rows = [["Library", "Key", "Version", "Parent", "Mode"]]
  for item in entries {
    rows.push([
      library,
      item.key.0,
      item.version.0.to_string(),
      attachment_parent(item).unwrap_or("-"),
      attachment_mode(item).label(),
    ])
  }
  @tabular.Table::from_rows(rows).to_string() + "\n"
}

///|
async fn run_attachment_list(options : @clap.ArgMatches) -> Unit {
  let json = options.get_flag("json")
  let parent = parse_attachment_key(json, options.get_one("parent").unwrap())
  let values = request_item_settings(options)
  let (start, limit, _) = list_page_arguments(options, values["limit"].value) catch {
    _ =>
      return report(
        json, "INVALID_INPUT", "Invalid attachment list argument", 2,
      )
  }
  let (selected, library) = item_library(values, request_client(values))
  let result = selected
    .attachments()
    .list(parent, start?, limit?, all=options.get_flag("all")) catch {
      @sdk.ClientError(f) => return report_failure(json, f, library~)
      e => raise e
    }
  print_page(
    result,
    options,
    entries => attachment_table(entries, library),
    library~,
    project=item => attachment_summary(item, library),
  )
}

///|
fn attachment_key_command(name : String, help : String) -> @clap.Command {
  local_options(
    @clap.Command::new(name)
    .about(help)
    .arg(@clap.Arg::new("key").index(1).required(true).value_name("KEY"))
    .arg(@clap.Arg::new("library").long("library")),
  )
}

///|
async fn run_attachment(command : @clap.ArgMatches) -> Unit {
  let (action, options) = command.subcommand().unwrap()
  if action == "create" {
    return run_attachment_create(options)
  }
  if action == "link" {
    return run_attachment_link(options)
  }
  if action == "update" {
    return run_attachment_update(options)
  }
  if action == "trash" {
    return run_trash_write(options, false, Some("attachment"))
  }
  if action == "list" {
    return run_attachment_list(options)
  }
  let json = options.get_flag("json")
  let key = parse_attachment_key(json, options.get_one("key").unwrap())
  let values = request_item_settings(options)
  let (selected, library) = item_library(values, request_client(values))
  let item = selected.attachments().get(key) catch {
      @sdk.ClientError(f) => return report_failure(json, f, library~)
      e => raise e
    }
  if action == "open" {
    return run_attachment_open(item, selected.attachments(), library, json)
  }
  if action == "path" {
    return run_attachment_path(item, selected.attachments(), library, json)
  }
  if !json {
    return @stdio.stdout.text.write(attachment_table([item], library))
  }
  print_attachment_json(item, library)
}

///|
async fn print_attachment_json(item : @sdk.Item, library : String) -> Unit {
  let doc : Json = {
    "data": attachment_summary(item, library),
    "meta": {
      "schema_version": 1,
      "library": library,
      "server_id": item.server_id.0,
    },
  }
  @stdio.stdout.text.write(doc.stringify() + "\n")
}
