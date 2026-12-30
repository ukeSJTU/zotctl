///|
const COLLECTION_CASCADE_WARNING = "Permanent deletion may erase hidden trashed descendants and their memberships; the visible impact is incomplete. The final read and write are not atomic. Memberships are removed; items are not deleted."

///|
fn collection_delete_command() -> @clap.Command {
  collection_write_options(
    @clap.Command::new("delete").about(
      "Permanently delete up to 50 selected collections. " +
      COLLECTION_CASCADE_WARNING,
    ),
  )
  .arg(collection_selector_arg().num_args(@clap.ValueRange::at_least(1)))
  .arg(
    @clap.Arg::new("accept-cascade")
    .long("accept-cascade")
    .action(SetTrue)
    .help(
      "Accept permanent deletion and invisible cascade risk; required unless --dry-run",
    ),
  )
}

///|
async fn run_collection_delete(options : @clap.ArgMatches) -> Unit {
  let json = options.get_flag("json")
  let dry = options.get_flag("dry-run")
  guard dry || options.get_flag("accept-cascade") else {
    return report(
      json, "INVALID_INPUT", "Permanent deletion requires --accept-cascade; use --dry-run to preview",
      2,
    )
  }
  let input = options.get_many("selector").unwrap_or([])
  guard valid_note_args() && input.length() >= 1 && input.length() <= 50 else {
    return report(
      json, "INVALID_INPUT", "Provide 1–50 valid collection selectors; preview smaller batches separately",
      2,
    )
  }
  let selectors = input.map(cli_collection_selector) catch {
    _ => return report(json, "INVALID_INPUT", "Invalid collection selector", 2)
  }
  let values = request_item_settings(options)
  let client = request_client(values)
  let (library, target) = item_library(values, client)
  let collections = library.collections()
  let plan = try {
    if selectors.length() == 1 {
      collections.delete(selectors[0])
    } else {
      collections.delete_many(selectors)
    }
  } catch {
    e => return report_collection_error(json, e, target)
  }
  if dry {
    return print_collection_delete_preview(plan, target, input, json)
  }
  guard plan.personal_user_id != Some(0L) else {
    return report(
      json, "INVALID_INPUT", "Anonymous personal libraries are preview-only for permanent deletion",
      2,
    )
  }
  let result = plan
    .operation()
    .submit(accept=AcceptPermanentCascade, authorize=() => {
      let (grant, _) = note_authorization(client, options)
      grant
    }) catch {
      e => return report_collection_error(json, e, target)
    }
  match result.outcome {
    CollectionDeleteRejected(f) if f.reason is NotFound =>
      return report(
        json,
        "COLLECTION_NOT_FOUND",
        "Collection not found",
        1,
        status?=f.http_status,
      )
    CollectionDeleteRejected(f) =>
      return report_failure(json, f, library=target)
    Unknown(f) =>
      return report_collection_delete_unknown(plan, result, f, target, json)
    CollectionDeleted | CollectionBatchCompleted => ()
  }
  let key = plan.roots[0].0
  if json {
    let meta = collection_delete_meta(
      plan,
      target,
      false,
      result.library_version.map(v => v.0),
    )
    let data : Json = if plan.batch {
      meta["request_completed"] = Json::boolean(true)
      Json::array([])
    } else {
      { "status": "deleted", "key": key }
    }
    let result : Json = { "data": data, "meta": Json::object(meta) }
    @stdio.stdout.text.write(result.stringify() + "\n")
  } else {
    let message = if plan.batch {
      "Collection DELETE request completed; no individual deletions are confirmed."
    } else {
      "Collection \{key} permanently deleted."
    }
    @stdio.stdout.text.write(message + "\n" + COLLECTION_CASCADE_WARNING + "\n")
  }
}

///|
fn collection_delete_meta(
  plan : @sdk.CollectionDeletePreview,
  library : String,
  dry : Bool,
  version : Int64?,
) -> Map[String, Json] {
  {
    "schema_version": 1,
    "library": library,
    "personal_user_id": cli_collection_version(plan.personal_user_id),
    "server_id": plan.server_id.0,
    "library_version": cli_collection_version(version),
    "dry_run": dry,
    "batch": plan.batch,
    "incomplete": plan.incomplete,
    "preview_only": plan.personal_user_id == Some(0L),
    "warning": COLLECTION_CASCADE_WARNING,
  }
}

///|
fn collection_delete_entry_json(
  index : Int32,
  row : @sdk.CollectionDeleteEntry,
) -> Map[String, Json] {
  {
    "index": Json::number(index.to_double()),
    "key": row.key.0,
    "before_version": cli_collection_version(Some(row.version.0)),
    "root": row.root.0,
    "duplicate_of": row.duplicate_of
    .map(i => Json::number(i.to_double()))
    .unwrap_or(Json::null()),
    "independently_targeted": row.key.0 == row.root.0 &&
    row.duplicate_of is None,
  }
}

