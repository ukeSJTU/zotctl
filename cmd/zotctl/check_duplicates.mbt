///|
fn check_usage(args : Array[String]) -> String? {
  for i = 1; i < args.length(); {
    match args[i] {
      "--config" => continue i + 2
      "--" => break None
      arg if arg.has_prefix("-") => continue i + 1
      "check" =>
        break Some(
          "Usage: zotctl check duplicates [OPTIONS]; see zotctl check duplicates --help\n",
        )
      _ => break None
    }
  } nobreak {
    None
  }
}

///|
fn check_command() -> @clap.Command {
  @clap.Command::new("check")
  .about("Check the selected Zotero library")
  .subcommand_required(true)
  .subcommand(
    selection_options(
      @clap.Command::new("duplicates").about(
        "Find exact DOI duplicates and metadata candidates across the selected library. No edits are made. Select personal (default) or group:<id> with --library, ZOTCTL_LIBRARY, or config library.",
      ),
    ).arg(
      @clap.Arg::new("strict")
      .long("strict")
      .action(SetTrue)
      .help(
        "Exit 6 when duplicates or candidates are found, without changing output",
      ),
    ),
  )
}

///|
fn duplicate_reason(kind : @duplicates.MatchKind) -> String {
  match kind {
    ExactDoi => "exact DOI"
    MetadataCandidate => "metadata candidate"
  }
}

///|
async fn run_check_duplicates(options : @clap.ArgMatches) -> Bool {
  let json = options.get_flag("json")
  let values = request_item_settings(options)
  let (selected, library) = item_library(values, request_client(values))
  let result = @duplicates.check_library(selected) catch {
    @sdk.ClientError(f) => return report_failure(json, f, library~)
    e => raise e
  }
  if json {
    print_duplicates_json(result, library)
  } else if selecting(options) {
    print_selection(
      options,
      result.server_id,
      result.entries.map(entry => entry.key.0),
      library~,
      user_id?=result.user_id,
    )
  } else {
    let rows = [["Library", "Key", "Partner", "Evidence"]]
    for entry in result.entries {
      for partner in entry.partners {
        rows.push([
          library,
          entry.key.0,
          partner.key.0,
          duplicate_reason(partner.kind),
        ])
      }
    }
    @stdio.stdout.text.write(@tabular.Table::from_rows(rows).to_string() + "\n")
  }
  options.get_flag("strict") && !result.entries.is_empty()
}

///|
async fn print_duplicates_json(
  result : @duplicates.DuplicateReport,
  library : String,
) -> Unit {
  let meta : Map[String, Json] = {
    "schema_version": 1,
    "library": library,
    "server_id": result.server_id.0,
    "library_version": Json::number(
      result.version.0.to_double(),
      repr=result.version.0.to_string(),
    ),
  }
  if result.user_id is Some(user) {
    meta["user_id"] = Json::number(user.to_double(), repr=user.to_string())
  }
  let entries : Array[Json] = result.entries.map(entry => {
    let partners : Array[Json] = entry.partners.map(peer => {
      let kind = match peer.kind {
        ExactDoi => "exact_doi"
        MetadataCandidate => "metadata_candidate"
      }
      { "key": Json::string(peer.key.0), "kind": Json::string(kind) }
    })
    { "key": Json::string(entry.key.0), "partners": Json::array(partners) }
  })
  let doc : Json = { "data": Json::array(entries), "meta": Json::object(meta) }
  @stdio.stdout.text.write(doc.stringify() + "\n")
}
