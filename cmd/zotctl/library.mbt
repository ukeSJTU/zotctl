///|
fn library_command() -> @clap.Command {
  @clap.Command::new("library")
  .about("Discover local library targets")
  .subcommand_required(true)
  .subcommand(
    local_options(
      @clap.Command::new("list").about(
        "List personal and local group targets. Metadata does not establish library contents or access.",
      ),
    )
    .arg(@clap.Arg::new("start").long("start"))
    .arg(@clap.Arg::new("limit").long("limit"))
    .arg(
      @clap.Arg::new("all")
      .long("all")
      .action(SetTrue)
      .help("Read all pages (not a snapshot); omit --start and --limit"),
    ),
  )
}

///|
async fn run_library_list(options : @clap.ArgMatches) -> Unit {
  let json = options.get_flag("json")
  let values = request_settings(options)
  let (start, limit) = (
    number(options, "start"),
    page_limit(options, values["limit"].value),
  ) catch {
    _ =>
      return report(json, "INVALID_INPUT", "Invalid library list argument", 2)
  }
  let page = request_client(values).list_libraries(
    start?,
    limit?,
    all=options.get_flag("all"),
  ) catch {
    @sdk.ClientError(f) =>
      return report_failure(json, f, include_code_and_status=true)
    e => raise e
  }
  if !json {
    let rows = [["Library", "Name", "Metadata Version"]]
    for entry in page.entries {
      rows.push(
        match entry {
          Personal => ["personal", "", ""]
          Group(group) =>
            [
              format_group_target(group.id),
              cell(group.name),
              group.version.0.to_string(),
            ]
        },
      )
    }
    return @stdio.stdout.text.write(
      @tabular.Table::from_rows(rows).to_string() + "\n",
    )
  }
  let data : Array[Json] = page.entries.map(entry => {
    match entry {
      Personal => { "library": "personal", "group": Json::null() }
      Group(group) =>
        { "library": format_group_target(group.id), "group": group.raw }
    }
  })
  let doc : Json = {
    "data": Json::array(data),
    "meta": {
      "schema_version": 1,
      "server_id": page.server_id.0,
      "start": page.start,
      "limit": page.limit.map_or(Json::null(), n => Json::number(n.to_double())),
      "total": page.total,
      "next_start": page.next_start.map_or(Json::null(), n => {
        Json::number(n.to_double())
      }),
    },
  }
  @stdio.stdout.text.write(doc.stringify() + "\n")
}
