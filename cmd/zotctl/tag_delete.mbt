///|
const TAG_DELETE_WARNING = "Removes tags from the whole library, including trash, child items and annotations, without deleting items. Zotero may clear tag colors and advance affected item versions. The preview does not enumerate affected items or colors."

///|
fn tag_delete_command() -> @clap.Command {
  collection_write_options(
    @clap.Command::new("delete").about(
      "Delete 1–50 exact tag names from a library. " + TAG_DELETE_WARNING,
    ),
  ).arg(
    @clap.Arg::new("name")
    .index(1)
    .required(true)
    .value_name("NAME")
    .num_args(@clap.ValueRange::at_least(1))
    .help(
      "Literal tag names; use -- before a leading hyphen. Use --dry-run to preview without permission.",
    ),
  )
}

///|
async fn run_tag_delete(options : @clap.ArgMatches) -> Unit {
  let json = options.get_flag("json")
  let dry = options.get_flag("dry-run")
  guard valid_note_args() else {
    return report(json, "INVALID_INPUT", "Options must be valid UTF-8", 2)
  }
  let names = options.get_many("name").unwrap_or([])
  let settings = request_item_settings(options)
  let client = request_client(settings)
  let (library, target) = item_library(settings, client)
  let plan = library.tags().delete(names) catch {
      @sdk.ClientError(f) => return report_tag_delete_failure(json, f, target)
      e => raise e
    }
  let meta : Map[String, Json] = {
    "schema_version": 1,
    "library": target,
    "personal_user_id": cli_collection_version(plan.personal_user_id),
    "server_id": plan.server_id.0,
    "before_library_version": cli_collection_version(
      Some(plan.library_version.0),
    ),
    "library_version": cli_collection_version(Some(plan.library_version.0)),
    "dry_run": dry,
    "preview_only": plan.personal_user_id == Some(0L),
    "warning": TAG_DELETE_WARNING,
  }
  if dry {
    let data = []
    let text = StringBuilder()
    let account = plan.personal_user_id.map(id => " (user \{id})").unwrap_or("")
    let instance = collection_terminal_text(plan.server_id.0)
    text.write_string(
      "Library tag deletion preview: \{target}\{account} on \{instance} (library version \{plan.library_version.0})\n",
    )
    text.write_string(TAG_DELETE_WARNING + "\n")
    if plan.personal_user_id == Some(0L) {
      text.write_string("Anonymous personal library: preview only.\n")
    }
    for index, entry in plan.entries {
      data.push(Json::object(tag_delete_entry_json(index, entry)))
      let name = collection_terminal_text(entry.name)
      let duplicate = entry.duplicate_of
        .map(first => "; duplicate of input index \{first}")
        .unwrap_or("")
      text.write_string("Input index \{index}: \{name}\{duplicate}\n")
      if entry.duplicate_of is None {
        for stat in entry.statistics {
          text.write_string(
            "  Type \{stat.tag_type}: service-reported numItems = \{stat.num_items}\n",
          )
        }
      }
    }
    text.write_string(
      "Reported counts may span types; do not add these counts as distinct items.\n",
    )
    if json {
      print_tag_delete_data(data, meta)
    } else {
      @stdio.stdout.text.write(text.to_string())
    }
    return
  }
  guard plan.personal_user_id != Some(0L) else {
    return report(
      json, "INVALID_INPUT", "Anonymous personal libraries can only preview tag deletion",
      2,
    )
  }
  let result = plan
    .operation()
    .submit(authorize=() => {
      let (grant, _) = note_authorization(client, options)
      grant
    }) catch {
      @sdk.ClientError(f) => return report_tag_delete_failure(json, f, target)
      e => raise e
    }
  meta["library_version"] = cli_collection_version(
    result.library_version.map(v => v.0),
  )
  match result.outcome {
    TagDeleteCompleted => {
      meta["request_completed"] = Json::boolean(true)
      if json {
        print_tag_delete_data([], meta)
      } else {
        @stdio.stdout.text.write(
          "Tag DELETE request completed; no individual deletions are confirmed.\n" +
          TAG_DELETE_WARNING +
          "\n",
        )
      }
    }
    TagDeleteRejected(f) => report_tag_delete_failure(json, f, target)
    Unknown(f) => {
      meta["checked_library_version"] = cli_collection_version(
        result.checked_library_version.map(v => v.0),
      )
      let data = result.unknown_entries
        .iter()
        .map(row => {
          let entry = tag_delete_entry_json(row.index, row.before)
          entry["status"] = Json::string("unknown")
          entry["error"] = { "code": "WRITE_UNKNOWN" }
          entry["check"] = match row.check {
            TagNotVerified => { "state": "not_verified" }
            TagNotListed => { "state": "not_listed" }
            TagPresent(statistics) =>
              {
                "state": "present",
                "service_reported_statistics": tag_delete_statistics_json(
                  statistics,
                ),
              }
          }
          Json::object(entry)
        })
        .to_array()
      if json {
        print_tag_delete_data(data, meta)
      } else {
        @stdio.stdout.text.write(
          terminal_json(Json::array(data), escape_bidi=true) + "\n",
        )
      }
      let message = "Tag deletion unknown; read-only observations do not prove what the request did. Do not retry blindly."
      let message = if json {
        message
      } else {
        let evidence : Json = {
          "library": target,
          "personal_user_id": cli_collection_version(result.personal_user_id),
          "server_id": result.server_id.0,
          "before_library_version": cli_collection_version(
            Some(result.before_library_version.0),
          ),
          "checked_library_version": cli_collection_version(
            result.checked_library_version.map(v => v.0),
          ),
        }
        message + " " + terminal_json(evidence, escape_bidi=true)
      }
      report(
        json,
        "WRITE_UNKNOWN",
        message,
        5,
        status?=f.http_status,
        delay?=f.retry_after_seconds,
      )
    }
  }
}

///|
async fn print_tag_delete_data(
  data : Array[Json],
  meta : Map[String, Json],
) -> Unit {
  let doc : Json = { "data": data, "meta": Json::object(meta) }
  @stdio.stdout.text.write(terminal_json(doc, escape_bidi=true) + "\n")
}

///|
fn tag_delete_statistics_json(
  statistics : ReadOnlyArray[@sdk.TagDeleteStatistic],
) -> Json {
  Json::array(
    statistics
    .iter()
    .map(stat => {
      (
        {
          "type": stat.tag_type.to_int(),
          "numItems": cli_collection_version(Some(stat.num_items)),
        } : Json)
    })
    .to_array(),
  )
}

///|
fn tag_delete_entry_json(
  index : Int32,
  entry : @sdk.TagDeleteEntry,
) -> Map[String, Json] {
  {
    "index": Json::number(index.to_double()),
    "name": entry.name,
    "duplicate_of": cli_collection_version(
      entry.duplicate_of.map(i => i.to_int64()),
    ),
    "independently_targeted": entry.duplicate_of is None,
    "service_reported_statistics": tag_delete_statistics_json(entry.statistics),
  }
}

///|
async fn[T] report_tag_delete_failure(
  json : Bool,
  f : @sdk.Failure,
  library : String,
) -> T {
  if f.reason is NotFound && f.input_index is Some(index) {
    let message = "Tag not found in the selected library (zero-based input index \{index})"
    return report(json, "TAG_NOT_FOUND", message, 1, status?=f.http_status, details={
      "input_index": index,
      "library": library,
    })
  }
  if f.reason is LibraryMismatch {
    return report(
      json,
      "LIBRARY_MISMATCH",
      "Zotero library identity did not match",
      4,
      status?=f.http_status,
    )
  }
  report_tag_failure(json, f, library)
}
