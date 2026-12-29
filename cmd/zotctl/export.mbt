///|
fn export_command() -> @clap.Command {
  connection_options(
    @clap.Command::new("export").about(
      "Export selected records as native BibTeX. Select personal (default) or group:<id> with --library, ZOTCTL_LIBRARY, or config library.",
    ),
  )
  .arg(
    @clap.Arg::new("stdin")
    .long("stdin")
    .conflicts_with("key")
    .action(SetTrue)
    .help(
      "Read refs with server and library identity, or one key per line in the receiving library without a source check",
    ),
  )
  .arg(@clap.Arg::new("library").long("library"))
  .arg(@clap.Arg::new("output").short('o').long("output"))
  .arg(
    @clap.Arg::new("format")
    .long("format")
    .help(
      "Override .bib (bibtex) or .json (zotero) inference; only bibtex is available",
    ),
  )
  .arg(@clap.Arg::new("key").index(1).num_args(@clap.ValueRange::at_least(1)))
}

///|
async fn[T] export_error(code : String, message : String, exit : Int32) -> T {
  report(false, code, code + ": " + message, exit)
}

///|
async fn matches_config(output : String, config : String) -> Bool {
  let out = @path.Path(output)
  let selected = @path.Path(config)
  if out.resolve() == selected.resolve() {
    return true
  }
  if @fs.exists(config) {
    return @fs.exists(output) && @fs.realpath(output) == @fs.realpath(config)
  }
  // A default file can be absent even when its directory has aliases.
  let parent = selected.dirname().to_string()
  if !@fs.exists(parent) {
    return false
  }
  let actual = out.dirname().to_string()
  if !@fs.exists(actual) || @fs.realpath(actual) != @fs.realpath(parent) {
    return false
  }
  match @directories.platform() {
    Windows | Darwin =>
      out.basename().to_owned().to_lower() ==
      selected.basename().to_owned().to_lower()
    _ => out.basename() == selected.basename()
  }
}

///|
async fn run_export(options : @clap.ArgMatches) -> Unit {
  let (keys, source) = if options.get_flag("stdin") {
    read_selection()
  } else {
    (options.get_many("key").unwrap_or([]), None)
  }
  if keys.is_empty() ||
    options.get_one("format").unwrap_or("bibtex") != "bibtex" ||
    options.get_one("output") is Some("") {
    return export_error(
      "INVALID_INPUT", "expected keys, BibTeX and a non-empty output path", 2,
    )
  }
  let values = request_item_settings(options)
  let client = request_client(values)
  let (items, library) = item_target(values, client~)
  if source is Some(origin) && origin.library != library {
    return export_error(
      "LIBRARY_MISMATCH", "selection belongs to another library", 2,
    )
  }
  let format = values["export.format"]
  let name = options.get_one("output").unwrap_or("").to_lower()
  let selected = if format.source == "cli" {
    format.value
  } else if name.has_suffix(".bib") {
    "bibtex"
  } else if name.has_suffix(".json") {
    "zotero"
  } else {
    format.value
  }
  if selected != "bibtex" {
    return export_error(
      "INVALID_INPUT",
      "unsupported export format: " + selected,
      2,
    )
  }
  if options.get_one("output") is Some(output) {
    let conflict = matches_config(output, config_path(options)) catch {
      _ => return export_error("IO_ERROR", "cannot check output path", 1)
    }
    if conflict {
      return export_error(
        "INVALID_INPUT", "output conflicts with configuration", 2,
      )
    }
  }
  if source is Some(origin) {
    let info = client.server_info() catch {
      @sdk.ClientError(f) =>
        return report_failure(false, f, include_code_and_status=true)
      e => raise e
    }
    if info.server_id.0 != origin.server_id {
      return export_error(
        "INSTANCE_CHANGED", "selection belongs to another instance", 4,
      )
    }
  }
  let text = items.export_keys(keys, BibTeX) catch {
    @sdk.ExportInputError(_, issues) => {
      let lines = issues.map(issue => {
        let reason = match issue.reason {
          InvalidKey => "InvalidKey"
          Missing => "Missing"
          NotBibliography => "NotBibliography"
        }
        "\{issue.index} \{cell(issue.key)} \{reason}"
      })
      return export_error(
        "INVALID_INPUT",
        "invalid export selection\n" + lines.join("\n"),
        2,
      )
    }
    @sdk.ClientError(f) =>
      return report_failure(false, f, include_code_and_status=true)
    @sdk.ExportValidationError(_, status, _) =>
      return export_error(
        "EXPORT_VALIDATION_FAILED",
        "invalid BibTeX (HTTP \{status})",
        1,
      )
    e => raise e
  }
  try {
    if options.get_one("output") is Some(path) {
      replace_output(path, text)
    } else {
      @stdio.stdout.text.write(text)
    }
  } catch {
    _ => export_error("IO_ERROR", "could not write export", 1)
  }
}

///|
// 0 means no file was created; -1 means we own an incomplete file.
// (The async File.close API does not return OS close failures.)
#borrow(path, data)
extern "c" fn stage_file(path : Bytes, data : Bytes) -> Int32 = "zotctl_stage_file"

///|
async fn replace_output(path : String, text : String) -> Unit {
  let tmp = path + ".zotctl.tmp"
  let result = stage_file(@utf8.encode(tmp), @utf8.encode(text))
  guard result != 0 else { fail("cannot create temporary file") }
  errdefer @fs.remove(tmp, allow_missing=true)
  guard result == 1 else { fail("cannot finish temporary file") }
  @fs.rename(tmp, path, replace=true)
}
