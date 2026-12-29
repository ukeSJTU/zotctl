///|
async fn run_attachment_create(options : @clap.ArgMatches) -> Unit {
  let json = options.get_flag("json")
  require_attachment_utf8(json)
  let parent = match options.get_one("parent") {
    Some(value) => Some(parse_attachment_key(json, value))
    None => None
  }
  let title = options.get_one("title").unwrap()
  let content_type = options.get_one("content-type")
  let draft = try {
    match
      (
        options.get_one("mode"),
        options.get_one("url"),
        options.get_one("filename"),
      ) {
      (Some("linked_url"), Some(url), None) =>
        @sdk.AttachmentDraft::linked_url(title, url, parent?, content_type?)
      (Some("imported_file"), None, Some(filename)) =>
        @sdk.AttachmentDraft::imported_file(
          title,
          filename,
          parent?,
          content_type?,
        )
      (Some("imported_url"), Some(url), Some(filename)) =>
        @sdk.AttachmentDraft::imported_url(
          title,
          url,
          filename,
          parent?,
          content_type?,
        )
      _ =>
        return report(
          json, "INVALID_INPUT", "Invalid attachment mode or fields", 2,
        )
    }
  } catch {
    @sdk.ClientError(f) => return report_failure(json, f)
    e => raise e
  }
  let values = request_item_settings(options)
  preview_attachment_creation(draft, options, values)
}

///|
async fn preview_attachment_creation(
  draft : @sdk.AttachmentDraft,
  options : @clap.ArgMatches,
  values : Map[String, ResolvedSetting],
) -> Unit {
  let json = options.get_flag("json")
  let client = request_client(values)
  let (selected, library) = item_library(values, client)
  let preview = selected.attachments().preview_create(draft) catch {
      @sdk.ClientError(f) => return report_failure(json, f, library~)
      e => raise e
    }
  if options.get_flag("dry-run") {
    return print_attachment_preview(preview, library, json)
  }
  submit_attachment(client, preview, options, library)
}

///|
async fn print_attachment_preview(
  preview : @sdk.AttachmentPreview,
  library : String,
  json : Bool,
) -> Unit {
  let changes : Map[String, Json] = Map([])
  let lines = []
  for name in preview.fields {
    let before = if preview.previously_set.iter().any(field => field == name) {
      "hidden"
    } else {
      "absent"
    }
    changes[name] = {
      "changed": true,
      "hidden": true,
      "before": before,
      "after": "hidden",
    }
    lines.push("  \{name}: \{before} -> hidden")
  }
  let changed = !preview.fields.is_empty()
  let data : Map[String, Json] = {
    "mode": preview.mode,
    "changed": changed,
    "changes": Json::object(changes),
  }
  if preview.parent is Some(key) {
    data["parent"] = Json::string(key.0)
  }
  if preview.parent_version is Some(version) {
    data["parent_version"] = note_version_json(version)
  }
  if preview.key is Some(key) {
    data["key"] = Json::string(key.0)
  }
  if preview.version is Some(version) {
    data["version"] = note_version_json(version)
  }
  let permissions = attachment_permissions(preview, library)
  if !permissions.is_empty() {
    data["requires_group_file_edit"] = Json::boolean(true)
  }
  if preview.key is None && preview.mode == "linked_file" {
    data["stores_local_path"] = Json::boolean(true)
  }
  if !json {
    let action = match
      (preview.key, preview.version, preview.parent, preview.parent_version) {
      (Some(key), Some(version), _, _) =>
        if changed {
          "Would update \{key.0} at version \{version.0}"
        } else {
          "Unchanged: \{key.0} at version \{version.0}"
        }
      (_, _, Some(parent), Some(version)) =>
        "Would create a child of \{parent.0} (parent version \{version.0})"
      _ => "Would create a standalone record"
    }
    let notice = if preview.key is None && preview.mode == "linked_file" {
      " The local path will be stored in Zotero."
    } else {
      ""
    }
    let diff = if lines.is_empty() { "" } else { lines.join("\n") + "\n" }
    return @stdio.stdout.text.write(
      "\{action} in \{library} (\{preview.mode})\{permissions}. No file uploaded.\{notice}\n\{diff}",
    )
  }
  let doc : Json = {
    "data": Json::object(data),
    "meta": {
      "schema_version": 1,
      "dry_run": true,
      "library": library,
      "server_id": preview.server_id.0,
    },
  }
  @stdio.stdout.text.write(doc.stringify() + "\n")
}

