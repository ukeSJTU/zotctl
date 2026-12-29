///|
fn read_command() -> @clap.Command {
  local_options(
    @clap.Command::new("read")
    .about("Read material for explicit item keys in the selected library")
    .arg(
      @clap.Arg::new("key")
      .index(1)
      .required(true)
      .value_name("KEY")
      .num_args(@clap.ValueRange::at_least(1)),
    )
    .arg(@clap.Arg::new("library").long("library"))
    .arg(
      @clap.Arg::new("only")
      .long("only")
      .value_name("KIND")
      .help("Read only abstract, notes, attachments, annotations, or fulltext"),
    )
    .arg(
      @clap.Arg::new("fulltext")
      .long("fulltext")
      .action(SetTrue)
      .help("Include indexed text in addition to the default materials"),
    ),
  )
}

///|
fn read_failure_details(
  failure : @reading.ReadingFailure,
) -> (String, String, Int32?) {
  match failure.reason {
    ResourceFailure(cause) => {
      let (code, message, _) = failure_label(cause)
      (code, message, cause.http_status)
    }
    SourceConflict =>
      ("SOURCE_CONFLICT", "Child has conflicting identity or ownership", None)
    FulltextUnavailable(missing) =>
      (
        "FULLTEXT_UNAVAILABLE",
        "Indexed text unavailable",
        Some(missing.http_status),
      )
  }
}

///|
fn read_stage(stage : @reading.ReadingStage) -> String {
  match stage {
    Parent => "parent"
    Children => "children"
    Annotations => "annotations"
    Fulltext => "fulltext"
  }
}

///|
fn read_missing_reason(missing : @sdk.FulltextUnavailable) -> String {
  match missing.reason {
    CacheMiss => "CACHE_MISS"
    NotApplicable => "NOT_APPLICABLE"
    Unavailable => "UNAVAILABLE"
  }
}

///|
fn read_failure_json(failure : @reading.ReadingFailure) -> Json {
  let (code, message, status) = read_failure_details(failure)
  let fields : Map[String, Json] = {
    "code": Json::string(code),
    "message": Json::string(message),
    "stage": Json::string(read_stage(failure.stage)),
    "key": Json::string(failure.key.0),
  }
  if status is Some(status) {
    fields["http_status"] = Json::number(status.to_double())
  }
  if failure.reason is FulltextUnavailable(missing) {
    fields["reason"] = Json::string(read_missing_reason(missing))
  }
  Json::object(fields)
}

///|
fn read_status(status : @reading.ReadingStatus) -> String {
  match status {
    Success => "success"
    Partial => "partial"
    Failed => "failed"
    Skipped => "skipped"
  }
}

///|
fn read_entry_json(
  entry : @reading.ReadingMaterial,
  index : Int32,
  library : String,
) -> Json {
  let fields : Map[String, Json] = {
    "index": Json::number(index.to_double()),
    "key": Json::string(entry.key.0),
    "status": Json::string(read_status(entry.status)),
  }
  if entry.parent is Some(parent) {
    fields["parent"] = Json::object(reading_identity(parent, None, library))
  }
  if entry.abstract_note is Some(text) {
    fields["abstract"] = Json::string(text)
  }
  if entry.notes is Some(notes) {
    fields["notes"] = Json::array(
      notes.map(note => reading_note_json(note, library)),
    )
  }
  if entry.attachments is Some(attachments) {
    fields["attachments"] = Json::array(
      attachments.map(attachment => {
        let fields = reading_identity(attachment.item, Some(entry.key), library)
        if attachment.annotations is Some(annotations) {
          fields["annotations"] = Json::array(
            annotations.map(record => reading_annotation_json(record, library)),
          )
        }
        if attachment.fulltext is Some(text) {
          let content = fulltext_fields(text)
          content["object_version"] = fulltext_int_json(text.object_version.0)
          content["fulltext_version"] = fulltext_int_json(
            text.fulltext_version.0,
          )
          fields["fulltext"] = Json::object(content)
        }
        Json::object(fields)
      }),
    )
  }
  if !entry.failures.is_empty() {
    let failures = entry.failures.map(read_failure_json)
    fields["error"] = failures[0]
    fields["errors"] = Json::array(failures)
  }
  Json::object(fields)
}

