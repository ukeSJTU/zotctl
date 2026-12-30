///|
const CHECK_USAGE = "Usage: zotctl check [duplicates|missing-doi|missing-attachment] [OPTIONS]; see zotctl check --help\n"

///|
fn check_has_parent_options(matches : @clap.ArgMatches) -> Bool {
  ["library", "type", "base-url", "timeout", "keys", "refs", "json", "strict"]
  .iter()
  .any(id => matches.value_source(id) is Some(CommandLine))
}

///|
fn check_usage(args : Array[String]) -> String? {
  for i = 1; i < args.length(); {
    match args[i] {
      "--config" => continue i + 2
      "--" => break None
      arg if arg.has_prefix("-") => continue i + 1
      "check" => break Some(CHECK_USAGE)
      _ => break None
    }
  } nobreak {
    None
  }
}

///|
fn check_options(command : @clap.Command) -> @clap.Command {
  selection_options(command)
  .arg(
    @clap.Arg::new("type")
    .long("type")
    .value_name("TYPE")
    .help("Check only this bibliographic item type (for example, book)"),
  )
  .arg(
    @clap.Arg::new("strict")
    .long("strict")
    .action(SetTrue)
    .help("Exit 6 when findings are present, without changing output"),
  )
}

///|
fn check_command() -> @clap.Command {
  check_options(
    @clap.Command::new("check").about(
      "Run all read-only checks in the selected Zotero library",
    ),
  )
  .subcommand(
    check_options(
      @clap.Command::new("duplicates").about(
        "Find exact DOI duplicates and metadata candidates across the selected library. No edits are made. Select personal (default) or group:<id> with --library, ZOTCTL_LIBRARY, or config library.",
      ),
    ),
  )
  .subcommand(
    check_options(
      @clap.Command::new("missing-doi").about(
        "Find bibliographies without an applicable DOI value in the selected library",
      ),
    ),
  )
  .subcommand(
    check_options(
      @clap.Command::new("missing-attachment").about(
        "Find bibliographies without a direct file attachment record; does not open files",
      ),
    ),
  )
}

///|
fn check_rule_name(rule : @duplicates.CheckRule) -> String {
  match rule {
    Duplicates => "duplicates"
    MissingDoi => "missing-doi"
    MissingAttachment => "missing-attachment"
  }
}

///|
async fn run_library_check(options : @clap.ArgMatches, action : String) -> Bool {
  let json = options.get_flag("json")
  let values = request_item_settings(options)
  let (selected, library) = item_library(values, request_client(values))
  let item_type = options.get_one("type")
  let result = try {
    match action {
      "check missing-doi" =>
        @duplicates.check_library_rules(
          selected,
          rules=[MissingDoi],
          item_type?,
        )
      "check missing-attachment" =>
        @duplicates.check_library_rules(
          selected,
          rules=[MissingAttachment],
          item_type?,
        )
      _ => @duplicates.check_library_rules(selected, item_type?)
    }
  } catch {
    @sdk.ClientError(f) => return report_failure(json, f, library~)
    e => raise e
  }
  let strict = options.get_flag("strict") && !result.entries.is_empty()
  if json {
    let meta = check_json_meta(
      result.server_id,
      result.version,
      library,
      result.user_id,
    )
    let entries : Array[Json] = result.entries.map(entry => {
      "key": Json::string(entry.key.0),
      "reasons": Json::array(
        entry.reasons.map(rule => Json::string(check_rule_name(rule))),
      ),
      "partners": check_json_partners(entry.partners),
    })
    let doc : Json = { "data": Json::array(entries), "meta": meta }
    @stdio.stdout.text.write(doc.stringify() + "\n")
    return strict
  }
  if selecting(options) {
    print_selection(
      options,
      result.server_id,
      result.entries.map(entry => entry.key.0),
      library~,
      user_id?=result.user_id,
    )
    return strict
  }
  let rows = [["Library", "Key", "Reasons", "Partners"]]
  for entry in result.entries {
    rows.push([
      library,
      entry.key.0,
      entry.reasons.map(check_rule_name).join(", "),
      entry.partners
      .map(peer => peer.key.0 + " (" + duplicate_reason(peer.kind) + ")")
      .join(", "),
    ])
  }
  @stdio.stdout.text.write(@tabular.Table::from_rows(rows).to_string() + "\n")
  strict
}

///|
fn check_json_meta(
  id : @sdk.ServerId,
  version : @sdk.LibraryVersion,
  library : String,
  user_id : Int64?,
) -> Json {
  let meta : Map[String, Json] = {
    "schema_version": 1,
    "library": library,
    "server_id": id.0,
    "library_version": Json::number(
      version.0.to_double(),
      repr=version.0.to_string(),
    ),
  }
  if user_id is Some(user) {
    meta["user_id"] = Json::number(user.to_double(), repr=user.to_string())
  }
  Json::object(meta)
}

///|
fn check_json_partners(partners : Array[@duplicates.DuplicatePartner]) -> Json {
  Json::array(
    partners.map(peer => {
      let kind = match peer.kind {
        ExactDoi => "exact_doi"
        MetadataCandidate => "metadata_candidate"
      }
      { "key": Json::string(peer.key.0), "kind": Json::string(kind) }
    }),
  )
}
