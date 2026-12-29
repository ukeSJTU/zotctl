///|
fn library_command() -> @clap.Command {
  @clap.Command::new("library")
  .about("Discover and inspect local library targets")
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
  .subcommand(
    local_options(
      @clap.Command::new("get").about(
        "Identify a library without reading its contents. Select personal (default) or group:<id> with --library, ZOTCTL_LIBRARY, or config library.",
      ),
    ).arg(@clap.Arg::new("library").long("library").value_name("TARGET")),
  )
}

///|
async fn run_library_get(options : @clap.ArgMatches) -> Unit {
  let json = options.get_flag("json")
  let values = request_settings(options, group_target=true)
  let client = request_client(values)
  let (server_id, group) = try {
    match parse_group_target(values["library"].value) {
      None => (client.server_info().server_id, None)
      Some(id) => {
        let group = client.group_library(id).group_info()
        (group.server_id, Some(group))
      }
    }
  } catch {
    @sdk.ClientError(f) =>
      return report_failure(json, f, include_code_and_status=true)
    e => raise e
  }
  let library = library_target(group)
  if !json {
    let header = "Library: \{library}\nServer ID: \{cell(server_id.0)}\n"
    let metadata = match group {
      None => ""
      Some(group) =>
        "Name: \{cell(group.name)}\nMetadata Version: \{group.version.0}\n"
    }
    return @stdio.stdout.text.write(header + metadata)
  }
  let doc : Json = {
    "data": library_data(group),
    "meta": {
      "schema_version": 1,
      "server_id": server_id.0,
      "library": library,
    },
  }
  @stdio.stdout.text.write(doc.stringify() + "\n")
}

///|
fn library_target(group : @sdk.Group?) -> String {
  group.map_or("personal", g => format_group_target(g.id))
}

///|
fn library_data(group : @sdk.Group?) -> Json {
  {
    "library": library_target(group),
    "group": group.map_or(Json::null(), g => g.raw),
  }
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
      Personal => library_data(None)
      Group(group) => library_data(Some(group))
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
