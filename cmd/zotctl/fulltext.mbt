///|
fn fulltext_command() -> @clap.Command {
  @clap.Command::new("fulltext")
  .about("Read indexed Zotero attachment text")
  .subcommand_required(true)
  .subcommand(
    local_options(
      @clap.Command::new("get")
      .about("Read cached text from an attachment in the selected library")
      .arg(@clap.Arg::new("key").index(1).required(true).value_name("KEY"))
      .arg(@clap.Arg::new("library").long("library"))
      .arg(
        @clap.Arg::new("offset")
        .long("offset")
        .value_name("N")
        .help("Zero-based Unicode scalar offset (default: 0)"),
      )
      .arg(
        @clap.Arg::new("length")
        .long("length")
        .value_name("N")
        .help("Maximum Unicode scalars to return (default: remaining text)"),
      ),
    ),
  )
}

///|
async fn run_fulltext_get(options : @clap.ArgMatches) -> Unit {
  let json = options.get_flag("json")
  let key = parse_reading_key(options.get_one("key").unwrap(), json)
  let (offset, length) = (number(options, "offset"), number(options, "length")) catch {
    _ => return report(json, "INVALID_INPUT", "Invalid fulltext range", 2)
  }
  let values = request_item_settings(options)
  let (selected, library) = item_library(values, request_client(values))
  let result = selected.fulltext().get(key, offset?, length?) catch {
      @sdk.ClientError(f) =>
        return report_failure(json, f, include_code_and_status=true, library~)
      e => raise e
    }
  match result {
    Read(text) =>
      if json {
        print_fulltext_json(text, library)
      } else {
        print_fulltext_text(text, library)
      }
    Unavailable(missing) => {
      let reason = match missing.reason {
        CacheMiss => "CACHE_MISS"
        NotApplicable => "NOT_APPLICABLE"
        Unavailable => "UNAVAILABLE"
      }
      report(
        json,
        "FULLTEXT_UNAVAILABLE",
        "FULLTEXT_UNAVAILABLE: Indexed text unavailable (HTTP \{missing.http_status}; \{reason})",
        1,
        status=missing.http_status,
        details={ "library": library, "key": missing.key.0, "reason": reason },
      )
    }
  }
}

///|
fn fulltext_int_json(value : Int64) -> Json {
  Json::number(value.to_double(), repr=value.to_string())
}

///|
async fn print_fulltext_json(
  text : @sdk.FulltextContent,
  library : String,
) -> Unit {
  let doc : Json = {
    "data": Json::object(fulltext_fields(text)),
    "meta": {
      "schema_version": 1,
      "library": library,
      "server_id": text.server_id.0,
      "key": text.key.0,
      "object_version": fulltext_int_json(text.object_version.0),
      "fulltext_version": fulltext_int_json(text.fulltext_version.0),
    },
  }
  @stdio.stdout.text.write(doc.stringify() + "\n")
}

///|
fn fulltext_fields(text : @sdk.FulltextContent) -> Map[String, Json] {
  {
    "content": Json::string(text.content),
    "indexed_pages": text.indexed_pages
    .map(fulltext_int_json)
    .unwrap_or(Json::null()),
    "total_pages": text.total_pages
    .map(fulltext_int_json)
    .unwrap_or(Json::null()),
    "indexed_chars": text.indexed_chars
    .map(fulltext_int_json)
    .unwrap_or(Json::null()),
    "total_chars": text.total_chars
    .map(fulltext_int_json)
    .unwrap_or(Json::null()),
    "total_scalars": Json::number(text.total_scalars.to_double()),
    "offset": Json::number(text.offset.to_double()),
    "length": Json::number(text.length.to_double()),
    "next_offset": match text.next_offset {
      Some(offset) => Json::number(offset.to_double())
      None => Json::null()
    },
  }
}

///|
fn fulltext_statistics(text : @sdk.FulltextContent) -> Array[(String, Int64?)] {
  [
    ("Indexed pages", text.indexed_pages),
    ("Total pages", text.total_pages),
    ("Indexed characters", text.indexed_chars),
    ("Total characters", text.total_chars),
  ]
}

///|
async fn print_fulltext_text(
  text : @sdk.FulltextContent,
  library : String,
) -> Unit {
  let out = StringBuilder()
  out.write_string(
    "Library: \{library}\nKey: \{text.key.0}\nObject version: \{text.object_version.0}\nFulltext version: \{text.fulltext_version.0}\n",
  )
  for (label, value) in fulltext_statistics(text) {
    let value = value.map(n => n.to_string()).unwrap_or("-")
    out.write_string("\{label}: \{value}\n")
  }
  let next = text.next_offset.map(n => n.to_string()).unwrap_or("-")
  out.write_string(
    "Scalars: \{text.total_scalars}\nOffset: \{text.offset}\nLength: \{text.length}\nNext offset: \{next}\n\n",
  )
  out.write_string(terminal_text(text.content, preserve_layout=true))
  @stdio.stdout.text.write(out.to_string() + "\n")
}
