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
  let result = @duplicates.check_library_rules(
    selected,
    rules=[Duplicates],
    item_type?=options.get_one("type"),
  ) catch {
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
  result : @duplicates.CheckReport,
  library : String,
) -> Unit {
  let meta = check_json_meta(
    result.server_id,
    result.version,
    library,
    result.user_id,
  )
  let entries : Array[Json] = result.entries.map(entry => {
    "key": Json::string(entry.key.0),
    "partners": check_json_partners(entry.partners),
  })
  let doc : Json = { "data": Json::array(entries), "meta": meta }
  @stdio.stdout.text.write(doc.stringify() + "\n")
}
