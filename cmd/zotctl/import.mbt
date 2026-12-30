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
    @clap.Command::new("import")
    .about(
      "Import DOI metadata or editable Zotero/CSL JSON. Choose --doi DOI, --file PATH, or --stdin. Skips exact existing items by default. --dry-run never reads credentials or writes.",
    )
    .long_about(
      "Import DOI metadata or editable Zotero/CSL JSON. Choose --doi DOI, --file PATH, or --stdin. --on-existing add appends only explicit direct memberships to a unique active exact DOI match. --dry-run never reads credentials or writes. Zotero checks the library precondition at the start of a batch, not as a transaction; the account can change after the final read. Anonymous users/0 cannot prove account identity.",
    ),
  )
  .arg(@clap.Arg::new("file").long("file").value_name("PATH"))
  .arg(@clap.Arg::new("stdin").long("stdin").action(SetTrue))
  .arg(@clap.Arg::new("doi").long("doi").value_name("DOI"))
  .arg(@clap.Arg::new("library").long("library").value_name("TARGET"))
  .arg(@clap.Arg::new("format").long("format").value_name("doi|csljson|zotero"))
  .arg(@clap.Arg::new("collection").long("collection").value_name("SELECTOR"))
  .arg(@clap.Arg::new("tag").long("tag").value_name("NAME").action(Append))
  .arg(@clap.Arg::new("on-existing").long("on-existing").value_name("skip|add"))
  .arg(@clap.Arg::new("dry-run").long("dry-run").action(SetTrue))
}

