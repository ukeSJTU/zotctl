///|
fn schema_command() -> @clap.Command {
  @clap.Command::new("schema")
  .about("Inspect the global Zotero schema")
  .subcommand_required(true)
  .subcommand(
    local_options(
      @clap.Command::new("get").about("Read the complete global schema"),
    ),
  )
  .subcommand(
    local_options(
      @clap.Command::new("types").about("List supported item types"),
    ),
  )
  .subcommand(
    local_options(
      @clap.Command::new("fields")
      .about("List item fields")
      .arg(schema_type_arg()),
    ),
  )
  .subcommand(
    local_options(
      @clap.Command::new("creator-types")
      .about("List creator roles for an item type")
      .arg(schema_type_arg().required(true)),
    ),
  )
  .subcommand(
    local_options(
      @clap.Command::new("creator-fields").about("List creator name fields"),
    ),
  )
}

///|
fn schema_type_arg() -> @clap.Arg {
  @clap.Arg::new("type")
  .long("type")
  .value_name("TYPE")
  .help("Item type protocol name")
}

///|
fn schema_envelope(
  data : Json,
  server_id : @sdk.ServerId,
  version : Int32,
) -> Json {
  {
    "data": data,
    "meta": {
      "schema_version": 1,
      "server_id": server_id.0,
      "zotero_schema_version": version,
    },
  }
}

///|
async fn run_schema(options : @clap.ArgMatches) -> Unit {
  let json = options.get_flag("json")
  let schema = request_client(request_settings(options)).schema() catch {
    @sdk.ClientError(f) => return report_failure(json, f)
    e => raise e
  }
  let result : Json = if json {
    schema_envelope(schema.raw, schema.server_id, schema.zotero_schema_version)
  } else {
    schema.raw
  }
  @stdio.stdout.text.write(result.stringify() + "\n")
}

///|
async fn run_schema_catalog(
  action : String,
  options : @clap.ArgMatches,
) -> Unit {
  let json = options.get_flag("json")
  let catalog = request_client(request_settings(options)).schema_catalog()
  let (result, name_key) = try {
    match action {
      "types" => (catalog.item_types(), "itemType")
      "fields" => {
        let fields = match options.get_one("type") {
          Some(name) => catalog.fields_for_type(name)
          None => catalog.item_fields()
        }
        (fields, "field")
      }
      "creator-types" =>
        (
          catalog.creator_types_for_type(options.get_one("type").unwrap()),
          "creatorType",
        )
      "creator-fields" => (catalog.creator_fields(), "field")
      _ => abort("unrecognized schema catalog command")
    }
  } catch {
    @sdk.ClientError(f) => return report_failure(json, f)
    e => raise e
  }
  if !json {
    for row in result.entries {
      @stdio.stdout.text.write("\{row.name}\t\{row.localized}\n")
    }
    return
  }
  let data = Json::array(
    result.entries.map(row => {
      Json::object(
        Map::from_array([
          (name_key, Json::string(row.name)),
          ("localized", Json::string(row.localized)),
        ]),
      )
    }),
  )
  let doc = schema_envelope(
    data,
    result.server_id,
    result.zotero_schema_version,
  )
  @stdio.stdout.text.write(doc.stringify() + "\n")
}
