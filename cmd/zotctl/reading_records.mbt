///|
fn reading_get_command(help : String) -> @clap.Command {
  local_options(
    @clap.Command::new("get")
    .about(help)
    .arg(@clap.Arg::new("key").index(1).required(true).value_name("KEY"))
    .arg(@clap.Arg::new("library").long("library")),
  )
}

///|
async fn parse_reading_key(value : String, json : Bool) -> @sdk.ItemKey {
  @sdk.ItemKey::parse(value) catch {
    _ => report(json, "INVALID_INPUT", "Invalid item key", 2)
  }
}

///|
fn reading_identity(
  item : @sdk.Item,
  parent : @sdk.ItemKey?,
  library : String,
) -> Map[String, Json] {
  {
    "key": Json::string(item.key.0),
    "library": Json::string(library),
    "version": note_version_json(item.version),
    "item_type": Json::string(item.item_type),
    "parent_key": match parent {
      Some(key) => Json::string(key.0)
      None => Json::null()
    },
  }
}

///|
fn reading_note_json(note : @sdk.NoteRecord, library : String) -> Json {
  let data = reading_identity(note.item, note.parent, library)
  data["note"] = Json::string(note.note)
  Json::object(data)
}

///|
async fn print_reading_detail(
  data : Json,
  item : @sdk.Item,
  library : String,
) -> Unit {
  let doc : Json = {
    "data": data,
    "meta": {
      "schema_version": 1,
      "library": library,
      "server_id": item.server_id.0,
    },
  }
  @stdio.stdout.text.write(doc.stringify() + "\n")
}

///|
async fn run_note_get(options : @clap.ArgMatches) -> Unit {
  let json = options.get_flag("json")
  let key = parse_reading_key(options.get_one("key").unwrap(), json)
  let values = request_item_settings(options)
  let (selected, library) = item_library(values, request_client(values))
  let note = selected.notes().get(key) catch {
      @sdk.ClientError(f) => return report_failure(json, f, library~)
      e => raise e
    }
  if json {
    return print_reading_detail(
      reading_note_json(note, library),
      note.item,
      library,
    )
  }
  let parent = note.parent.map(key => key.0).unwrap_or("-")
  @stdio.stdout.text.write(
    item_details(note.item, library) +
    "Parent: \{parent}\nNote: \{terminal_text(note.note)}\n",
  )
}

///|
fn annotation_usage(args : Array[String]) -> String? {
  for i = 1; i < args.length(); {
    match args[i] {
      "--config" => continue i + 2
      "--" => break None
      arg if arg.has_prefix("-") => continue i + 1
      "annotation" =>
        break Some("Usage: zotctl annotation <COMMAND> [OPTIONS]\n")
      _ => break None
    }
  } nobreak {
    None
  }
}

///|
fn annotation_command() -> @clap.Command {
  @clap.Command::new("annotation")
  .about("Inspect annotations in the selected Zotero library")
  .subcommand_required(true)
  .subcommand(reading_get_command("Read an annotation by key"))
  .subcommand(
    reading_list_options(
      @clap.Command::new("list").about(
        "Scan the selected library for annotations of an attachment",
      ),
    )
    .arg(
      @clap.Arg::new("attachment")
      .long("attachment")
      .required(true)
      .value_name("KEY"),
    )
    .arg(
      @clap.Arg::new("type")
      .long("type")
      .help("Match the annotation type exactly"),
    ),
  )
}

///|
fn annotation_fields(
  annotation : @sdk.AnnotationRecord,
) -> Array[(String, String, String?)] {
  [
    ("annotation_type", "Annotation type", Some(annotation.annotation_type)),
    ("annotation_text", "Text", annotation.annotation_text),
    ("annotation_comment", "Comment", annotation.annotation_comment),
    ("annotation_color", "Color", annotation.annotation_color),
    ("annotation_sort_index", "Sort index", annotation.annotation_sort_index),
    ("annotation_page_label", "Page label", annotation.annotation_page_label),
    ("annotation_position", "Position", annotation.annotation_position),
  ]
}

///|
fn reading_annotation_json(
  annotation : @sdk.AnnotationRecord,
  library : String,
) -> Json {
  let data = reading_identity(annotation.item, Some(annotation.parent), library)
  for (field, _, value) in annotation_fields(annotation) {
    data[field] = value.map(Json::string).unwrap_or(Json::null())
  }
  Json::object(data)
}

