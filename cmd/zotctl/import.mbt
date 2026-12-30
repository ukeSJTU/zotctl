///|
fn parsing_import(args : Array[String]) -> Bool {
  let mut skip = false
  for arg in args[1:] {
    if skip {
      skip = false
      continue
    }
    if arg == "--config" {
      skip = true
      continue
    }
    if arg == "--" {
      return false
    }
    if !arg.has_prefix("-") {
      return arg == "import"
    }
  }
  false
}

///|
fn import_command() -> @clap.Command {
  local_options(
    @clap.Command::new("import").about(
      "Import editable Zotero JSON from --file PATH or --stdin. Skips exact existing items and reports uncertain matches. --dry-run never reads credentials or writes.",
    ),
  )
  .arg(@clap.Arg::new("file").long("file").value_name("PATH"))
  .arg(@clap.Arg::new("stdin").long("stdin").action(SetTrue))
  .arg(@clap.Arg::new("library").long("library").value_name("TARGET"))
  .arg(@clap.Arg::new("format").long("format").value_name("zotero"))
  .arg(@clap.Arg::new("collection").long("collection").value_name("SELECTOR"))
  .arg(@clap.Arg::new("tag").long("tag").value_name("NAME").action(Append))
  .arg(@clap.Arg::new("on-existing").long("on-existing").value_name("skip"))
  .arg(@clap.Arg::new("dry-run").long("dry-run").action(SetTrue))
}

///|
async fn run_import_command(options : @clap.ArgMatches) -> Unit {
  let json = options.get_flag("json")
  let stdin = options.get_flag("stdin")
  let path = options.get_one("file")
  let format = options.get_one("format")
  guard valid_note_args() && stdin != (path is Some(_)) else {
    return report(
      json, "INVALID_INPUT", "Choose exactly one of --stdin or --file PATH with valid UTF-8 options",
      2,
    )
  }
  guard format is (None | Some("zotero")) &&
    options.get_one("on-existing") is (None | Some("skip")) else {
    return report(
      json, "INVALID_INPUT", "Only --format zotero and --on-existing skip are supported",
      2,
    )
  }
  let collection = options.get_one("collection").map(cli_collection_selector) catch {
      _ =>
        return report(json, "INVALID_INPUT", "Invalid collection selector", 2)
    }
  let bytes = try {
    if path is Some(path) {
      @fs.read_binary(path)
    } else {
      @stdio.stdin.read_all()
    }
  } catch {
    _ => return report(json, "IO_ERROR", "Cannot read import input", 1)
  }
  let input = @importer.ImportInput::parse_zotero(
    bytes,
    explicit_format=format is Some(_),
  ) catch {
    @importer.AmbiguousImportFormat =>
      return report(
        json, "INVALID_INPUT", "Ambiguous input; specify --format zotero", 2,
      )
    _ =>
      return report(
        json, "INVALID_INPUT", "Expected one complete UTF-8 Zotero JSON object or array with unique keys",
        2,
      )
  }
  let settings = request_item_settings(options)
  let client = request_client(settings)
  let (library, name) = item_library(settings, client)
  let tags = options.get_many("tag").unwrap_or([])
  let plan = @importer.plan_import(library, input, collection?, tags=tags[:]) catch {
    @importer.InvalidImportTag =>
      return report(
        json, "INVALID_INPUT", "Import tags must be literal non-empty names without surrounding whitespace or control characters",
        2,
      )
    @sdk.AmbiguousCollections(_) =>
      return report(
        json, "AMBIGUOUS_COLLECTION", "Collection selector must identify one collection",
        2,
      )
    @sdk.ClientError(failure) =>
      return report_failure(json, failure, library=name)
    error => raise error
  }
  let dry_run = options.get_flag("dry-run")
  let op = plan.operation()
  let result = if dry_run {
    op.report()
  } else {
    op.submit(() => {
      write_authorization(client, options, allow_prompt=!stdin, for_import=true).map(pair => {
          pair.0
        },
      )
    })
  }
  let (id, _, user, version) = plan.target()
  let safe_name = if op.allows_identifier(name) { name } else { "(withheld)" }
  let mut incomplete = false
  let mut dispatched = false
  let mut written = 0
  let rows = result.entries.map(row => {
    let (value, problem) = import_result_json(row, dry_run, value => {
      op.allows_identifier(value)
    })
    incomplete = incomplete || problem
    dispatched = dispatched || row.write_result is Some(_)
    if row.write_result is Some(Created(_, _)) {
      written += 1
    }
    value
  })
  let meta : Map[String, Json] = {
    "schema_version": 1,
    "dry_run": Json::boolean(dry_run),
    "library": Json::string(safe_name),
    "before_library_version": import_number(version.0),
    "written": Json::number(written.to_double()),
  }
  if op.allows_identifier(id.0) {
    meta["server_id"] = Json::string(id.0)
  }
  if user is Some(user) && op.allows_identifier(user.to_string()) {
    meta["user_id"] = import_number(user)
  }
  if json {
    @stdio.stdout.text.write(
      terminal_json(
        { "data": Json::array(rows), "meta": Json::object(meta) },
        escape_bidi=true,
      ) +
      "\n",
    )
  } else {
    let label = if dry_run { "Import preview" } else { "Import results" }
    @stdio.stdout.text.write(
      "\{label}; library: \{safe_name}; written: \{written}\n",
    )
    for row in rows {
      @stdio.stdout.text.write(terminal_json(row, escape_bidi=true) + "\n")
    }
  }
  if result.authorization_missing ||
    result.failure is Some({ reason: AuthRequired, .. }) {
    return report(
      json,
      "AUTH_REQUIRED",
      "Write authorization required",
      if dispatched {
        5
      } else {
        3
      },
    )
  }
  if result.failure is Some(failure) {
    let (code, message, exit) = failure_label(failure)
    return report(
      json,
      code,
      message,
      if !dispatched && exit == 3 {
        3
      } else {
        5
      },
      status?=failure.http_status,
    )
  }
  if incomplete {
    @env.exit(5)
  }
}

