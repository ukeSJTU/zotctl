///|
fn tag_command() -> @clap.Command {
  @clap.Command::new("tag")
  .about("Read and delete library tags, or change direct item tags")
  .subcommand_required(true)
  .subcommand(
    collection_bounds(
      collection_scope(
        @clap.Command::new("list").about(
          "List active tags in the selected library",
        ),
      ),
    )
    .arg(@clap.Arg::new("query").long("query").value_name("TEXT"))
    .arg(
      @clap.Arg::new("starts-with")
      .long("starts-with")
      .action(SetTrue)
      .requires("query"),
    )
    .arg(
      @clap.Arg::new("items")
      .long("items")
      .action(SetTrue)
      .conflicts_with("top")
      .help("List tags on matching active items"),
    )
    .arg(
      @clap.Arg::new("top")
      .long("top")
      .action(SetTrue)
      .help("List direct tags on matching top-level items"),
    )
    .arg(
      @clap.Arg::new("item-query")
      .long("item-query")
      .value_name("TEXT")
      .help("Use Zotero quick-search results; not a per-item text match"),
    )
    .arg(
      @clap.Arg::new("item-query-mode")
      .long("item-query-mode")
      .requires("item-query")
      .value_name("titleCreatorYear|everything")
      .help(
        "everything can include children of matching parents; --top excludes children",
      ),
    )
    .arg(
      @clap.Arg::new("item-tag")
      .long("item-tag")
      .value_name("NAME")
      .action(Append)
      .help(
        "Require a literal item tag; repeat to require all names. Use --item-tag=-NAME for a leading hyphen",
      ),
    )
    .arg(@clap.Arg::new("item-type").long("item-type").value_name("TYPE"))
    .arg(
      @clap.Arg::new("item-key")
      .long("item-key")
      .value_name("KEY")
      .action(Append),
    )
    .arg(
      @clap.Arg::new("include-trashed")
      .long("include-trashed")
      .action(SetTrue)
      .conflicts_with("items")
      .conflicts_with("top")
      .help(
        "Read the full tag directory, including tags attached only to trashed items",
      ),
    ),
  )
  .subcommand(
    collection_scope(@clap.Command::new("get").about("Read one exact tag name")).arg(
      @clap.Arg::new("name").index(1).required(true).value_name("NAME"),
    ),
  )
  .subcommand(tag_membership_command(true))
  .subcommand(tag_membership_command(false))
  .subcommand(tag_delete_command())
}

///|
fn parsing_tag_command(args : Array[String]) -> Bool {
  let mut config_value = false
  for arg in args[1:] {
    if config_value {
      config_value = false
      continue
    }
    if arg == "--config" {
      config_value = true
    } else if arg == "--" {
      return false
    } else if !arg.has_prefix("-") {
      return arg == "tag"
    }
  }
  false
}

///|
fn normalize_tag_values(args : Array[String]) -> Unit {
  for i = 2; i < args.length(); i = i + 1 {
    if args[i - 1] == "--" {
      break
    }
    let value = args[i]
    if args[i - 1]
      is ("--item-tag" | "--item-type" | "--query" | "--item-query") &&
      value.has_prefix("-") &&
      !value.has_prefix("--") {
      args[i - 1] = args[i - 1] + "=" + value
      ignore(args.remove(i))
    }
  }
}

