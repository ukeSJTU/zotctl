///|
fn collection_write_options(command : @clap.Command) -> @clap.Command {
  collection_scope(command).arg(
    @clap.Arg::new("dry-run").long("dry-run").action(SetTrue),
  )
}

///|
fn collection_parent_arg() -> @clap.Arg {
  @clap.Arg::new("parent").long("parent").value_name("SELECTOR")
}

///|
fn collection_create_command() -> @clap.Command {
  collection_write_options(
    @clap.Command::new("create").about(
      "Create a root or child collection. Duplicate names are allowed; use the returned key.",
    ),
  )
  .arg(@clap.Arg::new("name").index(1).value_name("NAME").required(true))
  .arg(collection_parent_arg())
}

///|
async fn run_collection_create(options : @clap.ArgMatches) -> Unit {
  let json = options.get_flag("json")
  let parent = match options.get_one("parent") {
    Some(value) =>
      Some(cli_collection_selector(value)) catch {
        _ => return report(json, "INVALID_INPUT", "Invalid parent selector", 2)
      }
    None => None
  }
  let values = request_item_settings(options)
  let client = request_client(values)
  let (library, target) = item_library(values, client)
  let plan = library
    .collections()
    .preview_create(options.get_one("name").unwrap(), parent?) catch {
      e => return report_collection_error(json, e, target)
    }
  finish_collection_write(options, client, plan, target)
}

///|
async fn finish_collection_write(
  options : @clap.ArgMatches,
  client : @sdk.Client,
  plan : @sdk.CollectionWritePreview,
  library : String,
) -> Unit {
  let json = options.get_flag("json")
  let dry = options.get_flag("dry-run")
  let row = plan.entries[0]
  let changed = plan.needs_write()
  let mut version = None
  let mut key = row.key
  let mut library_version = None
  if !dry {
    let op = plan.operation()
    let grant = if changed {
      let (grant, _) = note_authorization(client, options)
      Some(grant)
    } else {
      None
    }
    let receipt = op.submit(grant?) catch {
      e => return report_collection_error(json, e, library)
    }
    let outcome = receipt.entries[0]
    library_version = receipt.library_version.map(v => v.0)
    match outcome.outcome {
      CollectionSaved(saved, object_version) => {
        key = Some(saved)
        version = object_version.map(v => v.0)
      }
      NoCollectionChange =>
        version = row.before.map(original => original.version.0)
      CollectionRejected(f) if f.reason is NotFound =>
        return report(
          json,
          "COLLECTION_NOT_FOUND",
          "Collection not found",
          1,
          status?=f.http_status,
        )
      CollectionRejected(f) => return report_failure(json, f, library~)
      CollectionConflict(f) | Unknown(f) => {
        let details : Map[String, Json] = {
          "library": library,
          "server_id": plan.server_id.0,
          "key": key.map(k => Json::string(k.0)).unwrap_or(Json::null()),
          "check": collection_write_check_json(outcome.check),
        }
        let (code, text, exit) = if f.reason is InstanceChanged {
          (
            "INSTANCE_CHANGED", "Zotero instance changed; verify the collection before trying again",
            4,
          )
        } else if outcome.outcome is CollectionConflict(_) {
          (
            "VERSION_CONFLICT", "Collection changed; review the current state", 4,
          )
        } else {
          ("WRITE_UNKNOWN", "Collection write unknown; do not retry blindly", 5)
        }
        let text = if json {
          text
        } else {
          text + ": " + terminal_json(Json::object(details), escape_bidi=true)
        }
        return report(
          json,
          code,
          text,
          exit,
          status?=f.http_status,
          delay?=f.retry_after_seconds,
          details~,
        )
      }
    }
  }
  if json {
    let payload : Json = {
      "data": {
        "before": match row.before {
          Some(original) =>
            {
              "key": original.key.0,
              "name": original.name,
              "parent": cli_collection_parent(original.parent),
              "version": cli_collection_version(Some(original.version.0)),
            }
          None => Json::null()
        },
        "after": {
          "name": row.name,
          "parent": cli_collection_parent(row.parent),
        },
        "changed": changed,
        "key": key.map(k => Json::string(k.0)).unwrap_or(Json::null()),
        "version": cli_collection_version(version),
      },
      "meta": {
        "schema_version": 1,
        "library": library,
        "server_id": plan.server_id.0,
        "dry_run": dry,
        "library_version": cli_collection_version(library_version),
      },
    }
    @stdio.stdout.text.write(payload.stringify() + "\n")
  } else {
    let message = if dry {
      "Collection preview"
    } else if changed {
      "Collection saved"
    } else {
      "No collection change"
    }
    let key = key.map(k => k.0).unwrap_or("(assigned on creation)")
    let original = match row.before {
      Some(before) =>
        "Before: \{collection_terminal_text(before.name)} (parent \{before.parent.map(k => k.0).unwrap_or("root")}, version \{before.version.0})\n"
      None => ""
    }
    let next_parent = row.parent.map(k => k.0).unwrap_or("root")
    let versions = version.map(v => "Version: \{v}\n").unwrap_or("") +
      library_version.map(v => "Library version: \{v}\n").unwrap_or("")
    let hint = if !dry && row.before is None {
      "Use the key to select this collection; names may be duplicated.\n"
    } else {
      ""
    }
    @stdio.stdout.text.write(
      "\{message}\nLibrary: \{library}\nKey: \{key}\n\{original}After: \{collection_terminal_text(row.name)} (parent \{next_parent})\n\{versions}\{hint}",
    )
  }
}