///|
async fn submit_attachment(
  client : @sdk.Client,
  preview : @sdk.AttachmentPreview,
  options : @clap.ArgMatches,
  library : String,
) -> Unit {
  let json = options.get_flag("json")
  let (grant, storage) = note_authorization(client, options)
  let result = preview.submit(grant) catch {
    @sdk.ClientError(f) => return report_failure(json, f, library~, storage~)
    e => raise e
  }
  match result {
    Created(key, version) | Updated(key, version) => {
      let stored_path = preview.key is None && preview.mode == "linked_file"
      if !json {
        let message = if preview.key is None { "Created" } else { "Updated" }
        let notice = if stored_path {
          " The local path was stored in Zotero."
        } else {
          ""
        }
        return @stdio.stdout.text.write(
          "\{message} attachment record \{key.0} version \{version.0} in \{library}. No file uploaded.\{notice}\n",
        )
      }
      let data : Map[String, Json] = {
        "key": key.0,
        "version": note_version_json(version),
        "mode": preview.mode,
        "changed": true,
      }
      if stored_path {
        data["stores_local_path"] = Json::boolean(true)
      }
      if preview.parent is Some(parent) {
        data["parent"] = Json::string(parent.0)
      }
      let doc : Json = {
        "data": Json::object(data),
        "meta": {
          "schema_version": 1,
          "library": library,
          "server_id": preview.server_id.0,
          "storage": storage,
        },
      }
      @stdio.stdout.text.write(doc.stringify() + "\n")
    }
    Unchanged => print_attachment_unchanged(preview, library, json)
    VersionConflict(check) => {
      let details = attachment_evidence(preview, library, check)
      let message = "Attachment version conflict; check current state"
      report(
        json,
        "VERSION_CONFLICT",
        attachment_diagnostic(json, message, details),
        4,
        details~,
        storage~,
      )
    }
    Failed(code) => {
      let (label, exit) = match code {
        401 => ("AUTH_REQUIRED", 3)
        403 => ("READ_ONLY", 3)
        404 => ("ITEM_NOT_FOUND", 1)
        412 => ("VERSION_CONFLICT", 4)
        _ => ("HTTP_ERROR", 1)
      }
      let suffix = if code == 403 {
        attachment_permissions(preview, library)
      } else {
        ""
      }
      report(
        json,
        label,
        "Attachment record write failed" + suffix,
        exit,
        status=200,
        details={ "index": 0, "item_code": code },
        storage~,
      )
    }
    Rejected(f) => report_failure(json, f, library~, storage~)
    Unknown(info) => {
      let f = info.failure
      let details = attachment_evidence(preview, library, info.check)
      details["operation"] = Json::string(f.operation)
      if info.item_code is Some(code) {
        details["item_code"] = Json::number(code.to_double())
      }
      let (reason, _, _) = failure_label(f)
      details["reason"] = Json::string(reason)
      let message = "Attachment write was not confirmed; do not retry blindly" +
        attachment_permissions(preview, library)
      report(
        json,
        "WRITE_UNKNOWN",
        attachment_diagnostic(json, message, details),
        5,
        status?=f.http_status,
        delay?=f.retry_after_seconds,
        details~,
        storage~,
      )
    }
  }
}

///|
fn attachment_diagnostic(
  json : Bool,
  message : String,
  details : Map[String, Json],
) -> String {
  if json {
    message
  } else {
    message + ": " + terminal_json(Json::object(details), escape_bidi=true)
  }
}

///|
fn attachment_permissions(
  preview : @sdk.AttachmentPreview,
  library : String,
) -> String {
  if library.has_prefix("group:") &&
    preview.mode is ("imported_file" | "imported_url") {
    ". Group storage records also require permission to edit files"
  } else {
    ""
  }
}