///|
async fn run_tag_list(options : @clap.ArgMatches) -> Unit {
  let json = options.get_flag("json")
  let top = options.get_flag("top")
  let item_scope = top || options.get_flag("items")
  let item_query = options.get_one("item-query")
  let item_query_mode = options.get_one("item-query-mode")
  let item_tags = options.get_many("item-tag").unwrap_or([])
  let item_type = options.get_one("item-type")
  let keys = options.get_many("item-key").unwrap_or([])
  if !item_scope &&
    (
      item_query is Some(_) ||
      item_query_mode is Some(_) ||
      !item_tags.is_empty() ||
      item_type is Some(_) ||
      !keys.is_empty()
    ) {
    return report(
      json, "INVALID_INPUT", "Item conditions require --items or --top", 2,
    )
  }
  let item_keys = keys.map(@sdk.ItemKey::parse) catch {
    _ => return report(json, "INVALID_INPUT", "Invalid item key", 2)
  }
  let values = request_item_settings(options)
  let (start, limit) = (
    number(options, "start"),
    page_limit(options, values["limit"].value),
  ) catch {
    _ => return report(json, "INVALID_INPUT", "Invalid page bounds", 2)
  }
  let (library, target) = item_library(values, request_client(values))
  let query = options.get_one("query")
  let starts_with = options.get_flag("starts-with")
  let all = options.get_flag("all")
  let result = try {
    if item_scope {
      library
      .items()
      .tags(
        top~,
        query?,
        starts_with~,
        item_query?,
        item_query_mode?,
        item_tags~,
        item_type?,
        item_keys~,
        start?,
        limit?,
        all~,
      )
    } else {
      library
      .tags()
      .list(
        query?,
        starts_with~,
        active_only=!options.get_flag("include-trashed"),
        start?,
        limit?,
        all~,
      )
    }
  } catch {
    @sdk.ClientError(f) => return report_tag_failure(json, f, target)
    e => raise e
  }
  print_projected_page(
    result,
    options,
    rows => tag_table(rows, target),
    target,
    row => row.tag,
    tag_row,
  )
}

///|
fn tag_row(tag : @sdk.Tag) -> Json {
  {
    "tag": tag.tag,
    "meta": {
      "type": tag.tag_type.to_int(),
      "numItems": Json::number(
        tag.num_items.to_double(),
        repr=tag.num_items.to_string(),
      ),
    },
  }
}

///|
async fn run_tag_get(options : @clap.ArgMatches) -> Unit {
  let json = options.get_flag("json")
  let values = request_item_settings(options)
  let (library, target) = item_library(values, request_client(values))
  let tag = library.tags().get(options.get_one("name").unwrap()) catch {
      @sdk.ClientError(f) => return report_tag_failure(json, f, target)
      e => raise e
    }
  if json {
    let output : Json = {
      "data": tag_row(tag),
      "meta": {
        "schema_version": 1,
        "library": target,
        "server_id": tag.server_id.0,
        "library_version": Json::number(
          tag.version.0.to_double(),
          repr=tag.version.0.to_string(),
        ),
      },
    }
    @stdio.stdout.text.write(terminal_json(output, escape_bidi=true) + "\n")
  } else {
    @stdio.stdout.text.write(tag_table([tag], target))
  }
}

///|
fn tag_table(tags : Array[@sdk.Tag], library : String) -> String {
  let rows = [["Library", "Tag", "Type", "Library items"]]
  for tag in tags {
    rows.push([
      library,
      terminal_json(Json::string(tag.tag), escape_bidi=true),
      if tag.tag_type == 0L {
        "manual"
      } else {
        "automatic"
      },
      tag.num_items.to_string(),
    ])
  }
  @tabular.Table::from_rows(rows).to_string() + "\n"
}

///|
async fn[T] report_tag_failure(
  json : Bool,
  failure : @sdk.Failure,
  library : String,
) -> T {
  if failure.operation == "tags.membership_unavailable" {
    return report(
      json,
      "TAG_MEMBERSHIP_UNAVAILABLE",
      "Some items omit their tags; active membership cannot be verified. Try tag list --include-trashed without --items or --top.",
      1,
      status?=failure.http_status,
    )
  }
  if failure.reason is NotFound {
    let (code, message) = if failure.operation == "tags.get" {
      if library != "personal" && failure.http_status == Some(404) {
        ("TAG_RESOURCE_NOT_FOUND", "Group library or tag not found")
      } else {
        ("TAG_NOT_FOUND", "Tag not found in the selected library")
      }
    } else {
      ("TAG_RESOURCE_NOT_FOUND", "Tag resource or library not found")
    }
    return report(json, code, message, 1, status?=failure.http_status)
  }
  report_failure(
    json,
    failure,
    library~,
    include_code_and_status=!json && failure.reason is HttpError,
  )
}
