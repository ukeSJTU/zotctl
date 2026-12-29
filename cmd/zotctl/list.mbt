///|
fn list_command() -> @clap.Command {
  page_options(
    @clap.Command::new("list").about(
      "List raw items without merging children. Select personal (default) or group:<id> with --library, ZOTCTL_LIBRARY, or config library.",
    ),
  )
  .arg(@clap.Arg::new("top").long("top").action(SetTrue))
  .arg(@clap.Arg::new("since").long("since"))
  .arg(@clap.Arg::new("keyword").long("keyword"))
}

///|
fn page_options(command : @clap.Command) -> @clap.Command {
  selection_options(command)
  .arg(@clap.Arg::new("all").long("all").action(SetTrue))
  .arg(@clap.Arg::new("sort").long("sort"))
  .arg(@clap.Arg::new("direction").long("direction"))
  .arg(@clap.Arg::new("start").long("start"))
  .arg(@clap.Arg::new("limit").long("limit"))
}

///|
fn page_limit(options : @clap.ArgMatches, value : String) -> Int32? raise {
  if options.get_flag("all") {
    return number(options, "limit")
  }
  guard decimal_digits(value) else { fail("invalid limit") }
  Some(@string.parse_int(value, radix=10))
}

///|
fn list_page_arguments(
  options : @clap.ArgMatches,
  configured_limit : String,
) -> (Int32?, Int32?, Int64?) raise {
  let start = number(options, "start")
  let limit = page_limit(options, configured_limit)
  let since = options
    .get_one("since")
    .map(s => {
      guard decimal_digits(s) else { fail("invalid since") }
      @string.parse_int64(s, radix=10)
    })
  (start, limit, since)
}

///|
async fn run_list(options : @clap.ArgMatches) -> Unit {
  let json = options.get_flag("json")
  let values = request_item_settings(options)
  let (start, limit, since) = list_page_arguments(
    options,
    values["limit"].value,
  ) catch {
    _ => return report(json, "INVALID_INPUT", "Invalid list argument", 2)
  }
  let (items, library) = item_target(values)
  let result = items.list(
    start?,
    limit?,
    since?,
    top=options.get_flag("top"),
    keyword?=options.get_one("keyword"),
    sort?=options.get_one("sort"),
    direction?=options.get_one("direction"),
    all=options.get_flag("all"),
  ) catch {
    @sdk.ClientError(f) => return report_failure(json, f)
    e => raise e
  }
  print_page(result, options, entries => list_table(entries, library), library~)
}

///|
fn raw_title(item : @sdk.Item) -> String {
  match item.raw {
    { "data": { "title": String(value), .. }, .. } => value
    _ => ""
  }
}

///|
fn list_table(
  entries : Array[@sdk.Item],
  library : String,
  format~ : (String) -> String = cell,
) -> String {
  let rows = [["Library", "Key", "Type", "Version", "Title"]]
  for item in entries {
    let title = raw_title(item)
    rows.push(
      [library, item.key.0, item.item_type, item.version.0.to_string(), title].map(
        format,
      ),
    )
  }
  @tabular.Table::from_rows(rows).to_string() + "\n"
}
