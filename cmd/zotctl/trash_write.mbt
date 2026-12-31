///|
const TRASH_WRITE_LIMITS = "Only direct flags change: inherited-only children cannot be directly restored; directly trashed children stay marked even if a parent is restored. Parent changes can affect children not selected. Zotero may inspect files or migrate paths even during reads. Ordinary attachments include linked URLs, stored files, and personal linked files; Zotero may rebuild storage paths or convert linked paths. Restore may clean merge-tracking relations on other items. Native group writes may update audit metadata, and group attachment saves may update or clear lastRead settings. Effects are not exhaustive; checks and batches are not atomic. Never retry WRITE_UNKNOWN blindly."

///|
fn trash_write_command(restore : Bool, targets : String) -> @clap.Command {
  let name = if restore { "restore" } else { "trash" }
  let action = if restore {
    "Clear the direct trash flag of"
  } else {
    "Set the direct trash flag of"
  }
  local_options(
    @clap.Command::new(name).about(
      "\{action} selected \{targets}. Use --dry-run to preview without authorization. " +
      TRASH_WRITE_LIMITS,
    ),
  )
  .arg(
    @clap.Arg::new("key")
    .index(1)
    .value_name("KEY")
    .num_args(@clap.ValueRange::at_least(1)),
  )
  .arg(
    @clap.Arg::new("stdin")
    .long("stdin")
    .action(SetTrue)
    .help("Read one structured --refs selection instead of keys; never prompt"),
  )
  .arg(@clap.Arg::new("library").long("library").value_name("TARGET"))
  .arg(@clap.Arg::new("dry-run").long("dry-run").action(SetTrue))
}