///|
fn cli_collection_parent(parent : @sdk.CollectionKey?) -> Json {
  parent.map(key => Json::string(key.0)).unwrap_or(Json::boolean(false))
}

///|
fn cli_collection_version(version : Int64?) -> Json {
  version
  .map(v => Json::number(v.to_double(), repr=v.to_string()))
  .unwrap_or(Json::null())
}

///|
fn collection_write_check_json(check : @sdk.CollectionWriteCheck) -> Json {
  match check {
    NoCollectionCheck => Json::null()
    CollectionKeyAbsent => { "missing": true }
    CollectionCandidates(keys, complete) =>
      {
        "candidates": keys.iter().map(key => key.0).to_array(),
        "checked_complete": complete,
      }
    CurrentCollection(row) =>
      {
        "key": row.key.0,
        "name": row.name,
        "parent": cli_collection_parent(row.parent),
        "version": cli_collection_version(Some(row.version.0)),
        "matches": row.matches,
      }
  }
}

///|
fn collection_update_command() -> @clap.Command {
  collection_write_options(
    @clap.Command::new("update").about("Strictly rename an existing collection"),
  )
  .arg(collection_selector_arg())
  .arg(@clap.Arg::new("name").long("name").value_name("NAME").required(true))
}

///|
fn collection_move_command() -> @clap.Command {
  collection_write_options(
    @clap.Command::new("move").about(
      "Strictly move a collection; specify --parent SELECTOR or --root",
    ),
  )
  .arg(collection_selector_arg())
  .arg(collection_parent_arg().conflicts_with("root"))
  .arg(@clap.Arg::new("root").long("root").action(SetTrue))
}

///|
async fn run_collection_update(
  options : @clap.ArgMatches,
  moving~ : Bool,
) -> Unit {
  let json = options.get_flag("json")
  let selector = cli_collection_selector(options.get_one("selector").unwrap()) catch {
    _ => return report(json, "INVALID_INPUT", "Invalid collection selector", 2)
  }
  let values = request_item_settings(options)
  let client = request_client(values)
  let (library, target) = item_library(values, client)
  let parent : @sdk.CollectionParentChange = if moving {
    match (options.get_one("parent"), options.get_flag("root")) {
      (Some(value), false) =>
        SetParent(cli_collection_selector(value)) catch {
          _ =>
            return report(json, "INVALID_INPUT", "Invalid parent selector", 2)
        }
      (None, true) => RootParent
      _ =>
        return report(
          json, "INVALID_INPUT", "Choose exactly one of --parent or --root", 2,
        )
    }
  } else {
    KeepParent
  }
  let plan = library
    .collections()
    .preview_update(
      selector,
      name?=if moving { None } else { options.get_one("name") },
      parent~,
    ) catch {
      e => return report_collection_error(json, e, target)
    }
  finish_collection_write(options, client, plan, target)
}