///|
fn import_number(value : Int64) -> Json {
  Json::number(value.to_double(), repr=value.to_string())
}

///|
fn import_result_json(
  row : @importer.ImportResult,
  dry_run : Bool,
  allowed : (String) -> Bool,
) -> (Json, Bool) {
  let entry = row.entry
  let data : Map[String, Json] = {
    "index": Json::number(entry.index.to_double()),
  }
  if entry.key is Some(key) {
    data["key"] = Json::string(key.0)
  }
  if entry.issue is Some(issue) {
    data["reason"] = Json::string(
      match issue {
        InvalidRow => "invalid_input_row"
        UnavailableCollection => "unavailable_collection"
        InvalidDoi => "invalid_doi"
        UnstableDoi => "doi_storage_normalization"
        UncertainTagName => "tag_storage_normalization"
        UnsupportedType => "unsupported_type"
        IncompleteMetadata => "incomplete_metadata"
        ExactMatches => "ambiguous_exact_doi"
        MetadataMatches => "possible_metadata_duplicate"
      },
    )
  }
  if !entry.candidates.is_empty() {
    data["candidates"] = Json::array(
      entry.candidates.map(candidate => {
        match candidate {
          ExactLibraryCandidate(key, recycled) =>
            {
              "reason": "exact_doi",
              "key": Json::string(key.0),
              "recycled": Json::boolean(recycled),
            }
          MetadataLibraryCandidate(key, recycled) =>
            {
              "reason": "metadata",
              "key": Json::string(key.0),
              "recycled": Json::boolean(recycled),
            }
          MetadataInputCandidate(index) =>
            { "reason": "metadata", "index": Json::number(index.to_double()) }
        }
      }),
    )
  }
  if dry_run && entry.write is Some(after) {
    data["after"] = after
  }
  if row.before_version is Some(version) {
    data["before_library_version"] = import_number(version.0)
  }
  if row.personal_user_id is Some(user) {
    data["user_id"] = import_number(user)
  }
  let (status, incomplete) = match row.write_result {
    Some(Created(_, version)) => {
      data["version"] = import_number(version.0)
      ("created", false)
    }
    Some(Failed(code)) => {
      data["http_status"] = Json::number(code.to_double())
      ("failed", true)
    }
    Some(Rejected(failure)) => {
      data["reason"] = Json::string(failure_label(failure).0)
      ("failed", true)
    }
    Some(Unknown(evidence)) => {
      if evidence.server_id is Some(id) {
        data["server_id"] = Json::string(id.0)
      }
      data["reason"] = Json::string(failure_label(evidence.failure).0)
      data["response_keys"] = Json::array(
        evidence.response_keys
        .iter()
        .filter(key => allowed(key.0))
        .map(key => Json::string(key.0))
        .to_array(),
      )
      data["checked_keys"] = Json::array(
        evidence.candidates
        .iter()
        .filter(key => allowed(key.0))
        .map(key => Json::string(key.0))
        .to_array(),
      )
      data["checked_complete"] = Json::boolean(evidence.checked_complete)
      ("unknown", true)
    }
    None =>
      match entry.action {
        Create =>
          if dry_run {
            ("create", false)
          } else {
            ("not_dispatched", true)
          }
        Existing => ("existing", false)
        Duplicate(first) => {
          data["duplicate_of"] = Json::number(first.to_double())
          ("duplicate", false)
        }
        Review => ("review", true)
        Failed => ("failed", true)
      }
  }
  data[if dry_run { "action" } else { "status" }] = Json::string(status)
  (Json::object(data), incomplete)
}