///|
async fn run_trash_write(
  options : @clap.ArgMatches,
  restore : Bool,
  expected_type : String?,
) -> Unit {
  let json = options.get_flag("json")
  guard valid_note_args() else {
    return report(json, "INVALID_INPUT", "Options must be valid UTF-8", 2)
  }
  let keys = options.get_many("key").unwrap_or([])
  let stdin = options.get_flag("stdin")
  guard keys.is_empty() == stdin else {
    return report(
      json, "INVALID_INPUT", "Specify item keys or --stdin, but not both", 2,
    )
  }
  let (keys, source) = if stdin { read_write_refs(json) } else { (keys, None) }
  let keys = keys.map(@sdk.ItemKey::parse) catch {
    _ => return report(json, "INVALID_INPUT", "Invalid item key", 2)
  }
  let settings = request_item_settings(options)
  let client = request_client(settings)
  let (items, library) = item_target(settings, client~)
  if source is Some(origin) {
    guard origin.library == library else {
      return report(
        json, "LIBRARY_MISMATCH", "Selection belongs to a different library", 2,
      )
    }
    guard library != "personal" || keys.is_empty() || origin.user_id is Some(_) else {
      return report(
        json, "INVALID_INPUT", "Personal account evidence is missing; regenerate the --refs selection",
        2,
      )
    }
    let info = client.server_info() catch {
      @sdk.ClientError(f) => return report_failure(json, f, library~)
      e => raise e
    }
    // Empty selections do not enter the SDK preview's safe-ID check.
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
  let action = if restore { "restore" } else { "trash" }
  let meta : Map[String, Json] = {
    "schema_version": 1,
    "library": library,
    "dry_run": dry,
    "action": action,
    "limitations": TRASH_WRITE_LIMITS,
  }
  if keys.is_empty() {
    if source is Some(origin) {
      meta["server_id"] = Json::string(origin.server_id)
    }
    return print_item_update_rows([], true, json, Json::object(meta))
  }
  let personal_user_id = source.bind(origin => origin.user_id)
  let plan = try {
    if restore {
      items.restore_many(keys, personal_user_id?)
    } else {
      items.trash_many(keys, personal_user_id?)
    }
  } catch {
    @sdk.ClientError(f) => return report_failure(json, f, library~)
    e => raise e
  }
  if expected_type is Some(kind) {
    guard plan.entries.iter().all(entry => entry.item_type == kind) else {
      return report(
        json, "INVALID_INPUT", "Selection contains a different item type", 2,
      )
    }
  }
  meta["server_id"] = Json::string(plan.server_id.0)
  let batch = stdin || keys.length() != 1
  if dry {
    let rows = plan.entries
      .iter()
      .map(entry => Json::object(trash_write_row(entry)))
      .to_array()
    if !json {
      @stdio.stdout.text.write(TRASH_WRITE_LIMITS + "\n")
    }
    return print_item_update_rows(rows, batch, json, Json::object(meta))
  }
  let op = plan.operation()
  let mut storage = None
  let result = op.submit(authorize=() => {
    guard write_authorization(client, options, allow_prompt=!stdin)
      is Some((grant, state)) else {
      raise ItemUpdateAuthorizationRequired
    }
    storage = Some(state)
    grant
  }) catch {
    ItemUpdateAuthorizationRequired => {
      let snapshot = op.report()
      if snapshot.dispatched {
        print_trash_write_report(
          snapshot,
          restore,
          batch,
          json,
          meta,
          redactions?=op.report_redactions(),
        )
      }
      return report(
        json,
        "AUTH_REQUIRED",
        "Write authorization required",
        if snapshot.dispatched {
          5
        } else {
          3
        },
      )
    }
    @sdk.ClientError(f) if f.reason is LibraryMismatch =>
      return report(
        json,
        "LIBRARY_MISMATCH",
        "Zotero account or library changed before submission",
        4,
        status?=f.http_status,
        storage?,
      )
    @sdk.ClientError(f) => return report_failure(json, f, library~, storage?)
    e => raise e
  }
  if storage is Some(state) {
    meta["storage"] = Json::string(state)
  }
  if !result.has_batch_results && result.stopped is Some(f) {
    if f.reason is LibraryMismatch {
      return report(
        json,
        "LIBRARY_MISMATCH",
        "Zotero account or library changed before submission",
        4,
        status?=f.http_status,
        storage?,
      )
    }
    return report_failure(json, f, library~, storage?)
  }
  if !batch &&
    result.entries[0].outcome is (Missing(f) | Conflict(f) | Rejected(f)) {
    let row = result.entries[0]
    let masked = op.report_redactions() is Some(mask) &&
      mask.entry_indices.iter().any(index => index == row.entry.index)
    let details = trash_write_result_row(row, restore, masked~)
    let (code, message, exit) = failure_label(f)
    let message = match details.get("check") {
      Some(check) if !json =>
        message + "; check: " + terminal_json(check, escape_bidi=true)
      _ => message
    }
    return report(
      json,
      code,
      message,
      exit,
      status?=f.http_status,
      details~,
      storage?,
    )
  }
  print_trash_write_report(
    result,
    restore,
    batch,
    json,
    meta,
    redactions?=op.report_redactions(),
  )
  if result.stopped is Some(f) {
    let (code, message, _) = failure_label(f)
    return report(json, code, message, 5, status?=f.http_status, storage?)
  }
  if result.entries
    .iter()
    .any(row => !(row.outcome is (Updated(_) | Unchanged))) {
    if result.entries.iter().any(row => row.outcome is Unknown(_)) {
      return report(
        json,
        "WRITE_UNKNOWN",
        "Write unknown; do not retry blindly",
        5,
        storage?,
      )
    }
    @env.exit(5)
  }
}

///|
async fn print_trash_write_report(
  result : @sdk.TrashWriteReport,
  restore : Bool,
  batch : Bool,
  json : Bool,
  meta : Map[String, Json],
  redactions? : @sdk.ItemUpdateRedactions,
) -> Unit {
  meta["dispatched"] = Json::boolean(result.dispatched)
  let masked = match redactions {
    Some(mask) => {
      if mask.server_id {
        meta["server_id"] = null
      }
      if mask.library {
        meta["library"] = null
      }
      Set::from_array(mask.entry_indices.iter().to_array())
    }
    None => Set([])
  }
  let rows = result.entries
    .iter()
    .map(row => {
      Json::object(
        trash_write_result_row(
          row,
          restore,
          masked=masked.contains(row.entry.index),
        ),
      )
    })
    .to_array()
  print_item_update_rows(rows, batch, json, Json::object(meta), show_check=true)
}

///|
fn trash_write_result_row(
  row : @sdk.TrashWriteResult,
  restore : Bool,
  masked~ : Bool,
) -> Map[String, Json] {
  let fields = trash_write_row(row.entry)
  match row.outcome {
    Updated(version) => {
      fields["status"] = Json::string(
        if restore {
          "restored_direct_flag"
        } else {
          "trashed"
        },
      )
      fields["version"] = note_version_json(version)
      fields["reason"] = Json::string(
        "version \{version.0}; confirmed the direct flag only" +
        trash_parent_qualification(row.entry),
      )
    }
    Unchanged => ()
    Missing(f) | Conflict(f) | Rejected(f) | Unknown(f) => {
      let status = match row.outcome {
        Missing(_) => "missing"
        Conflict(_) => "conflict"
        Rejected(_) => "rejected"
        _ => "unknown"
      }
      fields["status"] = Json::string(status)
      fields["error"] = update_error_json(f, unknown=row.outcome is Unknown(_))
    }
    NotAttempted => {
      fields["status"] = Json::string("not_attempted")
      fields.remove("reason")
    }
  }
  match row.check {
    Current(version, matches, retained) =>
      fields["check"] = {
        "version": note_version_json(version),
        "matches_intent": matches,
        "matches_retained": retained,
      }
    Absent => fields["check"] = { "status": "missing" }
    CheckFailed(f) =>
      fields["check"] = { "status": "failed", "error": update_error_json(f) }
    NotChecked => ()
  }
  if masked {
    let safe : Map[String, Json] = {
      "index": fields["index"],
      "key": null,
      "status": fields["status"],
    }
    if fields.get("check") is Some(Object(check)) {
      check.remove("version")
      safe["check"] = Json::object(check)
    }
    if fields.get("error") is Some(error) {
      safe["error"] = error
    }
    return safe
  }
  fields
}

///|
fn trash_write_row(entry : @sdk.TrashWriteEntry) -> Map[String, Json] {
  let (status, reason) = match entry.disposition {
    ChangeDirectFlag =>
      (
        "change_direct_flag",
        if entry.will_be_deleted {
          "Set the direct flag; a later parent restore will not clear it"
        } else {
          "Clear only the direct flag; the item may still inherit trash status"
        },
      )
    InheritedOnly =>
      ("inherited_only", "No direct flag to clear; inherited at preview")
    AlreadySatisfied =>
      ("unchanged", "The direct flag already satisfies the request")
  }
  {
    "index": Json::number(entry.index.to_double()),
    "key": entry.key.0,
    "original_version": note_version_json(entry.original_version),
    "item_type": trash_item_type(entry.item_type),
    "was_deleted": entry.was_deleted,
    "will_be_deleted": entry.will_be_deleted,
    "parent_key": entry.parent_key
    .map(key => Json::string(key.0))
    .unwrap_or(null),
    "parent_was_deleted": entry.parent_was_deleted,
    "parent_will_be_deleted": entry.parent_will_be_deleted
    .map(Json::boolean)
    .unwrap_or(null),
    "native_group_attachment_last_read_possible": entry.native_group_attachment_last_read_possible,
    "status": status,
    "reason": reason + trash_parent_qualification(entry),
  }
}

///|
fn trash_parent_qualification(entry : @sdk.TrashWriteEntry) -> String {
  guard entry.parent_key is Some(parent) else { return "" }
  let before = if entry.parent_was_deleted { "marked" } else { "unmarked" }
  let proposed = match entry.parent_will_be_deleted {
    Some(true) => "; planned marked"
    Some(false) => "; planned unmarked"
    None => "; parent not selected"
  }
  "; parent \{parent.0}: \{before} at preview" + proposed
}
