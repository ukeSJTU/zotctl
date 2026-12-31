///|
fn item_update_command() -> @clap.Command {
  local_options(
    @clap.Command::new("update").about(
      "Strictly update existing bibliographic items in the selected library. Use --dry-run to preview without authorizing. Do not retry a WRITE_UNKNOWN blindly.",
    ),
  )
  .arg(@clap.Arg::new("key").index(1).num_args(@clap.ValueRange::at_least(1)))
  .arg(
    @clap.Arg::new("stdin")
    .long("stdin")
    .action(SetTrue)
    .help("Read one structured --refs document instead of keys"),
  )
  .arg(@clap.Arg::new("library").long("library").value_name("TARGET"))
  .arg(@clap.Arg::new("dry-run").long("dry-run").action(SetTrue))
  .arg(@clap.Arg::new("title").long("title"))
  .arg(@clap.Arg::new("date").long("date"))
  .arg(@clap.Arg::new("doi").long("doi"))
  .arg(@clap.Arg::new("url").long("url"))
  .arg(@clap.Arg::new("abstract").long("abstract"))
  .arg(
    @clap.Arg::new("set").long("set").action(Append).value_name("FIELD=VALUE"),
  )
  .arg(@clap.Arg::new("clear").long("clear").action(Append).value_name("FIELD"))
  .arg(
    @clap.Arg::new("file")
    .long("file")
    .value_name("PATH")
    .help("Read a regular UTF-8 JSON field object; null clears a field"),
  )
}

