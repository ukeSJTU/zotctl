///|
fn list_command() -> @clap.Command {
  page_options(
    @clap.Command::new("list").about(
      "List personal library items without merging children",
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
async fn run_list(options : @clap.ArgMatches) -> Unit {
  let json = options.get_flag("json")
  let (start, limit, since) = (
    number(options, "start"),
    number(options, "limit"),
    options
    .get_one("since")
    .map(s => {
      guard decimal_digits(s) else { fail("invalid since") }
      @string.parse_int64(s, radix=10)
    }),
  ) catch {
    _ => return report(json, "INVALID_INPUT", "Invalid list argument", 2)
  }
  let result = configured_client(options)
    .personal_library()
    .items()
    .list(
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
  print_page(result, options, list_table)
}

///|
fn raw_title(item : @sdk.Item) -> String {
  match item.raw {
    { "data": { "title": String(value), .. }, .. } => value
    _ => ""
  }
}

///|
fn list_table(entries : Array[@sdk.Item]) -> String {
  let rows = [["Library", "Key", "Type", "Version", "Title"]]
  for item in entries {
    let title = raw_title(item)
    rows.push(
      [
        "personal",
        item.key.0,
        item.item_type,
        item.version.0.to_string(),
        title,
      ].map(cell),
    )
  }
  @tabular.Table::from_rows(rows).to_string() + "\n"
}
