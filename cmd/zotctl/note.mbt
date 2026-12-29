///|
/// Avoid echoing a note or path in parser diagnostics.
fn is_note_command(args : Array[String]) -> Bool {
  let mut skip = false
  for i in 1..<args.length() {
    if skip {
      skip = false
      continue
    }
    let arg = args[i]
    if arg == "--config" {
      skip = true
      continue
    }
    if !arg.has_prefix("-") {
      return arg == "note"
    }
  }
  false
}

///|
fn note_command() -> @clap.Command {
  @clap.Command::new("note")
  .about("Create or preview notes")
  .subcommand_required(true)
  .subcommand(
    local_options(
      @clap.Command::new("create").about(
        "Omitting --dry-run writes without confirmation to the selected library, including a group selected by environment or config. Permission does not prove the library is writable. Group notes are shared and may sync. On WRITE_UNKNOWN, do not retry blindly. Use only a trusted endpoint. Use --stdin for sensitive notes; arguments may appear in process lists.",
      ),
    )
    .arg(@clap.Arg::new("dry-run").long("dry-run").action(SetTrue))
    .arg(
      @clap.Arg::new("library")
      .long("library")
      .help(
        "Select personal (default) or group:<id>. Precedence: --library, ZOTCTL_LIBRARY, then config library.",
      ),
    )
    .arg(@clap.Arg::new("parent").long("parent"))
    .arg(@clap.Arg::new("text").long("text"))
    .arg(@clap.Arg::new("file").long("file"))
    .arg(@clap.Arg::new("stdin").long("stdin").action(SetTrue))
    .arg(
      @clap.Arg::new("format")
      .long("format")
      .help("text or trusted html (default for .html and .htm files)"),
    ),
  )
}

///|
// Native env.args() decodes POSIX byte arguments lossily. Check the same
// runtime array strictly before using any note argument. Windows uses UTF-16.
extern "C" fn raw_note_args() -> FixedArray[Bytes] = "moonbit_rt_get_cli_args"

///|
fn valid_note_args() -> Bool {
  if @directories.platform() is Windows {
    return true
  }
  let args = raw_note_args()
  for i in 1..<args.length() {
    ignore(@utf8.decode(args[i])) catch {
      _ => return false
    }
  }
  true
}

///|
#borrow(path)
extern "c" fn read_note_file(path : Bytes) -> Bytes = "zotctl_read_note"

///|
async fn run_note(options : @clap.ArgMatches) -> Unit {
  let json = options.get_flag("json")
  let text = options.get_one("text")
  let file = options.get_one("file")
  let stdin = options.get_flag("stdin")
  let format = options.get_one("format")
  guard valid_note_args() &&
    [text is Some(_), file is Some(_), stdin].filter(x => x).length() == 1 &&
    format is (None | Some("text" | "html")) else {
    return report(
      json, "INVALID_INPUT", "Use one note source and format text or html", 2,
    )
  }
  let parent = options.get_one("parent").map(s => @sdk.ItemKey::parse(s)) catch {
      _ => return report(json, "INVALID_INPUT", "Invalid parent key", 2)
    }
  let value = if text is Some(value) {
    value
  } else {
    let bytes = try {
      if file is Some(path) {
        let packet = read_note_file(@utf8.encode(path))
        guard !packet.is_empty() else { fail("not a readable regular file") }
        packet[1:].to_owned()
      } else {
        @stdio.stdin.read_all()
      }
    } catch {
      _ => return report(json, "IO_ERROR", "Cannot read note body", 1)
    }
    @utf8.decode(bytes) catch {
      _ => return report(json, "INVALID_INPUT", "Invalid UTF-8 note", 2)
    }
  }
  let name = file.unwrap_or("").to_lower()
  let html = format == Some("html") ||
    (format is None && (name.has_suffix(".html") || name.has_suffix(".htm")))
  let body : @sdk.NoteBody = if html { Html(value) } else { Text(value) }
  let draft = @sdk.NewItem::note(body, parent?) catch {
    _ => return report(json, "INVALID_INPUT", "Invalid note body", 2)
  }
  let dry_run = options.get_flag("dry-run")
  let values = request_item_settings(options)
  let client = request_client(values)
  let (items, library) = item_target(values, client~)
  let plan = items.preview_create(draft) catch {
    @sdk.ClientError(f) if f.reason is InputError =>
      return report(
        json,
        "INVALID_INPUT",
        "Choose a live bibliographic parent",
        2,
        status?=f.http_status,
      )
    @sdk.ClientError(f) => return report_failure(json, f, library~)
    e => raise e
  }
  if !dry_run {
    return submit_note(client, items, plan, draft, options)
  }
  print_preview(plan, json)
}

///|
fn terminal_json(value : Json) -> String {
  let out = StringBuilder()
  for c in value.stringify() {
    if c is ('\u007f'..<='\u009f') {
      out.write_string("\\u00" + c.to_int().to_byte().to_hex())
    } else if c == '\u2028' {
      out.write_string("\\u2028")
    } else if c == '\u2029' {
      out.write_string("\\u2029")
    } else {
      out.write_char(c)
    }
  }
  out.to_string()
}

///|
async fn print_preview(plan : @sdk.CreatePreview, json : Bool) -> Unit {
  let version : Json = match plan.parent_version {
    Some(v) => Json::number(v.0.to_double(), repr=v.0.to_string())
    None => null
  }
  let data : Json = {
    "action": "create",
    "before": null,
    "after": plan.after,
    "parent_version": version,
  }
  let result : Json = {
    "data": data,
    "meta": {
      "schema_version": 1,
      "dry_run": true,
      "server_id": plan.server_id.0,
      "library": note_library_name(plan.library),
    },
  }
  let kind = if plan.parent is None { "standalone" } else { "child" }
  let output = if json {
    result.stringify()
  } else {
    "Dry run: create " + kind + " note " + terminal_json(result)
  }
  @stdio.stdout.text.write(output + "\n")
}

///|
fn note_library_name(library : @sdk.LibraryId) -> String {
  match library {
    Personal => "personal"
    Group(id) => format_group_target(id)
  }
}
