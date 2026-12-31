///|
const TRASH_DELETE_WARNING = "Permanent and irreversible; the visible impact is incomplete. Zotero can erase child notes, attachments, annotations and embedded images not individually trashed, storage directories and caches, reading settings and collection memberships. Zotero can also remove incoming relations and save those source items; deleting a group file attachment may clear synced personal reading settings. Zotctl does not itself access attachment files, remote paths or settings. No rollback or successful disk removal is guaranteed. The final read and DELETE are not atomic: a single request checks only its object's version; a batch checks the library only at the start and can partially apply. A concurrently restored item or a newly added descendant can still be erased. Never retry WRITE_UNKNOWN blindly."

///|
fn trash_delete_command() -> @clap.Command {
  local_options(
    @clap.Command::new("delete").about(
      "Permanently delete 1–50 explicitly selected, directly trashed items. " +
      TRASH_DELETE_WARNING,
    ),
  )
  .arg(
    @clap.Arg::new("key")
    .index(1)
    .value_name("KEY")
    .num_args(@clap.ValueRange::at_least(1)),
  )
  .arg(@clap.Arg::new("library").long("library").value_name("TARGET"))
  .arg(
    @clap.Arg::new("dry-run")
    .long("dry-run")
    .action(SetTrue)
    .help("Preview visible impact without authorization"),
  )
  .arg(
    @clap.Arg::new("accept-cascade")
    .long("accept-cascade")
    .action(SetTrue)
    .help(
      "Accept permanent cascade and non-atomic risk; required unless --dry-run",
    ),
  )
}

///|
async fn run_trash_delete(options : @clap.ArgMatches) -> Unit {
  let json = options.get_flag("json")
  let dry = options.get_flag("dry-run")
  guard dry || options.get_flag("accept-cascade") else {
    return report(
      json, "INVALID_INPUT", "Permanent deletion requires --accept-cascade; use --dry-run to preview",
      2,
    )
  }
  let input = options.get_many("key").unwrap_or([])
  guard valid_note_args() && input.length() >= 1 && input.length() <= 50 else {
    return report(json, "INVALID_INPUT", "Provide 1–50 explicit item keys", 2)
  }
  let keys = input.map(@sdk.ItemKey::parse) catch {
    _ => return report(json, "INVALID_INPUT", "Invalid item key", 2)
  }
  let values = request_item_settings(options)
  let client = request_client(values)
  let (items, library) = item_target(values, client~)
  let plan = try {
    if keys.length() == 1 {
      items.delete(keys[0])
    } else {
      items.delete_many(keys)
    }
  } catch {
    @sdk.ClientError(f) => {
      if dry {
        return report_failure(json, f, library~)
      }
      return report_trash_delete_failure(json, f, library)
    }
    e => raise e
  }
  if dry {
    return print_trash_delete_preview(plan, library, json)
  }
  guard plan.personal_user_id != Some(0L) else {
    return report_trash_delete_execution_error(
      json, "INVALID_INPUT", "Anonymous personal libraries are preview-only for permanent deletion",
      2, library,
    )
  }
  let result = plan
    .operation()
    .submit(accept=AcceptPermanentCascade, authorize=() => {
      guard write_authorization(client, options) is Some((grant, _)) else {
        return report_trash_delete_execution_error(
          json, "AUTH_REQUIRED", "Write authorization required", 3, library,
        )
      }
      grant
    }) catch {
      @sdk.ClientError(f) =>
        return report_trash_delete_failure(json, f, library)
      e => raise e
    }
  match result.outcome {
    ItemDeleteRejected(f) => report_trash_delete_failure(json, f, library)
    Unknown(f) => report_trash_delete_unknown(plan, result, f, library, json)
    ItemDeleted | ItemBatchCompleted =>
      print_trash_delete_receipt(plan, result, library, json)
  }
}

///|
async fn[T] report_trash_delete_failure(
  json : Bool,
  failure : @sdk.Failure,
  library : String,
) -> T {
  let (code, message, exit) = failure_label(failure)
  let key = if failure.reason is NotFound { failure.item_key } else { None }
  report_trash_delete_execution_error(
    json,
    code,
    message,
    exit,
    library,
    status?=failure.http_status,
    delay?=failure.retry_after_seconds,
    key?,
  )
}

