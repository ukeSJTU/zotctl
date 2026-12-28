///|
fn search_command() -> @clap.Command {
  local_options(
    @clap.Command::new("search").about("Search personal library bibliographies"),
  )
  .arg(@clap.Arg::new("keyword").index(1))
  .arg(@clap.Arg::new("author").long("author"))
  .arg(@clap.Arg::new("year").long("year"))
  .arg(@clap.Arg::new("all").long("all").action(SetTrue))
  .arg(
    @clap.Arg::new("include-children").long("include-children").action(SetTrue),
  )
  .arg(@clap.Arg::new("fulltext").long("fulltext").action(SetTrue))
  .arg(@clap.Arg::new("sort").long("sort"))
  .arg(@clap.Arg::new("direction").long("direction"))
  .arg(@clap.Arg::new("start").long("start"))
  .arg(@clap.Arg::new("limit").long("limit"))
}

///|
fn cell(text : String) -> String {
  if text.is_empty() {
    return "(missing)"
  }
  let out = StringBuilder()
  for c in text {
    if c < ' ' ||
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
fn search_table(entries : Array[@sdk.Item]) -> String {
  let rows = [["Library", "Key", "Title", "Creators", "Year", "DOI"]]
  for item in entries {
    let row = match item.data {
      Bibliography(b) =>
        [
          "personal",
          item.key.0,
          b.title,
          creator_names(b),
          b.year().unwrap_or(""),
          b.doi.unwrap_or(""),
        ]
      _ => {
        let title = match item.raw {
          { "data": { "title": String(value), .. }, .. } => value
          _ => ""
        }
        ["personal", item.key.0, title, "", "", ""]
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
  let (start, limit) = (number(options, "start"), number(options, "limit")) catch {
    _ => return report(json, "INVALID_INPUT", "Invalid page bounds", 2)
  }
  let result = configured_client(options)
    .personal_library()
    .items()
    .search(query, start?, limit?, all~) catch {
      @sdk.ClientError(f) => return report_failure(json, f)
      e => raise e
    }
  if !json {
    for warning in result.warnings {
      @stdio.stderr.text.write(warning + "\n")
    }
    return @stdio.stdout.text.write(search_table(result.entries))
  }
  let sources : Map[String, Json] = Map([])
  for key, keys in result.sources {
    sources[key] = Json::array(keys.map(Json::string))
  }
  let version = result.version.0
  let output : Json = {
    "data": Json::array(result.entries.map(i => i.raw)),
    "meta": {
      "schema_version": 1,
      "library": "personal",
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