///|
async fn run_item_update(options : @clap.ArgMatches) -> Unit {
  let json = options.get_flag("json")
  guard valid_note_args() else {
    return report(json, "INVALID_INPUT", "Options must be valid UTF-8", 2)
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
  let patch = read_item_update_patch(options, json)
  let settings = request_item_settings(options)
  let client = request_client(settings)
  let (items, library) = item_target(settings, client~)
  if source is Some(source) {
    guard source.library == library else {
      return report(
        json, "LIBRARY_MISMATCH", "Selection belongs to a different library", 2,
      )
    }
    let info = client.server_info() catch {
      @sdk.ClientError(f) => return report_failure(json, f, library~)
      e => raise e
    }
    guard info.server_id.0 == source.server_id else {
      return report(
        json, "INSTANCE_CHANGED", "Selection belongs to a different instance", 4,
      )
    }
  }
  if keys.is_empty() {
    let meta : Map[String, Json] = {
      "schema_version": 1,
      "library": library,
      "dry_run": Json::boolean(options.get_flag("dry-run")),
    }
    if source is Some(source) {
      meta["server_id"] = Json::string(source.server_id)
    }
    return print_item_update_rows([], true, json, Json::object(meta))
  }
  let plan = items.preview_update_many(
    keys,
    patch,
    personal_user_id?=source.bind(s => s.user_id),
  ) catch {
    @sdk.ClientError(f) => return report_update_failure(json, f, library)
    e => raise e
  }
  let batch = use_stdin || keys.length() != 1
  if options.get_flag("dry-run") {
    return print_item_update_preview(plan, batch, json, library)
  }
  submit_item_update(client, plan, options, batch, library)
}

///|
async fn read_item_update_patch(
  options : @clap.ArgMatches,
  json : Bool,
) -> @sdk.ItemPatch {
  let clears = options.get_many("clear").unwrap_or([])
  let sets = options.get_many("set").unwrap_or([])
  let fields : Map[String, Json] = Map([])
  for
    (option, field) in [
      ("title", "title"),
      ("date", "date"),
      ("doi", "DOI"),
      ("url", "url"),
      ("abstract", "abstractNote"),
    ] {
    if options.get_one(option) is Some(value) {
      fields[field] = Json::string(value)
    }
  }
  let text = if options.get_one("file") is Some(path) {
    guard clears.is_empty() && sets.is_empty() && fields.is_empty() else {
      return report(
        json, "INVALID_INPUT", "--file cannot be combined with update fields", 2,
      )
    }
    let packet = read_regular_file(@utf8.encode(path))
    guard !packet.is_empty() else {
      return report(json, "IO_ERROR", "Cannot read a regular update file", 1)
    }
    @utf8.decode(packet[1:]) catch {
      _ => return report(json, "INVALID_INPUT", "Invalid UTF-8 update file", 2)
    }
  } else {
    for assignment in sets {
      guard assignment[:].split_once("=") is Some((name, value)) else {
        return report(json, "INVALID_INPUT", "Expected --set FIELD=VALUE", 2)
      }
      let field = if name == "doi" { "DOI" } else { name.to_owned() }
      guard !fields.contains(field) else {
        return report(json, "INVALID_INPUT", "Repeated update field", 2)
      }
      fields[field] = Json::string(value.to_owned())
    }
    for name in clears {
      let field = if name == "doi" { "DOI" } else { name }
      guard !fields.contains(field) else {
        return report(json, "INVALID_INPUT", "Repeated update field", 2)
      }
      fields[field] = null
    }
    Json::object(fields).stringify()
  }
  @sdk.ItemPatch::parse(text) catch {
    @sdk.ClientError(f) => return report_failure(json, f)
  }
}

///|
async fn read_write_refs(json : Bool) -> (Array[String], SelectionSource?) {
  let bytes = @stdio.stdin.read_all() catch {
    _ => return report(json, "IO_ERROR", "Could not read item selection", 1)
  }
  if bytes.is_empty() {
    return ([], None)
  }
  let value = @json.parse(
    @utf8.decode(bytes),
    preserve_number_repr=true,
    reject_duplicate_keys=true,
  ) catch {
    _ =>
      return report(
        json, "INVALID_INPUT", "Expected a UTF-8 --refs selection", 2,
      )
  }
  guard value
    is {
      "data": Array(rows),
      "meta": {
        "schema_version": Number(_, ..) as version,
        "server_id": String(server_id),
        "library": String(target),
        ..
      } as meta,
      ..
    } &&
    version.stringify() == "1" &&
    !server_id.trim().is_empty() else {
    return report(json, "INVALID_INPUT", "Invalid --refs selection metadata", 2)
  }
  let group = parse_group_target(target) catch {
    _ =>
      return report(
        json, "INVALID_INPUT", "Invalid --refs selection library", 2,
      )
  }
  let library = group.map(format_group_target).unwrap_or("personal")
  guard meta is Object(fields) else { panic() }
  let user_id = match fields.get("user_id") {
    None => None
    Some(raw) => {
      let digits = raw.stringify()
      guard group is None && decimal_digits(digits) else {
        return report(
          json, "INVALID_INPUT", "Invalid --refs personal account", 2,
        )
      }
      Some(@string.parse_int64(digits, radix=10)) catch {
        _ =>
          return report(
            json, "INVALID_INPUT", "Invalid --refs personal account", 2,
          )
      }
    }
  }
  let keys = []
  for row in rows {
    guard row is String(key) else {
      return report(json, "INVALID_INPUT", "Invalid --refs selection key", 2)
    }
    keys.push(key)
  }
  (keys, Some({ server_id, library, user_id, }))
}

///|
priv suberror ItemUpdateAuthorizationRequired

///|
priv enum CliItemUpdateKind {
  BibliographyUpdate
  CollectionMembershipUpdate
  TagMembershipUpdate
}

///|
async fn submit_item_update(
  client : @sdk.Client,
  plan : @sdk.ItemUpdatePreview,
  options : @clap.ArgMatches,
  batch : Bool,
  library : String,
) -> Unit {
  submit_bound_item_update(
    client,
    plan.operation(),
    options,
    batch,
    library,
    BibliographyUpdate,
  )
}

///|
async fn submit_bound_item_update(
  client : @sdk.Client,
  op : @sdk.ItemUpdateOperation,
  options : @clap.ArgMatches,
  batch : Bool,
  library : String,
  kind : CliItemUpdateKind,
  extra_meta~ : Map[String, Json] = Map([]),
) -> Unit {
  let json = options.get_flag("json")
  let membership = kind is (CollectionMembershipUpdate | TagMembershipUpdate)
  let allow_prompt = !(kind is TagMembershipUpdate && options.get_flag("stdin"))
  let mut storage = None
  let result = op.submit(authorize=() => {
    guard write_authorization(client, options, allow_prompt~)
      is Some((grant, state)) else {
      raise ItemUpdateAuthorizationRequired
    }
    storage = Some(state)
    grant
  }) catch {
    ItemUpdateAuthorizationRequired => {
      let snapshot = op.report()
      if batch && snapshot.has_batch_results {
        ignore(
          print_item_update_result(
            snapshot,
            batch,
            json,
            library,
            storage,
            extra_meta~,
          ),
        )
        return report(
          json, "AUTH_REQUIRED", "Write authorization required for remaining batches",
          5,
        )
      }
      let message = if membership && !json {
        "AUTH_REQUIRED: Write authorization required"
      } else {
        "Write authorization required"
      }
      return report(json, "AUTH_REQUIRED", message, 3)
    }
    @sdk.ClientError(f) => {
      let snapshot = op.report()
      if snapshot.has_batch_results &&
        (batch || snapshot.entries[0].outcome is Unknown(_)) {
        ignore(
          print_item_update_result(
            snapshot,
            batch,
            json,
            library,
            storage,
            extra_meta~,
            redactions?=op.report_redactions(),
          ),
        )
        let (code, message, _) = failure_label(f)
        let message = if kind is TagMembershipUpdate && !json {
          message + tag_update_http_suffix(f.http_status)
        } else {
          message
        }
        return report(json, code, message, 5, status?=f.http_status)
      }
      if membership && f.reason is AuthRequired {
        return report_failure(json, f, library~, include_code_and_status=!json)
      }
      return report_update_failure(
        json,
        f,
        library,
        tag_update=kind is TagMembershipUpdate,
      )
    }
    e => raise e
  }
  if print_item_update_result(
      result,
      batch,
      json,
      library,
      storage,
      extra_meta~,
    ) {
    @env.exit(5)
  }
}

///|
async fn print_item_update_result(
  result : @sdk.ItemUpdateReport,
  batch : Bool,
  json : Bool,
  library : String,
  storage : String?,
  extra_meta~ : Map[String, Json],
  redactions? : @sdk.ItemUpdateRedactions,
) -> Bool {
  let meta : Map[String, Json] = {
    "schema_version": 1,
    "server_id": result.server_id.0,
    "library": library,
  }
  for key, value in extra_meta {
    meta[key] = value
  }
  if storage is Some(state) {
    meta["storage"] = Json::string(state)
  }
  if redactions is Some(mask) {
    if mask.server_id {
      meta["server_id"] = Json::null()
    }
    if mask.library {
      meta["library"] = Json::null()
    }
  }
  let masked_keys = match redactions {
    Some(mask) => Set::from_array(mask.entry_indices.iter().to_array())
    None => Set([])
  }
  let tag_update = meta.get("kind") == Some(Json::string("tag_membership"))
  let rows = []
  let mut failed = false
  for entry in result.entries {
    let row : Map[String, Json] = {
      "index": Json::number(entry.index.to_double()),
      "key": if masked_keys.contains(entry.index) {
        Json::null()
      } else {
        Json::string(entry.key.0)
      },
      "original_version": entry.original_version
      .map(note_version_json)
      .unwrap_or(null),
    }
    let (status, failure) = match entry.outcome {
      Updated(version) => {
        row["version"] = note_version_json(version)
        ("updated", None)
      }
      Unchanged => ("unchanged", None)
      Missing(f) => ("missing", Some(f))
      Conflict(f) => ("conflict", Some(f))
      Rejected(f) => ("rejected", Some(f))
      Unknown(f) => ("unknown", Some(f))
      NotAttempted => ("not_attempted", None)
    }
    row["status"] = Json::string(status)
    if entry.check is Current(version, matches, retained) {
      row["check"] = {
        "version": note_version_json(version),
        "matches_intent": Json::boolean(matches),
        "matches_retained": Json::boolean(retained),
      }
    } else if entry.check is Absent {
      row["check"] = { "status": "missing" }
    } else if entry.check is CheckFailed(f) {
      row["check"] = { "status": "failed", "error": update_error_json(f) }
    }
    if failure is Some(f) {
      let unknown = entry.outcome is Unknown(_)
      row["error"] = update_error_json(f, unknown~)
      if !batch {
        if unknown ||
          entry.outcome is Conflict(_) ||
          (tag_update && row.contains("check")) {
          let (code, message, exit) = if unknown {
            ("WRITE_UNKNOWN", "Write unknown; do not retry blindly", 5)
          } else {
            let (code, message, exit) = failure_label(f)
            (code, unsafe_item_update_message(f).unwrap_or(message), exit)
          }
          row["server_id"] = meta["server_id"]
          row["library"] = meta["library"]
          let message = if !json && tag_update {
            let check = match row.get("check") {
              Some(check) =>
                "; check: " + terminal_json(check, escape_bidi=true)
              None => ""
            }
            message + tag_update_http_suffix(f.http_status) + check
          } else {
            message
          }
          return report(
            json,
            code,
            message,
            exit,
            status?=f.http_status,
            details=row,
            storage?,
          )
        }
        return report_update_failure(json, f, library, tag_update~)
      }
    }
    if !(entry.outcome is (Updated(_) | Unchanged)) {
      failed = true
    }
    rows.push(Json::object(row))
  }
  print_item_update_rows(rows, batch, json, Json::object(meta))
  failed
}

///|
fn tag_update_http_suffix(status : Int32?) -> String {
  match status {
    Some(status) => " (HTTP \{status})"
    None => ""
  }
}

///|
async fn[T] report_update_failure(
  json : Bool,
  f : @sdk.Failure,
  library : String,
  tag_update~ : Bool = false,
) -> T {
  if unsafe_item_update_message(f) is Some(message) {
    let status = if tag_update { f.http_status } else { None }
    let message = if json {
      message
    } else {
      message + tag_update_http_suffix(status)
    }
    return report(json, "INVALID_INPUT", message, 2, status?)
  }
  report_failure(json, f, library~, include_code_and_status=tag_update && !json)
}

///|
fn unsafe_item_update_message(f : @sdk.Failure) -> String? {
  match f.operation {
    "items.update.unsafe_extra" =>
      Some(
        "Cannot safely update this item: nonempty Extra could change other fields",
      )
    "items.update.unsafe_isbn" =>
      Some("Zotero may reformat a retained ISBN; update blocked")
    "collections.membership.unsafe_attachment"
    | "tags.membership.unsafe_attachment" =>
      Some("Attachment mode or metadata cannot be replayed safely")
    "collections.membership.unsafe_note" | "tags.membership.unsafe_note" =>
      Some("Note body or metadata cannot be replayed safely")
    "collections.membership.invalid_collections"
    | "tags.membership.invalid_collections" =>
      Some("Item has missing, duplicate, or invalid collection keys")
    "collections.membership.not_top_level" =>
      Some("Only top-level items can change collection membership")
    "collections.membership.not_live" =>
      Some(
        "Trashed items or items with invalid trash state cannot change collection membership",
      )
    "collections.membership.unsupported_type" =>
      Some("Unsupported item type for collection membership")
    "collections.membership.invalid_snapshot"
    | "tags.membership.invalid_snapshot" =>
      Some("Item has no valid positive version for a strict update")
    "tags.membership.unsafe_parent" if f.reason is InputError =>
      Some(
        "The parent is unavailable, not a live top-level bibliography, or has changed",
      )
    "tags.membership.not_live" =>
      Some("Trashed items cannot change direct tags")
    "tags.membership.unsupported_type" =>
      Some("Unsupported item type for direct tag updates")
    "tags.membership.unsafe_bibliography" =>
      Some("Bibliographic fields or creator roles cannot be replayed safely")
    "tags.membership.invalid_tags" =>
      Some(
        "Direct tags are missing, ambiguous or not stable under Zotero normalization",
      )
    _ => None
  }
}

///|
fn update_error_json(f : @sdk.Failure, unknown~ : Bool = false) -> Json {
  let (code, message, _) = failure_label(f)
  let fields : Map[String, Json] = if unknown {
    {
      "code": "WRITE_UNKNOWN",
      "message": "Write unknown; do not retry blindly",
      "reason": Json::string(code),
    }
  } else {
    {
      "code": Json::string(code),
      "message": Json::string(unsafe_item_update_message(f).unwrap_or(message)),
    }
  }
  if f.http_status is Some(status) {
    fields["http_status"] = Json::number(status.to_double())
  }
  Json::object(fields)
}

///|
async fn print_item_update_preview(
  plan : @sdk.ItemUpdatePreview,
  batch : Bool,
  json : Bool,
  library : String,
) -> Unit {
  print_item_update_preview_entries(plan.entries, batch, json, library, {
    "schema_version": 1,
    "dry_run": true,
    "server_id": plan.server_id.0,
    "library": library,
  })
}

///|
async fn print_item_update_preview_entries(
  entries : ReadOnlyArray[@sdk.ItemUpdateEntry],
  batch : Bool,
  json : Bool,
  library : String,
  meta : Json,
  tag_action? : String,
) -> Unit {
  if !batch && entries[0].failure is Some(f) {
    return report_update_failure(
      json,
      f,
      library,
      tag_update=tag_action is Some(_),
    )
  }
  let rows = entries
    .iter()
    .map(entry => {
      let action = match entry.changes {
        _ if entry.failure is Some(_) => "skip"
        { "collections": { "before": before, "after": after, .. }, .. } if before ==
          after => "unchanged"
        { "tags": { "before": before, "after": after, .. }, .. } if tag_action
          is Some(_) &&
          before == after => "unchanged"
        Object(changes) if !changes.is_empty() => tag_action.unwrap_or("update")
        _ => "unchanged"
      }
      let row : Map[String, Json] = {
        "index": Json::number(entry.index.to_double()),
        "key": Json::string(entry.key.0),
        "action": Json::string(action),
        "status": Json::string(
          if entry.failure is Some(_) {
            "failed"
          } else {
            action
          },
        ),
        "changes": entry.changes,
      }
      if entry.failure is Some(f) {
        row["error"] = update_error_json(f)
      } else if action == "unchanged" {
        row["reason"] = Json::string(
          match tag_action {
            Some("add") => "The name is already present"
            Some(_) => "The name is already absent"
            None => "Already satisfies the requested fields"
          },
        )
      }
      Json::object(row)
    })
    .to_array()
  print_item_update_rows(rows, batch, json, meta)
  if entries.iter().any(entry => entry.failure is Some(_)) {
    @env.exit(5)
  }
}

///|
async fn print_item_update_rows(
  rows : Array[Json],
  batch : Bool,
  json : Bool,
  meta : Json,
  show_check~ : Bool = false,
) -> Unit {
  if json {
    let doc : Json = {
      "data": if batch {
        Json::array(rows)
      } else {
        rows[0]
      },
      "meta": meta,
    }
    @stdio.stdout.text.write(terminal_json(doc, escape_bidi=true) + "\n")
  } else {
    if meta
      is {
        "action": String(action),
        "collection": { "key": String(key), .. } as collection,
        ..
      } {
      let label = match collection {
        { "name": String(name), .. } =>
          collection_terminal_text(name) + " (" + key + ")"
        _ => key
      }
      @stdio.stdout.text.write("\{action}: \{label}\n")
    } else if meta is { "kind": "tag_membership", "action": String(action), .. } {
      let label = match meta {
        { "tag": String(name), .. } =>
          terminal_json(Json::string(name), escape_bidi=true)
        _ => "direct tag"
      }
      @stdio.stdout.text.write("\{action}: \{label}\n")
    }
    for row in rows {
      guard row
        is { "index": index, "key": raw_key, "status": String(status), .. } else {
        continue
      }
      let key = match raw_key {
        String(key) => key
        Null => "[redacted]"
        _ => continue
      }
      let details = match row {
        { "changes": Object(changes), "reason": String(reason), .. } if meta
          is { "kind": "tag_membership", .. } =>
          ": " +
          reason +
          "; " +
          terminal_json(Json::object(changes), escape_bidi=true)
        { "changes": Object(changes), .. } if !changes.is_empty() =>
          ": " + terminal_json(Json::object(changes), escape_bidi=true)
        {
          "error": { "code": String(code), "message": String(message), .. } as error,
          ..
        } => {
          let suffix = match error {
            { "http_status": status, .. } =>
              " (HTTP " + status.stringify() + ")"
            _ => ""
          }
          ": \{code}: \{message}\{suffix}"
        }
        { "reason": String(reason), .. } => ": " + reason
        { "version": version, .. } => ": version " + version.stringify()
        _ => ""
      }
      let prefix = if batch { index.stringify() + " " } else { "" }
      let check = match (meta, row) {
        (_, { "check": check, .. }) if show_check ||
          meta is { "kind": "tag_membership", .. } =>
          "; check: " + terminal_json(check, escape_bidi=true)
        _ => ""
      }
      @stdio.stdout.text.write("\{prefix}\{key} \{status}\{details}\{check}\n")
    }
  }
}
