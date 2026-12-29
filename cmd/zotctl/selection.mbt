///|
priv struct SelectionSource {
  server_id : String
  library : String
  user_id : Int64?
}

///|
async fn read_selection() -> (Array[String], SelectionSource?) {
  let bytes = @stdio.stdin.read_all() catch {
    _ => return export_error("IO_ERROR", "could not read selection", 1)
  }
  let text = @utf8.decode(bytes) catch {
    _ => return export_error("INVALID_INPUT", "invalid UTF-8", 2)
  }
  let (lines, source) = if text.trim().has_prefix("{") {
    let doc = @json.parse(text, reject_duplicate_keys=true) catch {
      _ => return export_error("INVALID_INPUT", "invalid selection", 2)
    }
    guard doc
      is {
        "data": Array(values),
        "meta": {
          "schema_version": 1,
          "server_id": String(id),
          "library": String(library),
          ..
        },
        ..
      } else {
      return export_error("INVALID_INPUT", "invalid selection", 2)
    }
    guard !id.trim().is_empty() else {
      return export_error("INVALID_INPUT", "missing server identity", 2)
    }
    let group_digits = library_group_digits(library) catch {
      _ => return export_error("INVALID_INPUT", "invalid library", 2)
    }
    let library = match group_digits {
      None => "personal"
      Some(digits) => "group:\{digits}"
    }
    let keys = []
    for v in values {
      guard v is String(key) else {
        return export_error("INVALID_INPUT", "invalid key type", 2)
      }
      keys.push(key)
    }
    (keys, Some({ server_id: id, library, user_id: None, }))
  } else {
    let lines = text
      .replace_all(old="\r\n", new="\n")
      .split("\n")
      .map(line => line.to_owned())
      .to_array()
    if text.has_suffix("\n") {
      ignore(lines.pop())
    }
    (lines, None)
  }
  let seen : Map[String, Bool] = Map([])
  let errors = []
  for index, key in lines {
    if seen.contains(key) {
      continue
    }
    seen[key] = true
    ignore(@sdk.ItemKey::parse(key)) catch {
      _ => errors.push("\{index} InvalidKey")
    }
  }
  if !errors.is_empty() {
    return export_error("INVALID_INPUT", errors.join("\n"), 2)
  }

  if lines.is_empty() {
    return export_error("INVALID_INPUT", "empty selection", 2)
  }
  (lines, source)
}

///|
fn selection_options(command : @clap.Command) -> @clap.Command {
  local_options(command)
  .arg(@clap.Arg::new("library").long("library"))
  .arg(
    @clap.Arg::new("keys")
    .long("keys")
    .conflicts_with("refs")
    .conflicts_with("json")
    .action(SetTrue)
    .help("Print one key per line"),
  )
  .arg(
    @clap.Arg::new("refs")
    .long("refs")
    .conflicts_with("json")
    .action(SetTrue)
    .help("Print a selection with server and library identity"),
  )
}

///|
async fn print_warnings(
  options : @clap.ArgMatches,
  warnings : Array[String],
) -> Unit {
  if options.get_flag("quiet") || options.get_flag("json") {
    return
  }
  for warning in warnings {
    @stdio.stderr.text.write(warning + "\n")
  }
}

///|
fn selecting(options : @clap.ArgMatches) -> Bool {
  options.get_flag("keys") || options.get_flag("refs")
}

///|
async fn[T] report_refs_account_mismatch() -> T {
  report(
    false, "LIBRARY_MISMATCH", "Selection spans different personal accounts", 2,
  )
}

///|
async fn print_selection(
  options : @clap.ArgMatches,
  id : @sdk.ServerId,
  keys : Array[String],
  library~ : String = "personal",
  user_id? : Int64,
) -> Unit {
  if options.get_flag("refs") {
    let meta : Map[String, Json] = {
      "server_id": id.0,
      "schema_version": 1,
      "library": library,
    }
    if !keys.is_empty() && user_id is Some(user) {
      meta["user_id"] = Json::number(user.to_double(), repr=user.to_string())
    }
    let doc : Json = {
      "data": Json::array(keys.map(Json::string)),
      "meta": Json::object(meta),
    }
    @stdio.stdout.text.write(doc.stringify() + "\n")
  } else if !keys.is_empty() {
    @stdio.stdout.text.write(keys.join("\n") + "\n")
  }
}
