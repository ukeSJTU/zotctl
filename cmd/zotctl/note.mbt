///|
/// Avoid echoing a note or path in parser diagnostics.
fn note_usage(args : Array[String]) -> String? {
  let mut skip = false
  let mut note = false
  let mut action = ""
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
      if note {
        action = arg
        break
      }
      if arg != "note" {
        return None
      }
      note = true
    }
  }
  if !note {
    return None
  }
  Some(
    match action {
      "update" | "append" =>
        "Usage: zotctl note \{action} KEY [--dry-run] [--library personal|group:<id>] (--text VALUE | --file PATH | --stdin) [--format text|html]\n"
      "create" =>
        "Usage: zotctl note create [--dry-run] [--library personal|group:<id>] (--text VALUE | --file PATH | --stdin) [--parent KEY] [--format text|html]\n"
      "trash" =>
        "Usage: zotctl note trash (KEY... | --stdin) [--dry-run] [--library TARGET] [--json]\n"
      "list" => "Usage: zotctl note list [--parent KEY] [OPTIONS]\n"
      "get" => "Usage: zotctl note get KEY [OPTIONS]\n"
      _ => "Usage: zotctl note <COMMAND>\n"
    },
  )
}

///|
fn note_command() -> @clap.Command {
  @clap.Command::new("note")
  .about("Create, replace, append to, or preview notes")
  .subcommand_required(true)
  .subcommand(trash_write_command(false, "notes"))
  .subcommand(reading_get_command("Read a stored note by key"))
  .subcommand(
    reading_list_options(
      @clap.Command::new("list").about("List notes in the selected library"),
    ).arg(
      @clap.Arg::new("parent")
      .long("parent")
      .value_name("KEY")
      .help("Only direct notes of this bibliographic item"),
    ),
  )
  .subcommand(
    note_body_options(
      @clap.Command::new("create").about(
        "Omitting --dry-run writes without confirmation to the selected library, including a group selected by environment or config. Permission does not prove the library is writable. Group notes are shared and may sync. On WRITE_UNKNOWN, do not retry blindly. Use only a trusted endpoint. Use --stdin for sensitive notes; arguments may appear in process lists.",
      ),
    ).arg(@clap.Arg::new("parent").long("parent")),
  )
  .subcommand(
    note_body_options(
      @clap.Command::new("update").about(
        "Replace the body of an existing note. Omitting --dry-run submits changes without confirmation, including to a group selected by environment or config even without --library. Group notes are shared and may sync. When there is no change, no permission is needed. A preview does not reserve the observed version across calls. On VERSION_CONFLICT or WRITE_UNKNOWN, compare current state before deciding; do not retry blindly. Missing can mean either the group or note is missing; it does not prove deletion. Use only a trusted endpoint. The preview contains sensitive bodies and unsanitized old HTML. Use --stdin for sensitive input; arguments may appear in process lists.",
      ),
    ).arg(note_key_option()),
  )
  .subcommand(
    note_body_options(
      @clap.Command::new("append").about(
        "Append to an existing note without changing its parent. Use --dry-run to preview the full result; only a limited subset of balanced HTML is supported. There is no deduplication. Omitting --dry-run writes without confirmation, including to a group selected by environment or config. Group notes are shared and may sync. A preview does not reserve the version across calls. On VERSION_CONFLICT or WRITE_UNKNOWN, check current state; do not append again blindly. Use only a trusted endpoint. Preview bodies are sensitive and unsanitized. Use --stdin for sensitive input; arguments may appear in process lists.",
      ),
    ).arg(note_key_option()),
  )
}

///|
fn note_key_option() -> @clap.Arg {
  @clap.Arg::new("key")
  .index(1)
  .required(true)
  .value_name("KEY")
  .help("Key of the existing note; its parent is not changed")
}