///|
async fn[T] report_trash_delete_execution_error(
  json : Bool,
  code : String,
  message : String,
  exit : Int32,
  library : String,
  status? : Int32,
  delay? : BigInt,
  key? : @sdk.ItemKey,
) -> T {
  let details : Map[String, Json] = {
    "library": library,
    "warning": TRASH_DELETE_WARNING,
  }
  if key is Some(key) {
    details["key"] = Json::string(key.0)
  }
  report(
    json,
    code,
    if json {
      message
    } else {
      message + "\n" + TRASH_DELETE_WARNING
    },
    exit,
    status?,
    delay?,
    details~,
  )
}

///|
fn trash_delete_check_json(check : @sdk.TrashDeleteCheck) -> Json {
  match check {
    ItemAbsent => { "state": "absent" }
    ItemPresent(version) =>
      { "state": "present", "version": cli_collection_version(Some(version.0)) }
    ItemNotVerified => { "state": "not_verified" }
  }
}

///|
async fn report_trash_delete_unknown(
  plan : @sdk.TrashDeletePreview,
  result : @sdk.TrashDeleteReport,
  failure : @sdk.Failure,
  library : String,
  json : Bool,
) -> Unit {
  let details = trash_delete_meta(
    plan,
    library,
    false,
    Some(result.before_library_version.0),
  )
  if result.batch {
    let rows = result.unknown_entries
      .iter()
      .map(row => {
        let data = trash_delete_entry_json(row.before)
        data["status"] = "unknown"
        data["check"] = trash_delete_check_json(row.check)
        Json::object(data)
      })
      .to_array()
    let payload : Json = { "data": rows, "meta": Json::object(details) }
    if json {
      @stdio.stdout.text.write(payload.stringify() + "\n")
    } else {
      let table = [
        [
          "Input", "Key", "Original version", "Root", "Dispatch", "Status", "Readback",
        ],
      ]
      for row in result.unknown_entries {
        let entry = row.before
        let reasons = []
        if entry.duplicate_of is Some(index) {
          reasons.push("duplicate of input \{index}")
        }
        if entry.root.0 != entry.key.0 {
          reasons.push("covered by ancestor")
        }
        let dispatch = if reasons.is_empty() {
          "independent target"
        } else {
          reasons.join("; ")
        }
        let check = trash_delete_check_json(row.check).stringify()
        table.push(
          [
            entry.index.to_string(),
            entry.key.0,
            entry.version.0.to_string(),
            entry.root.0,
            dispatch,
            "unknown",
            check,
          ].map(cell),
        )
      }
      @stdio.stdout.text.write(
        @tabular.Table::from_rows(table).to_string() +
        "\n" +
        TRASH_DELETE_WARNING +
        "\n",
      )
    }
  } else {
    let row = result.unknown_entries[0]
    for key, value in trash_delete_entry_json(row.before) {
      details[key] = value
    }
    details["check"] = trash_delete_check_json(row.check)
  }
  let message = "Item deletion unknown; current observations do not establish what the request did. Do not retry blindly."
  report(
    json,
    "WRITE_UNKNOWN",
    if json {
      message
    } else {
      let check = if result.batch {
        ""
      } else {
        "\n" + terminal_json(Json::object(details), escape_bidi=true)
      }
      "WRITE_UNKNOWN: " + message + "\n" + TRASH_DELETE_WARNING + check
    },
    5,
    status?=failure.http_status,
    delay?=failure.retry_after_seconds,
    details~,
  )
}

