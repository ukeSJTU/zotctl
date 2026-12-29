///|
async fn submit_note_update(
  client : @sdk.Client,
  notes : @sdk.Notes,
  plan : @sdk.NoteUpdatePreview,
  options : @clap.ArgMatches,
  action : NoteEditAction,
) -> Unit {
  let json = options.get_flag("json")
  let (grant, storage) = note_authorization(client, options)
  let library = note_library_name(plan.library)
  let result = notes.update(plan).submit(grant) catch {
      @sdk.ClientError(f) =>
        return report_note_update_failure(json, f, library, storage~)
      e => raise e
    }
  match result {
    Updated(version) =>
      print_note_edit(plan, Some(version), json, action, storage~)
    Unchanged => print_note_edit(plan, None, json, action, storage~)
    Rejected(f) => report_note_update_failure(json, f, library, storage~)
    NotFound => report_note_update_item_failure(json, plan, 404, storage)
    Failed(code) => report_note_update_item_failure(json, plan, code, storage)
    VersionConflict(check) =>
      report_note_update_evidence(json, plan, check, storage, action)
    Unknown(u) =>
      report_note_update_evidence(
        json,
        plan,
        u.check,
        storage,
        action,
        failure=u.failure,
      )
  }
}

///|
async fn report_note_update_evidence(
  json : Bool,
  plan : @sdk.NoteUpdatePreview,
  check : @sdk.NoteUpdateCheck,
  storage : String,
  action : NoteEditAction,
  failure? : @sdk.Failure,
) -> Unit {
  let comparison : Json = match check {
    NotChecked => { "status": "not_checked" }
    Missing => { "status": "missing" }
    Current(current) =>
      {
        "status": "current",
        "version": note_version_json(current.version),
        "same_parent": current.same_parent,
        "matches_before": current.matches_before,
        "matches_after": current.matches_after,
      }
  }
  let details : Map[String, Json] = {
    "operation": "notes.update",
    "index": 0,
    "server_id": plan.server_id.0,
    "library": note_library_name(plan.library),
    "key": plan.key.0,
    "original_version": note_version_json(plan.version),
    "check": comparison,
  }
  if action is Append {
    details["action"] = Json::string(action.name())
  }
  let (code, summary, exit, status, delay) = match failure {
    Some(f) => {
      let (reason, _, _) = failure_label(f)
      details["reason"] = Json::string(reason)
      (
        "WRITE_UNKNOWN",
        "Note \{action.name()} was not confirmed",
        5,
        f.http_status,
        f.retry_after_seconds,
      )
    }
    // Both the changed reread and a per-item conflict come from HTTP 200.
    None => ("VERSION_CONFLICT", "Note version conflict", 4, Some(200), None)
  }
  let warning = if action is Append {
    "; do not append again blindly"
  } else {
    "; do not retry blindly"
  }
  let message = summary + warning
  let inspection_wait = action is Append && !json
  let message = if inspection_wait && delay is Some(seconds) {
    message + "; wait \{seconds} seconds before checking current state"
  } else {
    message
  }
  report(
    json,
    code,
    if json {
      message
    } else {
      message + ": " + terminal_json(Json::object(details), escape_bidi=true)
    },
    exit,
    status?,
    delay?=if inspection_wait { None } else { delay },
    details~,
    storage~,
  )
}

///|
async fn report_note_update_item_failure(
  json : Bool,
  plan : @sdk.NoteUpdatePreview,
  item_code : Int32,
  storage : String,
) -> Unit {
  let library = note_library_name(plan.library)
  let (code, message, exit) = match item_code {
    401 => ("AUTH_REQUIRED", "Authorization required", 3)
    403 => ("READ_ONLY", "Library is read-only", 3)
    404 => ("ITEM_NOT_FOUND", "Note \{plan.key.0} not found in \{library}", 1)
    _ => ("HTTP_ERROR", "Note update reported failure (\{item_code})", 1)
  }
  let details : Map[String, Json] = { "index": 0, "item_code": item_code }
  if item_code == 404 {
    details["library"] = Json::string(library)
    details["key"] = Json::string(plan.key.0)
  }
  report(json, code, message, exit, status=200, details~, storage~)
}

///|
async fn report_note_update_failure(
  json : Bool,
  failure : @sdk.Failure,
  library : String,
  storage? : String,
) -> Unit {
  if !json && failure.reason is NotFound && failure.item_key is Some(key) {
    return report(
      false,
      "ITEM_NOT_FOUND",
      "Note \{key.0} not found in \{library}",
      1,
      status?=failure.http_status,
      delay?=failure.retry_after_seconds,
      storage?,
    )
  }
  report_failure(json, failure, library~, storage?)
}