///|
async fn run_annotation_get(options : @clap.ArgMatches) -> Unit {
  let json = options.get_flag("json")
  let key = parse_reading_key(options.get_one("key").unwrap(), json)
  let values = request_item_settings(options)
  let (selected, library) = item_library(values, request_client(values))
  let annotation = selected.annotations().get(key) catch {
      @sdk.ClientError(f) => return report_failure(json, f, library~)
      e => raise e
    }
  if json {
    return print_reading_detail(
      reading_annotation_json(annotation, library),
      annotation.item,
      library,
    )
  }
  let out = StringBuilder()
  out.write_string(item_details(annotation.item, library))
  out.write_string("Attachment: \{annotation.parent.0}\n")
  for (_, label, value) in annotation_fields(annotation) {
    if value is Some(text) {
      out.write_string("\{label}: \{terminal_text(text)}\n")
    }
  }
  @stdio.stdout.text.write(out.to_string())
}

///|
fn reading_list_options(command : @clap.Command) -> @clap.Command {
  selection_options(command)
  .arg(
    @clap.Arg::new("all")
    .long("all")
    .action(SetTrue)
    .help("Return all matches; conflicts with explicit --start and --limit"),
  )
  .arg(@clap.Arg::new("start").long("start").value_name("OFFSET"))
  .arg(@clap.Arg::new("limit").long("limit").value_name("COUNT"))
}

///|
async fn reading_page_arguments(
  options : @clap.ArgMatches,
  configured_limit : String,
) -> (Int32?, Int32?) {
  let (start, limit, _) = list_page_arguments(options, configured_limit) catch {
    _ =>
      return report(
        options.get_flag("json"),
        "INVALID_INPUT",
        "Invalid pagination argument",
        2,
      )
  }
  (start, limit)
}

///|
fn reading_note_table(
  notes : Array[@sdk.NoteRecord],
  library : String,
) -> String {
  let rows = [["Library", "Key", "Version", "Parent"]]
  for note in notes {
    rows.push([
      library,
      note.item.key.0,
      note.item.version.0.to_string(),
      note.parent.map(key => key.0).unwrap_or("-"),
    ])
  }
  @tabular.Table::from_rows(rows).to_string() + "\n"
}

///|
async fn run_note_list(options : @clap.ArgMatches) -> Unit {
  let json = options.get_flag("json")
  let parent = match options.get_one("parent") {
    Some(key) => Some(parse_reading_key(key, json))
    None => None
  }
  let values = request_item_settings(options)
  let (start, limit) = reading_page_arguments(options, values["limit"].value)
  let (selected, library) = item_library(values, request_client(values))
  let page = selected
    .notes()
    .list(parent?, start?, limit?, all=options.get_flag("all")) catch {
      @sdk.ClientError(f) => return report_failure(json, f, library~)
      e => raise e
    }
  print_projected_page(
    page,
    options,
    entries => reading_note_table(entries, library),
    library,
    note => note.item.key.0,
    note => reading_note_json(note, library),
  )
}

///|
fn reading_annotation_table(
  records : Array[@sdk.AnnotationRecord],
  library : String,
) -> String {
  let rows = [["Library", "Key", "Version", "Attachment", "Type", "Page label"]]
  for annotation in records {
    rows.push([
      library,
      annotation.item.key.0,
      annotation.item.version.0.to_string(),
      annotation.parent.0,
      cell(annotation.annotation_type),
      annotation.annotation_page_label.map(cell).unwrap_or("-"),
    ])
  }
  @tabular.Table::from_rows(rows).to_string() + "\n"
}

///|
async fn run_annotation_list(options : @clap.ArgMatches) -> Unit {
  let json = options.get_flag("json")
  let attachment = parse_reading_key(
    options.get_one("attachment").unwrap(),
    json,
  )
  let values = request_item_settings(options)
  let (start, limit) = reading_page_arguments(options, values["limit"].value)
  let (selected, library) = item_library(values, request_client(values))
  let page = selected
    .annotations()
    .list(
      attachment,
      annotation_type?=options.get_one("type"),
      start?,
      limit?,
      all=options.get_flag("all"),
    ) catch {
      @sdk.ClientError(f) => return report_failure(json, f, library~)
      e => raise e
    }
  print_projected_page(
    page,
    options,
    entries => reading_annotation_table(entries, library),
    library,
    annotation => annotation.item.key.0,
    annotation => reading_annotation_json(annotation, library),
  )
}