///|
async fn run_import_command(options : @clap.ArgMatches) -> Unit {
  let json = options.get_flag("json")
  let stdin = options.get_flag("stdin")
  let path = options.get_one("file")
  let doi = options.get_one("doi")
  guard valid_note_args() &&
    (stdin, path, doi)
    is ((true, None, None) | (false, Some(_), None) | (false, None, Some(_))) else {
    return report(
      json, "INVALID_INPUT", "Choose exactly one of --doi DOI, --file PATH, or --stdin with valid UTF-8 options",
      2,
    )
  }
  let format : @importer.ImportFormat? = match options.get_one("format") {
    Some("zotero") => Some(ZoteroJson)
    Some("csljson") => Some(CslJson)
    Some("doi") => Some(DoiList)
    None => if doi is Some(_) { Some(DoiList) } else { None }
    _ =>
      return report(
        json, "INVALID_INPUT", "Supported formats: doi, csljson, zotero", 2,
      )
  }
  let on_existing : @importer.ImportExistingPolicy = match
    options.get_one("on-existing") {
    None | Some("skip") => Skip
    Some("add") => Add
    _ =>
      return report(
        json, "INVALID_INPUT", "Expected --on-existing skip or add", 2,
      )
  }
  let tags = options.get_many("tag").unwrap_or([])
  if on_existing is Add &&
    tags.is_empty() &&
    options.get_one("collection") is None {
    return report(
      json, "INVALID_INPUT", "--on-existing add requires --collection or --tag",
      2,
    )
  }
  if doi is Some(value) &&
    (
      !(format is Some(DoiList)) ||
      value.iter().any(c => c is ('\r' | '\n' | '\u{2028}' | '\u{2029}'))
    ) {
    return report(
      json, "INVALID_INPUT", "--doi requires one value without line breaks and is compatible only with --format doi",
      2,
    )
  }
  let collection = options.get_one("collection").map(cli_collection_selector) catch {
      _ =>
        return report(json, "INVALID_INPUT", "Invalid collection selector", 2)
    }
  let bytes = try {
    if doi is Some(value) {
      @utf8.encode(value + "\n")
    } else if path is Some(path) {
      @fs.read_binary(path)
    } else {
      @stdio.stdin.read_all()
    }
  } catch {
    _ => return report(json, "IO_ERROR", "Cannot read import input", 1)
  }
  let input = @importer.ImportInput::parse(bytes, format?) catch {
    @importer.AmbiguousImportFormat =>
      return report(
        json, "INVALID_INPUT", "Cannot infer input; specify --format doi, csljson, or zotero",
        2,
      )
    _ =>
      return report(
        json, "INVALID_INPUT", "Expected complete UTF-8 import input; JSON must be one object or array with unique keys",
        2,
      )
  }
  let settings = request_item_settings(options)
  let client = request_client(settings)
  let (library, name) = item_library(settings, client)
  let resolver = if input.format() is DoiList {
    Some(
      @doi.Resolver::new(
        timeout_ms=@string.parse_int(settings["timeout_ms"].value, radix=10),
      ),
    )
  } else {
    None
  }
  let plan = @importer.plan_import(
    library,
    input,
    collection?,
    tags=tags[:],
    resolver?,
    on_existing~,
  ) catch {
    @importer.MissingImportMembership =>
      return report(
        json, "INVALID_INPUT", "--on-existing add requires --collection or --tag",
        2,
      )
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
    if row.write_result is Some(Created(_, _) | Updated(_, _)) {
      written += 1
    }
    value
  })
  let format = match result.format {
    DoiList => "doi"
    CslJson => "csljson"
    ZoteroJson => "zotero"
  }
  let meta : Map[String, Json] = {
    "schema_version": 1,
    "dry_run": Json::boolean(dry_run),
    "format": Json::string(format),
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
      "\{label}; library: \{safe_name}; written: \{written}; format: \{format}\n",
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
  if entry.ignored_service_metadata {
    data["warnings"] = Json::array([Json::string("ignored_service_metadata")])
  }
  if entry.resolution_source is Some(source) {
    data["source"] = Json::string(source.host())
  }
  if entry.resolution_failure is Some(failure) {
    if failure.http_status is Some(status) {
      data["http_status"] = Json::number(status.to_double())
    }
    data["resolution_reason"] = Json::string(
      match failure.reason {
        InvalidInput => "invalid_input"
        UnsafeDoiPath => "unsafe_doi_path"
        HttpStatus => "http_status"
        Cooldown => "cooldown"
        UnsupportedService => "unsupported_service"
        UntrustedRedirect => "untrusted_redirect"
        RedirectLoop => "redirect_loop"
        RedirectLimit => "redirect_limit"
        InvalidCsl => "invalid_csl"
        InvalidRecordDoi => "invalid_record_doi"
        DoiConflict => "doi_conflict"
        InvalidMediaType => "invalid_media_type"
        BodyTooLarge => "body_too_large"
        Transport => "transport"
        InvalidHttpResponse => "invalid_http_response"
        Timeout => "timeout"
      },
    )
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
        DoiResolutionFailed => "doi_resolution_failed"
        UnstableDoi => "doi_storage_normalization"
        UncertainTagName => "tag_storage_normalization"
        UnsupportedType => "unsupported_type"
        UnmappedCslField => "unmapped_csl_field"
        IncompleteMetadata => "incomplete_metadata"
        ExactMatches => "ambiguous_exact_doi"
        MetadataMatches => "possible_metadata_duplicate"
        UnsafeExistingItem => "unsafe_existing_item"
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
  if dry_run && entry.action is Create && entry.write is Some(after) {
    data["after"] = after
  }
  if entry.addition is Some(addition) {
    data["original_version"] = import_number(addition.version.0)
    data["added_collections"] = Json::array(
      addition.collections.map(key => Json::string(key.0)),
    )
    data["added_tags"] = Json::array(addition.tags.map(Json::string))
  }
  if row.before_version is Some(version) {
    data["before_library_version"] = import_number(version.0)
  }
  if row.personal_user_id is Some(user) {
    data["user_id"] = import_number(user)
  }
  match row.check {
    Some(Current(version, matches, retained)) =>
      data["check"] = {
        "state": "current",
        "version": import_number(version.0),
        "memberships_match": matches,
        "retained_fields_match": retained,
      }
    Some(Absent) => data["check"] = { "state": "absent" }
    Some(CheckFailed(failure)) =>
      data["check"] = { "state": "failed", "reason": failure_label(failure).0 }
    _ => ()
  }
  let (status, incomplete) = match row.write_result {
    Some(Created(_, version)) => {
      data["version"] = import_number(version.0)
      ("created", false)
    }
    Some(Updated(_, version)) => {
      data["version"] = import_number(version.0)
      ("updated", false)
    }
    Some(Failed(code)) => {
      data["http_status"] = Json::number(code.to_double())
      ("failed", true)
    }
    Some(Rejected(failure)) => {
      data["reason"] = Json::string(failure_label(failure).0)
      if entry.action is AddToExisting && failure.http_status is Some(status) {
        data["http_status"] = Json::number(status.to_double())
      }
      ("failed", true)
    }
    Some(Unknown(evidence)) => {
      if evidence.server_id is Some(id) {
        data["server_id"] = Json::string(id.0)
      }
      data["reason"] = Json::string(failure_label(evidence.failure).0)
      if entry.action is AddToExisting &&
        evidence.failure.http_status is Some(status) {
        data["http_status"] = Json::number(status.to_double())
      }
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
        AddToExisting =>
          if dry_run {
            ("add_to_existing", false)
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
  if !dry_run && entry.action is AddToExisting {
    data["action"] = Json::string("add_to_existing")
  }
  data[if dry_run { "action" } else { "status" }] = Json::string(status)
  (Json::object(data), incomplete)
}
