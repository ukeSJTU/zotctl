///|
fn export_command() -> @clap.Command {
  connection_options(
    @clap.Command::new("export").about(
      "Export selected personal library records as native BibTeX",
    ),
  )
  .arg(@clap.Arg::new("output").short('o').long("output"))
  .arg(@clap.Arg::new("format").long("format"))
  .arg(@clap.Arg::new("key").index(1).num_args(@clap.ValueRange::at_least(1)))
}

///|
async fn[T] export_error(code : String, message : String, exit : Int32) -> T {
  report(false, code, code + ": " + message, exit)
}

///|
async fn run_export(options : @clap.ArgMatches) -> Unit {
  let keys = options.get_many("key").unwrap_or([])
  if keys.is_empty() ||
    options.get_one("format").unwrap_or("bibtex") != "bibtex" ||
    options.get_one("output") is Some("") {
    return export_error(
      "INVALID_INPUT", "expected keys, BibTeX and a non-empty output path", 2,
    )
  }
  let client = client_from_options(options) catch {
    _ => return export_error("INVALID_CONFIG", "invalid URL or timeout", 2)
  }
  let text = client.personal_library().items().export_keys(keys, BibTeX) catch {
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
