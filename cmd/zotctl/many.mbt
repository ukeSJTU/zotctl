///|
fn lookup_result(
  result : @sdk.LookupResult,
) -> Result[@sdk.Item, (String, String)] {
  match result {
    Found(i) => Ok(i)
    InvalidKey => Err(("INVALID_INPUT", "Invalid item key"))
    Missing => Err(("ITEM_NOT_FOUND", "Item not found"))
  }
}

///|
fn lookup_json(entry : @sdk.Lookup) -> Json {
  let index = entry.index
  let key = entry.key
  match lookup_result(entry.result) {
    Ok(item) =>
      { "index": index, "key": key, "status": "Found", "item": item.raw }
    Err((code, message)) =>
      {
        "index": index,
        "key": key,
        "status": "Failed",
        "error": { "code": code, "message": message },
      }
  }
}

///|
async fn run_many(options : @clap.ArgMatches, keys : Array[String]) -> Unit {
  let json = options.get_flag("json")
  let r = configured_client(options).personal_library().items().get_many(keys) catch {
      @sdk.ClientError(f) => return report_failure(json, f)
      e => raise e
    }
  if !json {
    let rows = [["Index", "Key", "Status", "Title or error"]]
    for e in r.entries {
      let (status, detail) = match lookup_result(e.result) {
        Ok(i) => ("Found", raw_title(i))
        Err((code, _)) => ("Failed", code)
      }
      rows.push([e.index.to_string(), cell(e.key), status, cell(detail)])
    }
    for warning in r.warnings {
      @stdio.stderr.text.write(warning + "\n")
    }
    @stdio.stdout.text.write(@tabular.Table::from_rows(rows).to_string() + "\n")
  } else {
    let doc : Json = {
      "data": Json::array(r.entries.map(lookup_json)),
      "meta": {
        "library": "personal",
        "schema_version": 1,
        "warnings": Json::array(r.warnings.map(Json::string)),
        "server_id": match r.server_id {
          Some(id) => Json::string(id.0)
          None => Json::null()
        },
        "library_version": match r.version {
          Some(v) => Json::number(v.0.to_double(), repr=v.0.to_string())
          None => Json::null()
        },
      },
    }
    @stdio.stdout.text.write(doc.stringify() + "\n")
  }
  if r.entries.iter().any(e => !(e.result is Found(_))) {
    @env.exit(5)
  }
}