///|
fn note_body_options(command : @clap.Command) -> @clap.Command {
  local_options(command)
  .arg(@clap.Arg::new("dry-run").long("dry-run").action(SetTrue))
  .arg(
    @clap.Arg::new("library")
    .long("library")
    .help(
      "Select personal (default) or group:<id>. Precedence: --library, ZOTCTL_LIBRARY, then config library.",
    ),
  )
  .arg(
    @clap.Arg::new("text")
    .long("text")
    .help("Read the note body from an argument"),
  )
  .arg(
    @clap.Arg::new("file").long("file").help("Read the note body from a file"),
  )
  .arg(
    @clap.Arg::new("stdin")
    .long("stdin")
    .action(SetTrue)
    .help("Read the note body from standard input"),
  )
  .arg(
    @clap.Arg::new("format")
    .long("format")
    .help("text or trusted html (default for .html and .htm files)"),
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
extern "c" fn read_regular_file(path : Bytes) -> Bytes = "zotctl_read_note"

///|
async fn note_source(options : @clap.ArgMatches) -> (String?, String?, String?) {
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
  (text, file, format)
}

///|
async fn read_note_body(
  source : (String?, String?, String?),
  json : Bool,
) -> @sdk.NoteBody {
  let (text, file, format) = source
  let value = if text is Some(value) {
    value
  } else {
    let bytes = try {
      if file is Some(path) {
        let packet = read_regular_file(@utf8.encode(path))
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
  if html {
    Html(value)
  } else {
    Text(value)
  }
}

///|
async fn run_note_create(options : @clap.ArgMatches) -> Unit {
  let json = options.get_flag("json")
  let source = note_source(options)
  let parent = options.get_one("parent").map(s => @sdk.ItemKey::parse(s)) catch {
      _ => return report(json, "INVALID_INPUT", "Invalid parent key", 2)
    }
  let body = read_note_body(source, json)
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
  print_create_preview(plan, json)
}

///|
priv enum NoteEditAction {
  Update
  Append
}

///|
fn NoteEditAction::name(self : NoteEditAction) -> String {
  match self {
    Update => "update"
    Append => "append"
  }
}

///|
async fn run_note_edit(
  options : @clap.ArgMatches,
  action : NoteEditAction,
) -> Unit {
  let json = options.get_flag("json")
  let key = @sdk.ItemKey::parse(options.get_one("key").unwrap()) catch {
    _ => return report(json, "INVALID_INPUT", "Invalid note key", 2)
  }
  let body = read_note_body(note_source(options), json)
  // Reject invalid input before opening the configuration; the SDK renders it.
  let content = match body {
    Text(value) | Html(value) => value
  }
  guard !content.contains("\u0000") &&
    content.iter().any(c => !c.is_whitespace()) else {
    return report(json, "INVALID_INPUT", "Invalid note body", 2)
  }
  let values = request_item_settings(options)
  let client = request_client(values)
  let (target, library) = item_library(values, client)
  let notes = target.notes()
  let plan = try {
    match action {
      Update => notes.preview_update(key, body)
      Append => notes.preview_append(key, body)
    }
  } catch {
    @sdk.ClientError(f) => return report_note_update_failure(json, f, library)
    e => raise e
  }
  if !options.get_flag("dry-run") {
    if !plan.changed {
      return print_note_edit(plan, None, json, action)
    }
    return submit_note_update(client, notes, plan, options, action)
  }
  let data : Json = {
    "action": action.name(),
    "key": plan.key.0,
    "parent": match plan.parent {
      Some(k) => Json::string(k.0)
      None => null
    },
    "version": note_version_json(plan.version),
    "before": plan.before,
    "after": plan.after,
    "changed": plan.changed,
  }
  print_note_preview(
    data,
    plan.server_id,
    plan.library,
    description=action.name() + " note",
    json~,
    escape_bidi=true,
  )
}

///|
fn note_version_json(version : @sdk.ObjectVersion) -> Json {
  Json::number(version.0.to_double(), repr=version.0.to_string())
}

///|
async fn print_note_edit(
  plan : @sdk.NoteUpdatePreview,
  version : @sdk.ObjectVersion?,
  json : Bool,
  action : NoteEditAction,
  storage? : String,
) -> Unit {
  let library = note_library_name(plan.library)
  let status = if version is Some(_) { "updated" } else { "unchanged" }
  let output = if json {
    let meta : Map[String, Json] = {
      "schema_version": 1,
      "server_id": plan.server_id.0,
      "library": library,
    }
    if storage is Some(state) {
      meta["storage"] = Json::string(state)
    }
    let result : Json = {
      "data": {
        "action": action.name(),
        "key": plan.key.0,
        "status": status,
        "original_version": note_version_json(plan.version),
        "version": version.map(note_version_json).unwrap_or(null),
      },
      "meta": Json::object(meta),
    }
    result.stringify()
  } else {
    let new_version = version.map(v => "; new version: \{v.0}").unwrap_or("")
    let credential = storage.map(s => "; credential: \{s}").unwrap_or("")
    let subject = if action is Append { "Note append" } else { "Note" }
    "\{subject} \{plan.key.0} \{status} in \{library}; original version: \{plan.version.0}\{new_version}\{credential}"
  }
  @stdio.stdout.text.write(output + "\n")
}

///|
fn terminal_json(value : Json, escape_bidi~ : Bool = false) -> String {
  let out = StringBuilder()
  for c in value.stringify() {
    if c is ('\u007f'..<='\u009f' | '\u2028' | '\u2029') ||
      (
        escape_bidi &&
        c
        is ('\u061c'
        | '\u200e'
        | '\u200f'
        | '\u202a'..<='\u202e'
        | '\u2066'..<='\u2069')
      ) {
      let code = c.to_int()
      out.write_string(
        "\\u" + (code >> 8).to_byte().to_hex() + code.to_byte().to_hex(),
      )
    } else {
      out.write_char(c)
    }
  }
  out.to_string()
}

///|
async fn print_create_preview(plan : @sdk.CreatePreview, json : Bool) -> Unit {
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
  let kind = if plan.parent is None { "standalone" } else { "child" }
  print_note_preview(
    data,
    plan.server_id,
    plan.library,
    description="create " + kind + " note",
    json~,
  )
}

///|
async fn print_note_preview(
  data : Json,
  server_id : @sdk.ServerId,
  library : @sdk.LibraryId,
  description~ : String,
  json~ : Bool,
  escape_bidi~ : Bool = false,
  escape_json~ : Bool = false,
) -> Unit {
  let result : Json = {
    "data": data,
    "meta": {
      "schema_version": 1,
      "dry_run": true,
      "server_id": server_id.0,
      "library": note_library_name(library),
    },
  }
  let output = if json {
    if escape_json {
      terminal_json(result, escape_bidi~)
    } else {
      result.stringify()
    }
  } else {
    "Dry run: " + description + " " + terminal_json(result, escape_bidi~)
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
