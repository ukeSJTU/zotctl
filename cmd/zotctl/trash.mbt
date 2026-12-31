///|
fn trash_command() -> @clap.Command {
  @clap.Command::new("trash")
  .about("Browse, restore or permanently delete selected Zotero trash items")
  .subcommand_required(true)
  .subcommand(trash_write_command(true, "items"))
  .subcommand(trash_delete_command())
  .subcommand(
    selection_options(
      @clap.Command::new("list").about(
        "Browse the trash in one library. An inherited item has no deletion marker of its own; its source is a directly deleted parent or supported ancestor. Neither is permission to restore or delete.",
      ),
    )
    .arg(@clap.Arg::new("all").long("all").action(SetTrue))
    .arg(@clap.Arg::new("start").long("start"))
    .arg(@clap.Arg::new("limit").long("limit"))
    .arg(
      @clap.Arg::new("top")
      .long("top")
      .action(SetTrue)
      .help(
        "Only top-level records; even directly deleted child items are excluded",
      ),
    ),
  )
}

///|
async fn run_trash_list(options : @clap.ArgMatches) -> Unit {
  let json = options.get_flag("json")
  let values = request_item_settings(options)
  let (start, limit) = (
    number(options, "start"),
    page_limit(options, values["limit"].value),
  ) catch {
    _ => return report(json, "INVALID_INPUT", "Invalid page bounds", 2)
  }
  let (items, library) = item_target(values)
  let result = items.list_trash(
    start?,
    limit?,
    all=options.get_flag("all"),
    top=options.get_flag("top"),
  ) catch {
    @sdk.ClientError(f) => return report_failure(json, f, library~)
    e => raise e
  }
  print_projected_page(
    result,
    options,
    entries => trash_table(entries, library),
    library,
    entry => entry.item.key.0,
    trash_json,
  )
}

///|
fn trash_source(entry : @sdk.TrashEntry) -> (String, String) {
  match entry.source {
    Direct => ("direct", entry.item.key.0)
    Inherited(key) => ("inherited", key.0)
  }
}

///|
fn trash_item_type(text : String) -> String {
  let clean = StringBuilder()
  for c in text {
    if c
      is ('\u{061C}'
      | '\u{200E}'
      | '\u{200F}'
      | '\u{202A}'..<='\u{202E}'
      | '\u{2066}'..<='\u{2069}') {
      clean.write_char(' ')
    } else {
      clean.write_char(c)
    }
  }
  terminal_text(clean.to_string())
}

///|
fn trash_json(entry : @sdk.TrashEntry) -> Json {
  let (kind, source) = trash_source(entry)
  let version = entry.item.version.0
  {
    "key": entry.item.key.0,
    "item_type": trash_item_type(entry.item.item_type),
    "version": Json::number(version.to_double(), repr=version.to_string()),
    "trash": kind,
    "source_key": source,
  }
}

///|
fn trash_table(entries : Array[@sdk.TrashEntry], library : String) -> String {
  let rows = [["Library", "Key", "Type", "Version", "Trash", "Source"]]
  for entry in entries {
    let (kind, source) = trash_source(entry)
    rows.push(
      [
        library,
        entry.item.key.0,
        trash_item_type(entry.item.item_type),
        entry.item.version.0.to_string(),
        kind,
        source,
      ].map(cell),
    )
  }
  @tabular.Table::from_rows(rows).to_string() + "\n"
}