///|
async fn run_read(options : @clap.ArgMatches) -> Unit {
  let json = options.get_flag("json")
  if options.get_flag("fulltext") && options.get_one("only") is Some(_) {
    return report(json, "INVALID_INPUT", "--only conflicts with --fulltext", 2)
  }
  let keys = []
  let indices = []
  let rows : Array[(Int32, @reading.ReadingMaterial?)] = []
  for index, value in options.get_many("key").unwrap() {
    let parsed = Some(@sdk.ItemKey::parse(value)) catch { _ => None }
    match parsed {
      Some(key) => {
        keys.push(key)
        indices.push(index)
      }
      None => rows.push((index, None))
    }
  }
  guard !keys.is_empty() else {
    return report(json, "INVALID_INPUT", "No valid item keys", 2)
  }
  let has_invalid = !rows.is_empty()
  let selection : @reading.ReadingSelection = match options.get_one("only") {
    Some("abstract") => OnlyAbstract
    Some("notes") => OnlyNotes
    Some("attachments") => OnlyAttachments
    Some("annotations") => OnlyAnnotations
    Some("fulltext") => OnlyFulltext
    None if options.get_flag("fulltext") => WithFulltext
    None => Default
    Some(_) =>
      return report(json, "INVALID_INPUT", "Invalid reading material kind", 2)
  }
  let values = request_item_settings(options)
  let (library, name) = item_library(values, request_client(values))
  let batch = @reading.read(library, keys, selection~) catch {
    @sdk.ClientError(f) => return report_failure(json, f, library=name)
    e => raise e
  }
  for entry in batch.entries {
    let index = indices[entry.index]
    rows.push((index, Some(entry)))
  }
  rows.sort_by_key(row => row.0)
  if json {
    let doc : Json = {
      "data": Json::array(
        rows.map(row => {
          let (index, entry) = row
          match entry {
            Some(entry) => read_entry_json(entry, index, name)
            None =>
              {
                "index": index,
                "status": "failed",
                "error": {
                  "code": "INVALID_INPUT",
                  "message": "Invalid item key",
                },
              }
          }
        }),
      ),
      "meta": {
        "library": name,
        "server_id": batch.server_id.0,
        "schema_version": 1,
      },
    }
    @stdio.stdout.text.write(doc.stringify() + "\n")
  } else {
    print_read_text(rows, name, batch.server_id)
  }
  if has_invalid ||
    batch.entries.iter().any(entry => !(entry.status is Success)) {
    @env.exit(5)
  }
}

///|
async fn print_read_text(
  rows : Array[(Int32, @reading.ReadingMaterial?)],
  library : String,
  instance : @sdk.ServerId,
) -> Unit {
  let out = StringBuilder()
  let diagnostics = StringBuilder()
  out.write_string(
    "Library: \{library}\nInstance: \{terminal_text(instance.0)}\n",
  )
  for row in rows {
    let (index, entry) = row
    guard entry is Some(entry) else {
      out.write_string("\n[\{index}] failed\n")
      diagnostics.write_string("[\{index}] INVALID_INPUT: Invalid item key\n")
      continue
    }
    out.write_string(
      "\n[\{index}] \{entry.key.0}: \{read_status(entry.status)}\n",
    )
    if entry.parent is Some(parent) {
      out.write_string("Parent version: \{parent.version.0}\n")
    }
    if entry.abstract_note is Some(text) {
      out.write_string(
        "Abstract:\n\{terminal_text(text, preserve_layout=true)}\n",
      )
    }
    if entry.notes is Some(notes) {
      if notes.is_empty() {
        out.write_string("No notes\n")
      }
      for note in notes {
        out.write_string(
          "Note \{note.item.key.0} (version \{note.item.version.0}):\n\{terminal_text(note.note, preserve_layout=true)}\n",
        )
      }
    }
    if entry.attachments is Some(attachments) {
      if attachments.is_empty() {
        if entry.failures
          .iter()
          .any(failure => failure.reason is SourceConflict) {
          out.write_string("No verified attachments\n")
        } else {
          out.write_string("No attachments\n")
        }
      }
      for attachment in attachments {
        out.write_string(
          "Attachment \{attachment.item.key.0} (version \{attachment.item.version.0})\n",
        )
        if attachment.annotations is Some(annotations) {
          if annotations.is_empty() {
            out.write_string("  No annotations returned\n")
          }
          for record in annotations {
            out.write_string(
              "  Annotation \{record.item.key.0} (version \{record.item.version.0})\n",
            )
            for (_, label, value) in annotation_fields(record) {
              if value is Some(text) {
                out.write_string(
                  "    \{label}: \{terminal_text(text, preserve_layout=true)}\n",
                )
              }
            }
          }
        }
        if attachment.fulltext is Some(text) {
          out.write_string(
            "  Indexed text (cache version \{text.fulltext_version.0}):\n",
          )
          for (label, value) in fulltext_statistics(text) {
            if value is Some(count) {
              out.write_string("    \{label}: \{count}\n")
            }
          }
          out.write_string(
            terminal_text(text.content, preserve_layout=true) + "\n",
          )
        }
      }
    }
    for failure in entry.failures {
      let (code, message, status) = read_failure_details(failure)
      let http = status.map(value => " (HTTP \{value})").unwrap_or("")
      let reason = match failure.reason {
        FulltextUnavailable(missing) => ": " + read_missing_reason(missing)
        _ => ""
      }
      diagnostics.write_string(
        "[\{index}] \{entry.key.0} \{read_stage(failure.stage)} \{failure.key.0}: \{code}: \{message}\{http}\{reason}\n",
      )
    }
  }
  @stdio.stdout.text.write(out.to_string())
  @stdio.stderr.text.write(diagnostics.to_string())
}
