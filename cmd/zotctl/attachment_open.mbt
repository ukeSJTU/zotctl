///|
#borrow(path)
extern "c" fn launch_attachment(path : Bytes) -> Bool = "zotctl_launch_attachment"

///|
async fn run_attachment_open(
  item : @sdk.Item,
  attachments : @sdk.Attachments,
  library : String,
  json : Bool,
) -> Unit {
  let path = readable_attachment(item, attachments, pdf=true) catch {
    @sdk.ClientError(f) => return report_failure(json, f, library~)
    AttachmentFileError(error) =>
      return report_attachment_file(json, error, item, library)
    e => raise e
  }
  open_attachment(item, path, library, json)
}

///|
async fn open_attachment(
  item : @sdk.Item,
  path : String,
  library : String,
  json : Bool,
) -> Unit {
  guard launch_attachment(@utf8.encode(path)) else {
    return report_attachment_file(json, OpenFailed, item, library)
  }
  if !json {
    return @stdio.stdout.text.write("Opened PDF \{item.key.0} (\{library})\n")
  }
  print_attachment_json(item, library)
}

///|
fn parent_open_command() -> @clap.Command {
  attachment_key_command(
    "open", "Open the sole usable local PDF of a bibliographic item, or choose one direct member with --attachment",
  ).arg(@clap.Arg::new("attachment").long("attachment").value_name("KEY"))
}

///|
async fn run_parent_open(options : @clap.ArgMatches) -> Unit {
  let json = options.get_flag("json")
  let parent = parse_attachment_key(json, options.get_one("key").unwrap())
  let requested = if options.get_one("attachment") is Some(key) {
    Some(parse_attachment_key(json, key))
  } else {
    None
  }
  let values = request_item_settings(options)
  let (selected, library) = item_library(values, request_client(values))
  let attachments = selected.attachments()
  let members = attachments.list(parent, all=true) catch {
    @sdk.ClientError(f) => return report_failure(json, f, library~)
    e => raise e
  }
  if requested is Some(key) {
    for item in members.entries {
      if item.key.0 == key.0 {
        return run_attachment_open(item, attachments, library, json)
      }
    }
    return report(
      json,
      "INVALID_INPUT",
      "Attachment is not a direct member of the parent",
      2,
      details={ "library": library, "key": key.0, "parent_key": parent.0 },
    )
  }
  let candidates : Array[String] = []
  let mut first = None
  let reasons : Map[String, String] = Map([])
  for item in members.entries {
    let path = readable_attachment(item, attachments, pdf=true) catch {
      @sdk.ClientError(f) => return report_failure(json, f, library~)
      AttachmentFileError(InvalidFileUrl | FileIoError | OpenFailed as error) =>
        return report_attachment_file(json, error, item, library)
      AttachmentFileError(error) => {
        let (code, _, _) = attachment_file_label(error)
        reasons[item.key.0] = code
        continue
      }
      e => raise e
    }
    if first is None {
      first = Some((item, path))
    }
    candidates.push(item.key.0)
  }
  if candidates.length() > 1 {
    let message = "Multiple usable PDFs; use --attachment with one of: " +
      candidates.join(", ")
    return report(json, "MULTIPLE_PDFS", message, 2, details={
      "library": library,
      "key": parent.0,
      "candidates": Json::array(candidates.map(Json::string)),
    })
  }
  guard first is Some((item, path)) else {
    let message = if json || reasons.is_empty() {
      "No usable PDF"
    } else {
      "No usable PDF: " +
      reasons
      .iter()
      .map(pair => {
        let (key, reason) = pair
        "\{key}: " + reason
      })
      .to_array()
      .join(", ")
    }
    return report(json, "NO_USABLE_PDF", message, 1, details={
      "library": library,
      "key": parent.0,
      "reasons": Json::object(reasons.map((_, value) => Json::string(value))),
    })
  }
  open_attachment(item, path, library, json)
}
