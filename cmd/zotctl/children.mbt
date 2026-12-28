///|
fn children_command() -> @clap.Command {
  page_options(
    @clap.Command::new("children")
    .about(
      "List direct children of a parent item. Select personal (default) or group:<id> with --library, ZOTCTL_LIBRARY, or config library.",
    )
    .arg(@clap.Arg::new("key").index(1).required(true).value_name("KEY")),
  ).arg(@clap.Arg::new("since").long("since"))
}

///|
async fn run_children(options : @clap.ArgMatches) -> Unit {
  let json = options.get_flag("json")
  let parent = @sdk.ItemKey::parse(options.get_one("key").unwrap()) catch {
    _ => return report(json, "INVALID_INPUT", "Invalid item key", 2)
  }
  let values = request_item_settings(options)
  let (start, limit, since) = list_page_arguments(
    options,
    values["limit"].value,
  ) catch {
    _ => return report(json, "INVALID_INPUT", "Invalid children argument", 2)
  }
  let (items, library) = item_target(values)
  let result = items.children(
    parent,
    start?,
    limit?,
    since?,
    all=options.get_flag("all"),
    sort?=options.get_one("sort"),
    direction?=options.get_one("direction"),
  ) catch {
    @sdk.ClientError(f) => return report_failure(json, f)
    e => raise e
  }
  print_page(result, options, entries => list_table(entries, library), library~)
}