///|
fn attachment_evidence(
  preview : @sdk.AttachmentPreview,
  library : String,
  check : @sdk.AttachmentWriteCheck,
) -> Map[String, Json] {
  let comparison : Json = match check {
    NotChecked => { "status": "not_checked" }
    Missing => { "status": "missing" }
    Current(version, before, after) =>
      {
        "status": "current",
        "version": note_version_json(version),
        "matches_before": before,
        "matches_after": after,
      }
    Candidates(keys, complete) =>
      {
        "status": "candidates",
        "complete": complete,
        "keys": Json::array(
          keys.iter().map(key => Json::string(key.0)).to_array(),
        ),
      }
  }
  let details : Map[String, Json] = {
    "index": 0,
    "library": library,
    "server_id": preview.server_id.0,
    "check": comparison,
  }
  if preview.key is Some(key) {
    details["key"] = Json::string(key.0)
  }
  if preview.parent is Some(key) {
    details["parent"] = Json::string(key.0)
  }
  if preview.version is Some(version) {
    details["original_version"] = note_version_json(version)
  }
  details
}

///|
async fn run_attachment_link(options : @clap.ArgMatches) -> Unit {
  let json = options.get_flag("json")
  let values = request_item_settings(options)
  guard values["library"].value == "personal" else {
    return report(
      json, "INVALID_INPUT", "Local files can only be linked in the personal library",
      2,
    )
  }
  require_attachment_utf8(json)
  let parent = match options.get_one("parent") {
    Some(value) => Some(parse_attachment_key(json, value))
    None => None
  }
  let title = options.get_one("title").unwrap()
  let content_type = options.get_one("content-type")
  let path = options.get_one("path").unwrap()
  ignore(@sdk.AttachmentDraft::linked_file(title, path, parent?, content_type?)) catch {
    @sdk.ClientError(f) => return report_failure(json, f)
  }
  let path = if @directories.platform() is Windows {
    path.replace_all(old="/", new="\\")
  } else {
    path
  }
  let canonical = vetted_attachment_path(path) catch {
    AttachmentFileError(reason) => {
      let (code, message, exit) = attachment_file_label(reason)
      return report(json, code, message, exit)
    }
  }
  let draft = @sdk.AttachmentDraft::linked_file(
    title,
    canonical,
    parent?,
    content_type?,
  ) catch {
    @sdk.ClientError(f) => return report_failure(json, f)
  }
  preview_attachment_creation(draft, options, values)
}

///|
async fn run_attachment_update(options : @clap.ArgMatches) -> Unit {
  let json = options.get_flag("json")
  require_attachment_utf8(json)
  let key = parse_attachment_key(json, options.get_one("key").unwrap())
  let title = options.get_one("title")
  let url = options.get_one("url")
  let content_type = options.get_one("content-type")
  let edit = @sdk.AttachmentEdit::new(title?, url?, content_type?) catch {
    @sdk.ClientError(f) => return report_failure(json, f)
  }
  let values = request_item_settings(options)
  let client = request_client(values)
  let (selected, library) = item_library(values, client)
  let preview = selected.attachments().preview_update(key, edit) catch {
      @sdk.ClientError(f) => return report_failure(json, f, library~)
      e => raise e
    }
  if options.get_flag("dry-run") {
    return print_attachment_preview(preview, library, json)
  }
  if preview.outcome() is Some(Unchanged) {
    return print_attachment_unchanged(preview, library, json)
  }
  submit_attachment(client, preview, options, library)
}

///|
async fn require_attachment_utf8(json : Bool) -> Unit {
  guard valid_note_args() else {
    return report(json, "INVALID_INPUT", "Invalid attachment arguments", 2)
  }
}

///|
async fn print_attachment_unchanged(
  preview : @sdk.AttachmentPreview,
  library : String,
  json : Bool,
) -> Unit {
  let key = preview.key.unwrap().0
  let version = preview.version.unwrap()
  if !json {
    return @stdio.stdout.text.write(
      "Attachment \{key} in \{library} is unchanged (version \{version.0}).\n",
    )
  }
  let doc : Json = {
    "data": {
      "key": key,
      "version": note_version_json(version),
      "changed": false,
      "mode": preview.mode,
    },
    "meta": {
      "schema_version": 1,
      "library": library,
      "server_id": preview.server_id.0,
    },
  }
  @stdio.stdout.text.write(doc.stringify() + "\n")
}
