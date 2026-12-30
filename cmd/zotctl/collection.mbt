///|
fn collection_scope(command : @clap.Command) -> @clap.Command {
  local_options(command).arg(@clap.Arg::new("library").long("library"))
}

///|
fn collection_bounds(command : @clap.Command) -> @clap.Command {
  command
  .arg(@clap.Arg::new("start").long("start"))
  .arg(@clap.Arg::new("limit").long("limit"))
  .arg(
    @clap.Arg::new("all")
    .long("all")
    .action(SetTrue)
    .conflicts_with("start")
    .conflicts_with("limit"),
  )
}

///|
fn collection_selector_arg() -> @clap.Arg {
  @clap.Arg::new("selector").index(1).value_name("SELECTOR").required(true)
}

///|
fn collection_command() -> @clap.Command {
  @clap.Command::new("collection")
  .about(
    "Browse and write live collections by key, exact name, or full path. Use name:NAME or key:KEY to disambiguate.",
  )
  .subcommand_required(true)
  .subcommand(collection_create_command())
  .subcommand(collection_update_command())
  .subcommand(collection_move_command())
  .subcommand(collection_delete_command())
  .subcommand(collection_membership_command(true))
  .subcommand(collection_membership_command(false))
  .subcommand(
    collection_bounds(
      collection_scope(
        @clap.Command::new("list").about(
          "List collections, roots, or the direct children of a parent",
        ),
      ),
    )
    .arg(
      @clap.Arg::new("top").long("top").action(SetTrue).conflicts_with("parent"),
    )
    .arg(@clap.Arg::new("parent").long("parent").value_name("SELECTOR")),
  )
  .subcommand(
    collection_scope(@clap.Command::new("get").about("Read one collection")).arg(
      collection_selector_arg(),
    ),
  )
  .subcommand(
    collection_scope(
      @clap.Command::new("tree").about("Read the complete collection tree"),
    ),
  )
  .subcommand(
    collection_bounds(
      selection_options(
        @clap.Command::new("items").about(
          "List direct or recursive collection members",
        ),
      ),
    )
    .arg(collection_selector_arg())
    .arg(@clap.Arg::new("top").long("top").action(SetTrue))
    .arg(@clap.Arg::new("recursive").long("recursive").action(SetTrue)),
  )
}

///|
async fn run_collection_list(options : @clap.ArgMatches) -> Unit {
  let json = options.get_flag("json")
  let values = request_item_settings(options)
  let (start, limit) = (
    number(options, "start"),
    page_limit(options, values["limit"].value),
  ) catch {
    _ => return report(json, "INVALID_INPUT", "Invalid page bounds", 2)
  }
  let (library, target) = item_library(values, request_client(values))
  let all = options.get_flag("all")
  let collections = library.collections()
  let page = try {
    if options.get_one("parent") is Some(parent) {
      let selector = cli_collection_selector(parent) catch {
        _ => return report(json, "INVALID_INPUT", "Invalid parent selector", 2)
      }
      collections.children(selector, start?, limit?, all~)
    } else {
      collections.list(start?, limit?, top=options.get_flag("top"), all~)
    }
  } catch {
    e => return report_collection_error(json, e, target)
  }
  print_projected_page(
    page,
    options,
    rows => collection_table(rows, target),
    target,
    row => row.key.0,
    row => row.raw,
  )
}

///|
fn collection_table(
  entries : Array[@sdk.Collection],
  library : String,
) -> String {
  let rows = [["Library", "Key", "Parent", "Version", "Name"]]
  for row in entries {
    rows.push([
      library,
      row.key.0,
      row.parent.map(parent => parent.0).unwrap_or("-"),
      row.version.0.to_string(),
      collection_terminal_text(row.name),
    ])
  }
  @tabular.Table::from_rows(rows).to_string() + "\n"
}

///|
fn cli_collection_selector(value : String) -> @sdk.CollectionSelector raise {
  if value.strip_prefix("name:") is Some(name) {
    guard !name.is_empty() else { fail("empty literal collection name") }
    return Name(name.to_owned())
  }
  if value.strip_prefix("key:") is Some(key) {
    return Key(@sdk.CollectionKey::parse(key.to_owned()))
  }
  if (Some(@sdk.CollectionKey::parse(value)) catch { _ => None }) is Some(key) {
    return Key(key)
  }
  if value.contains("/") {
    let parts = value.split("/").map(part => part.to_owned()).to_array()
    guard parts.iter().all(part => !part.is_empty()) else {
      fail("empty collection path segment")
    }
    return Path(parts)
  }
  guard !value.is_empty() else { fail("empty collection name") }
  Name(value)
}

