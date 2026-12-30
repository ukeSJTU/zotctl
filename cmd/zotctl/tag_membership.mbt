///|
fn tag_membership_command(add : Bool) -> @clap.Command {
  let (action, description) = if add {
    ("add", "Add an exact tag to selected items without changing other tags")
  } else {
    ("remove", "Remove only the exact direct tag from selected items")
  }
  collection_write_options(@clap.Command::new(action).about(description))
  .arg(
    @clap.Arg::new("name")
    .index(1)
    .value_name("NAME")
    .required(true)
    .help("Literal tag name; use -- before NAME for a leading hyphen"),
  )
  .arg(
    @clap.Arg::new("key")
    .index(2)
    .value_name("KEY")
    .num_args(@clap.ValueRange::at_least(1)),
  )
  .arg(
    @clap.Arg::new("stdin")
    .long("stdin")
    .action(SetTrue)
    .help("Read one structured --refs selection instead of keys; never prompt"),
  )
}

///|
async fn run_tag_membership(options : @clap.ArgMatches, add : Bool) -> Unit {
  let json = options.get_flag("json")
  guard valid_note_args() else {
    return report(json, "INVALID_INPUT", "Options must be valid UTF-8", 2)
  }
  let name = options.get_one("name").unwrap()
  guard @sdk.is_item_tag_name(name) else {
    return report(
      json, "INVALID_INPUT", "Tag name must be nonempty and stable under Zotero trim and NFC normalization",
      2,
    )
  }
  let positional = options.get_many("key").unwrap_or([])
  let use_stdin = options.get_flag("stdin")
  guard positional.is_empty() == use_stdin else {
    return report(
      json, "INVALID_INPUT", "Specify item keys or --stdin, but not both", 2,
    )
  }
  let (input, source) = if use_stdin {
    read_write_refs(json)
  } else {
    (positional, None)
  }
  let keys = input.map(@sdk.ItemKey::parse) catch {
    _ => return report(json, "INVALID_INPUT", "Invalid item key", 2)
  }
  let settings = request_item_settings(options)
  let client = request_client(settings)
  let (library, target) = item_library(settings, client)
  if source is Some(origin) {
    guard origin.library == target else {
      return report(
        json, "LIBRARY_MISMATCH", "Selection belongs to a different library", 2,
      )
    }
    if target == "personal" && !keys.is_empty() && origin.user_id is None {
      return report(
        json, "INVALID_INPUT", "Personal account evidence is missing; regenerate the --refs selection",
        2,
      )
    }
    let info = client.server_info() catch {
      @sdk.ClientError(f) => return report_failure(json, f, library=target)
      e => raise e
    }
    // Empty ref documents never enter SDK preflight, which normally checks
    // that the server ID is safe to include as result metadata.
    guard info.server_id.0
      .iter()
      .all(c => c is ('a'..<='z' | 'A'..<='Z' | '0'..<='9' | '-' | '_' | ':')) else {
      return report(
        json,
        "INVALID_RESPONSE",
        "Invalid Zotero response",
        1,
        status=200,
      )
    }
    guard info.server_id.0 == origin.server_id else {
      return report(
        json, "INSTANCE_CHANGED", "Selection belongs to a different instance", 4,
      )
    }
  }
  let dry = options.get_flag("dry-run")
  let action = if add { "add" } else { "remove" }
  let meta : Map[String, Json] = { "action": action, "kind": "tag_membership" }
  if dry {
    meta["tag"] = Json::string(name)
  }
  if keys.is_empty() {
    meta["schema_version"] = 1
    meta["dry_run"] = Json::boolean(dry)
    meta["library"] = Json::string(target)
    if source is Some(origin) {
      meta["server_id"] = Json::string(origin.server_id)
    }
    return print_item_update_rows([], true, json, Json::object(meta))
  }
  let personal_user_id = source.bind(origin => origin.user_id)
  let tags = library.tags()
  let preview = try {
    if add {
      tags.add_items(name, keys, personal_user_id?)
    } else {
      tags.remove_items(name, keys, personal_user_id?)
    }
  } catch {
    @sdk.ClientError(f) =>
      return report_update_failure(json, f, target, tag_update=true)
    e => raise e
  }
  let batch = use_stdin || keys.length() != 1
  if !dry {
    return submit_bound_item_update(
      client,
      preview.operation(),
      options,
      batch,
      target,
      TagMembershipUpdate,
      extra_meta=meta,
    )
  }
  meta["schema_version"] = 1
  meta["dry_run"] = true
  meta["library"] = Json::string(target)
  meta["server_id"] = Json::string(preview.server_id.0)
  print_item_update_preview_entries(
    preview.entries,
    batch,
    json,
    target,
    Json::object(meta),
    tag_action=action,
  )
}