///|
async fn print_trash_delete_receipt(
  plan : @sdk.TrashDeletePreview,
  result : @sdk.TrashDeleteReport,
  library : String,
  json : Bool,
) -> Unit {
  if json {
    let meta = trash_delete_meta(
      plan,
      library,
      false,
      result.library_version.map(v => v.0),
    )
    meta["entries"] = Json::array(
      result.entries
      .iter()
      .map(row => Json::object(trash_delete_entry_json(row)))
      .to_array(),
    )
    let data : Json = if result.batch {
      meta["request_completed"] = Json::boolean(true)
      Json::array([])
    } else {
      { "status": "deleted", "key": plan.roots[0].0 }
    }
    let payload : Json = { "data": data, "meta": Json::object(meta) }
    @stdio.stdout.text.write(payload.stringify() + "\n")
  } else {
    let message = if result.batch {
      "Item DELETE request completed; no individual deletions are confirmed."
    } else {
      "Item \{plan.roots[0].0} permanently deleted."
    }
    let text = StringBuilder()
    text.write_string(message + "\n" + TRASH_DELETE_WARNING + "\n")
    for row in result.entries {
      let duplicate = row.duplicate_of
        .map(index => "; duplicate of input \{index}")
        .unwrap_or("")
      let covered = if row.key.0 == row.root.0 {
        ""
      } else {
        "; covered by \{row.root.0}"
      }
      text.write_string(
        "Input \{row.index}: \{row.key.0}\{duplicate}\{covered}\n",
      )
    }
    @stdio.stdout.text.write(text.to_string())
  }
}

///|
fn trash_delete_meta(
  plan : @sdk.TrashDeletePreview,
  library : String,
  dry : Bool,
  version : Int64?,
) -> Map[String, Json] {
  {
    "schema_version": 1,
    "action": "delete",
    "library": library,
    "personal_user_id": cli_collection_version(plan.personal_user_id),
    "server_id": plan.server_id.0,
    "library_version": cli_collection_version(version),
    "dry_run": dry,
    "batch": plan.batch,
    "incomplete": true,
    "preview_only": plan.personal_user_id == Some(0L),
    "warning": TRASH_DELETE_WARNING,
  }
}

///|
fn trash_delete_entry_json(row : @sdk.TrashDeleteEntry) -> Map[String, Json] {
  {
    "index": row.index,
    "key": row.key.0,
    "before_version": cli_collection_version(Some(row.version.0)),
    "root": row.root.0,
    "duplicate_of": row.duplicate_of
    .map(index => Json::number(index.to_double()))
    .unwrap_or(Json::null()),
    "covered_by_ancestor": row.root.0 != row.key.0,
    "independently_targeted": row.root.0 == row.key.0 &&
    row.duplicate_of is None,
  }
}

///|
async fn print_trash_delete_preview(
  plan : @sdk.TrashDeletePreview,
  library : String,
  json : Bool,
) -> Unit {
  if json {
    let details : Map[String, Json] = {
      "roots": plan.roots.iter().map(key => key.0).to_array(),
      "impact": plan.impact
      .iter()
      .map(row => {
        (
          {
            "key": row.key.0,
            "root": row.root.0,
            "item_type": row.item_type,
            "directly_deleted": row.directly_deleted,
          } : Json)
      })
      .to_array(),
    }
    let entries = plan.entries
      .iter()
      .map(row => Json::object(trash_delete_entry_json(row)))
      .to_array()
    let meta = trash_delete_meta(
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
    let summary = StringBuilder()
    summary.write_string(
      "Permanent item deletion preview: \{library} on \{plan.server_id.0} (library version \{plan.library_version.0})\n",
    )
    summary.write_string(TRASH_DELETE_WARNING + "\n")
    if plan.personal_user_id == Some(0L) {
      summary.write_string("Anonymous personal library: preview only.\n")
    }
    for row in plan.entries {
      let duplicate = row.duplicate_of
        .map(index => "; duplicate of input \{index}")
        .unwrap_or("")
      let covered = if row.key.0 == row.root.0 {
        ""
      } else {
        "; covered by \{row.root.0}"
      }
      summary.write_string(
        "Input \{row.index}: \{row.key.0}\{duplicate}\{covered}\n",
      )
    }
    let rows = [["Key", "Type", "Directly trashed", "Root"]]
    for row in plan.impact {
      rows.push(
        [row.key.0, row.item_type, row.directly_deleted.to_string(), row.root.0].map(
          cell,
        ),
      )
    }
    @stdio.stdout.text.write(
      summary.to_string() + @tabular.Table::from_rows(rows).to_string() + "\n",
    )
  }
}