///|
async fn print_collection_delete_preview(
  plan : @sdk.CollectionDeletePreview,
  library : String,
  input : Array[String],
  json : Bool,
) -> Unit {
  if json {
    let entries = []
    for index in 0..<plan.entries.length() {
      let entry = collection_delete_entry_json(index, plan.entries[index])
      entry["selector"] = Json::string(input[index])
      entries.push(Json::object(entry))
    }
    let details : Map[String, Json] = {
      "action": "delete",
      "roots": plan.roots.iter().map(key => key.0).to_array(),
      "impact": plan.impact
      .iter()
      .map(row => {
        (
          {
            "key": row.key.0,
            "path": row.path.iter().to_array(),
            "member_keys": row.member_keys.iter().map(key => key.0).to_array(),
          } : Json)
      })
      .to_array(),
    }
    let meta = collection_delete_meta(
      plan,
      library,
      true,
      Some(plan.library_version.0),
    )
    let data = if plan.batch {
      for key, value in details {
        meta[key] = value
      }
      Json::array(entries)
    } else {
      details["entries"] = Json::array(entries)
      Json::object(details)
    }
    let payload : Json = { "data": data, "meta": Json::object(meta) }
    @stdio.stdout.text.write(payload.stringify() + "\n")
  } else {
    let id = collection_terminal_text(plan.server_id.0)
    let account = if plan.personal_user_id is Some(user) {
      " (user \{user})"
    } else {
      ""
    }
    let buffer = StringBuilder()
    buffer.write_string(
      "Permanent collection deletion preview: \{library}\{account} on \{id} (library version \{plan.library_version.0})\n",
    )
    buffer.write_string(COLLECTION_CASCADE_WARNING + "\n")
    if plan.personal_user_id == Some(0L) {
      buffer.write_string("Anonymous personal library: preview only.\n")
    }
    for i in 0..<plan.entries.length() {
      let entry = plan.entries[i]
      let selector = collection_terminal_text(input[i])
      let duplicate = entry.duplicate_of
        .map(first => "; duplicate of input \{first}")
        .unwrap_or("")
      let covered = if entry.key.0 == entry.root.0 {
        ""
      } else {
        "; covered by \{entry.root.0}"
      }
      buffer.write_string(
        "Input \{i}: \{selector} → \{entry.key.0}\{duplicate}\{covered}\n",
      )
    }
    buffer.write_string(
      "Visible collections and affected direct memberships:\n",
    )
    for row in plan.impact {
      let path = terminal_json(
        Json::array(row.path.iter().map(Json::string).to_array()),
        escape_bidi=true,
      )
      let keys = row.member_keys.iter().map(key => key.0).join(", ")
      let members = if keys.is_empty() { "(none)" } else { keys }
      buffer.write_string("  \{row.key.0} \{path}: \{members}\n")
    }
    @stdio.stdout.text.write(buffer.to_string())
  }
}

///|
fn collection_delete_check_json(check : @sdk.CollectionDeleteCheck) -> Json {
  match check {
    CollectionAbsent => { "state": "absent" }
    CollectionPresent(version) =>
      { "state": "present", "version": cli_collection_version(Some(version.0)) }
    NotVerified => { "state": "not_verified" }
  }
}

///|
async fn report_collection_delete_unknown(
  plan : @sdk.CollectionDeletePreview,
  result : @sdk.CollectionDeleteReport,
  failure : @sdk.Failure,
  library : String,
  json : Bool,
) -> Unit {
  let details : Map[String, Json] = {
    "library": library,
    "personal_user_id": cli_collection_version(plan.personal_user_id),
    "server_id": plan.server_id.0,
    "before_library_version": cli_collection_version(
      Some(plan.library_version.0),
    ),
    "incomplete": plan.incomplete,
    "warning": COLLECTION_CASCADE_WARNING,
  }
  if plan.batch {
    let entries = result.unknown_entries
      .iter()
      .map(row => {
        let entry = collection_delete_entry_json(row.index, row.before)
        entry["status"] = "unknown"
        entry["check"] = collection_delete_check_json(row.check)
        entry["error"] = { "code": "WRITE_UNKNOWN" }
        Json::object(entry)
      })
      .to_array()
    let payload : Json = {
      "data": entries,
      "meta": Json::object(
        collection_delete_meta(
          plan,
          library,
          false,
          Some(plan.library_version.0),
        ),
      ),
    }
    if json {
      @stdio.stdout.text.write(payload.stringify() + "\n")
    } else {
      @stdio.stdout.text.write(
        terminal_json(Json::array(entries), escape_bidi=true) + "\n",
      )
    }
    let count = result.unknown_entries.length()
    let verified = result.unknown_entries
      .iter()
      .filter(row => !(row.check is NotVerified))
      .count()
    details["inputs"] = Json::number(count.to_double())
    details["inputs_observed"] = Json::number(verified.to_double())
  } else {
    let row = result.unknown_entries[0]
    details["key"] = Json::string(row.before.key.0)
    details["before_version"] = cli_collection_version(
      Some(row.before.version.0),
    )
    details["check"] = collection_delete_check_json(row.check)
  }
  let message = "Collection deletion unknown; current observations do not establish what this request did; do not retry blindly"
  report(
    json,
    "WRITE_UNKNOWN",
    if json {
      message
    } else {
      message + ": " + terminal_json(Json::object(details), escape_bidi=true)
    },
    5,
    status?=failure.http_status,
    delay?=failure.retry_after_seconds,
    details~,
  )
}
