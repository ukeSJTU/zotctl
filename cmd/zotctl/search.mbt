///|
fn search_command() -> @clap.Command {
  page_options(
    @clap.Command::new("search").about(
      "Search bibliographies and child matches. Select personal (default) or group:<id> with --library, ZOTCTL_LIBRARY, or config library.",
    ),
  )
  .arg(@clap.Arg::new("keyword").index(1))
  .arg(@clap.Arg::new("author").long("author"))
  .arg(@clap.Arg::new("year").long("year"))
  .arg(
    @clap.Arg::new("include-children").long("include-children").action(SetTrue),
  )
  .arg(@clap.Arg::new("fulltext").long("fulltext").action(SetTrue))
}

///|
fn cell(text : String) -> String {
  if text.is_empty() {
    return "(missing)"
  }
  terminal_text(text)
}

///|
fn terminal_text(text : String, preserve_layout~ : Bool = false) -> String {
  let out = StringBuilder()
  for c in text {
    if preserve_layout && c is ('\n' | '\t') {
      out.write_char(c)
    } else if c < ' ' ||
      (c >= '\u007f' && c <= '\u009f') ||
      c == '\u2028' ||
      c == '\u2029' {
      out.write_char(' ')
    } else {
      out.write_char(c)
    }
  }
  out.to_string()
}

///|
fn search_table(entries : Array[@sdk.Item], library : String) -> String {
  let rows = [["Library", "Key", "Title", "Creators", "Year", "DOI"]]
  for item in entries {
    let row = match item.data {
      Bibliography(b) =>
        [
          library,
          item.key.0,
          b.title,
          creator_names(b),
          b.year().unwrap_or(""),
          b.doi.unwrap_or(""),
        ]
      _ => {
        let title = raw_title(item)
        [library, item.key.0, title, "", "", ""]
      }
    }
    rows.push(row.map(cell))
  }
  @tabular.Table::from_rows(rows).to_string() + "\n"
}

///|
async fn run_search(options : @clap.ArgMatches) -> Unit {
  let query = @sdk.ItemQuery::new(
    keyword=options.get_one("keyword").unwrap_or(""),
    author?=options.get_one("author"),
    year?=options.get_one("year"),
    fulltext=options.get_flag("fulltext"),
    include_children=options.get_flag("include-children"),
    sort?=options.get_one("sort"),
    direction?=options.get_one("direction"),
  )
  let json = options.get_flag("json")
  let all = options.get_flag("all")
  let values = request_item_settings(options)
  let (start, limit) = (
    number(options, "start"),
    page_limit(options, values["limit"].value),
  ) catch {
    _ => return report(json, "INVALID_INPUT", "Invalid page bounds", 2)
  }
  let (items, library) = item_target(values)
  let result = items.search(query, start?, limit?, all~) catch {
    @sdk.ClientError(f) => return report_failure(json, f, library~)
    e => raise e
  }
  print_page(
    result,
    options,
    entries => search_table(entries, library),
    library~,
  )
}

///|
async fn print_page(
  result : @sdk.Page[@sdk.Item],
  options : @clap.ArgMatches,
  table : (Array[@sdk.Item]) -> String,
  library~ : String,
  project~ : (@sdk.Item) -> Json = item => item.raw,
) -> Unit {
  print_projected_page(
    result,
    options,
    table,
    library,
    item => item.key.0,
    project,
  )
}

///|
async fn[T] print_projected_page(
  result : @sdk.Page[T],
  options : @clap.ArgMatches,
  table : (Array[T]) -> String,
  library : String,
  key : (T) -> String,
  project : (T) -> Json,
) -> Unit {
  let user_id = if options.get_flag("refs") && library == "personal" {
    result.personal_user_id() catch {
      @sdk.ClientError(_) => return report_refs_account_mismatch()
    }
  } else {
    None
  }
  print_warnings(options, result.warnings)
  if !options.get_flag("json") {
    if selecting(options) {
      return print_selection(
        options,
        result.server_id,
        result.entries.map(key),
        library~,
        user_id?,
      )
    }
    return @stdio.stdout.text.write(table(result.entries))
  }
  let sources : Map[String, Json] = Map([])
  for key, keys in result.sources {
    sources[key] = Json::array(keys.map(Json::string))
  }
  let version = result.version.0
  let output : Json = {
    "data": Json::array(result.entries.map(project)),
    "meta": {
      "schema_version": 1,
      "library": library,
      "server_id": result.server_id.0,
      "library_version": Json::number(
        version.to_double(),
        repr=version.to_string(),
      ),
      "start": result.start,
      "limit": match result.limit {
        None => Json::null()
        Some(n) => Json::number(n.to_double())
      },
      "total": result.total,
      "next_start": match result.next_start {
        Some(n) => Json::number(n.to_double())
        None => Json::null()
      },
      "sources": Json::object(sources),
      "warnings": Json::array(result.warnings.map(Json::string)),
    },
  }
  @stdio.stdout.text.write(output.stringify() + "\n")
}