///|
async fn run_collection_get(options : @clap.ArgMatches) -> Unit {
  let json = options.get_flag("json")
  let selector = cli_collection_selector(options.get_one("selector").unwrap()) catch {
    _ => return report(json, "INVALID_INPUT", "Invalid collection selector", 2)
  }
  let values = request_item_settings(options)
  let (library, target) = item_library(values, request_client(values))
  let collection = library.collections().resolve(selector) catch {
      e => return report_collection_error(json, e, target)
    }
  if json {
    let doc : Json = {
      "data": collection.raw,
      "meta": {
        "schema_version": 1,
        "library": target,
        "server_id": collection.server_id.0,
      },
    }
    @stdio.stdout.text.write(doc.stringify() + "\n")
  } else {
    let parent = collection.parent.map(key => key.0).unwrap_or("-")
    let name = collection_terminal_text(collection.name)
    @stdio.stdout.text.write(
      "Library: \{target}\nKey: \{collection.key.0}\nParent: \{parent}\nVersion: \{collection.version.0}\nName: \{name}\n",
    )
  }
}

///|
async fn[T] report_collection_error(
  json : Bool,
  error : Error,
  library : String,
) -> T {
  match error {
    @sdk.AmbiguousCollections(nodes) => {
      let candidates : Json = Json::array(
        nodes.map(node => { "key": node.collection.key.0, "path": node.path }),
      )
      let message = if json {
        "Collection selector is ambiguous"
      } else {
        "Collection selector is ambiguous: " +
        terminal_json(candidates, escape_bidi=true)
      }
      report(json, "AMBIGUOUS_COLLECTION", message, 2, details={
        "candidates": candidates,
      })
    }
    @sdk.ClientError(f) if f.reason is NotFound =>
      report(
        json,
        "COLLECTION_NOT_FOUND",
        "Collection not found",
        1,
        status?=f.http_status,
      )
    @sdk.ClientError(f) => report_failure(json, f, library~)
    e => raise e
  }
}

///|
async fn run_collection_tree(options : @clap.ArgMatches) -> Unit {
  let json = options.get_flag("json")
  let values = request_item_settings(options)
  let (library, target) = item_library(values, request_client(values))
  let tree = library.collections().tree() catch {
      e => return report_collection_error(json, e, target)
    }
  if json {
    let data : Array[Json] = tree.entries.map(node => {
      "key": node.collection.key.0,
      "depth": node.depth,
      "path": node.path,
      "collection": node.collection.raw,
    })
    let version = tree.version.0
    let out : Json = {
      "data": data,
      "meta": {
        "schema_version": 1,
        "library": target,
        "server_id": tree.server_id.0,
        "total": data.length(),
        "library_version": Json::number(
          version.to_double(),
          repr=version.to_string(),
        ),
      },
    }
    @stdio.stdout.text.write(out.stringify() + "\n")
  } else {
    let rows = [["Library", "Depth", "Key", "Path"]]
    for node in tree.entries {
      rows.push([
        target,
        node.depth.to_string(),
        node.collection.key.0,
        collection_terminal_text(node.path.join("/")),
      ])
    }
    @stdio.stdout.text.write(@tabular.Table::from_rows(rows).to_string() + "\n")
  }
}

///|
async fn run_collection_items(options : @clap.ArgMatches) -> Unit {
  let json = options.get_flag("json")
  let selector = cli_collection_selector(options.get_one("selector").unwrap()) catch {
    _ => return report(json, "INVALID_INPUT", "Invalid collection selector", 2)
  }
  let values = request_item_settings(options)
  let (start, limit) = (
    number(options, "start"),
    page_limit(options, values["limit"].value),
  ) catch {
    _ => return report(json, "INVALID_INPUT", "Invalid page bounds", 2)
  }
  let (library, target) = item_library(values, request_client(values))
  let page = library
    .collections()
    .items(
      selector,
      start?,
      limit?,
      all=options.get_flag("all"),
      top=options.get_flag("top"),
      recursive=options.get_flag("recursive"),
    ) catch {
      e => return report_collection_error(json, e, target)
    }
  print_page(
    page,
    options,
    rows => list_table(rows, target, format=collection_terminal_text),
    library=target,
  )
}

///|
fn collection_terminal_text(value : String) -> String {
  let text = StringBuilder()
  for c in cell(value) {
    if !(c
      is ('\u061c'
      | '\u200e'
      | '\u200f'
      | '\u202a'..<='\u202e'
      | '\u2066'..<='\u2069')) {
      text.write_char(c)
    }
  }
  text.to_string()
}
