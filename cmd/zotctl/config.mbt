///|
fn config_command() -> @clap.Command {
  @clap.Command::new("config")
  .about("Inspect user configuration")
  .subcommand_required(true)
  .subcommand(edit_command("unset"))
  .subcommand(
    edit_command("set").arg(@clap.Arg::new("value").index(2).required(true)),
  )
  .subcommand(
    setting_options(
      @clap.Command::new("get")
      .about("Inspect one field")
      .arg(@clap.Arg::new("field").index(1).required(true)),
    ),
  )
  .subcommand(
    setting_options(
      @clap.Command::new("list").about("Show effective values and sources"),
    ),
  )
  .subcommand(
    @clap.Command::new("path")
    .about("Show the selected configuration path")
    .arg(@clap.Arg::new("json").long("json").action(SetTrue)),
  )
}

///|
fn edit_command(name : String) -> @clap.Command {
  @clap.Command::new(name)
  .about("Update the selected configuration file")
  .arg(@clap.Arg::new("field").index(1).required(true))
  .arg(@clap.Arg::new("json").long("json").action(SetTrue))
}

///|
fn setting_options(command : @clap.Command) -> @clap.Command {
  let mut cmd = command.arg(@clap.Arg::new("json").long("json").action(SetTrue))
  for setting in settings {
    cmd = cmd.arg(@clap.Arg::new(setting.flag).long(setting.flag))
  }
  cmd
}

///|
fn config_path(options : @clap.ArgMatches) -> String raise {
  if options.get_one("config") is Some(path) {
    guard !path.is_empty() else { fail("empty path") }
    return path
  }
  let windows = @directories.platform() is Windows
  let env = @env.get_env_var(
    if windows {
      "APPDATA"
    } else {
      "XDG_CONFIG_HOME"
    },
  )
  let profile = if windows { @env.get_env_var("USERPROFILE") } else { None }
  let home = match profile {
    Some(p) if !p.is_empty() => p
    _ => @env.get_env_var("HOME").unwrap_or("")
  }
  let explicit = env.unwrap_or("")
  let root = if explicit.is_empty() { home } else { explicit }
  let absolute = if windows {
    let drive = root.length() >= 3 &&
      ((root[0] >= 'A' && root[0] <= 'Z') || (root[0] >= 'a' && root[0] <= 'z')) &&
      root[1] == ':' &&
      root[2] is ('/' | '\\')
    let unc = match root.strip_prefix("\\\\") {
      Some(rest) =>
        match rest.split("\\").to_array() {
          [server, share, ..] =>
            !server.is_empty() &&
            !share.is_empty() &&
            server != "." &&
            server != "?"
          _ => false
        }
      None => false
    }
    drive || unc
  } else {
    root.has_prefix("/")
  }
  guard absolute else { fail("relative configuration root") }
  let dir = match @directories.BaseDirs::new() {
    Some(base) => base.config_dir()
    None if !explicit.is_empty() => explicit
    None => fail("missing home")
  }
  @directories.join([dir, "zotctl", "config.toml"])
}

///|
priv struct Setting {
  field : String
  flag : String
  default_value : String
}

///|
let settings : Array[Setting] = [
  { field: "library", flag: "library", default_value: "personal", },
  {
    field: "base_url",
    flag: "base-url",
    default_value: "http://localhost:23119/api/",
  },
  { field: "timeout_ms", flag: "timeout", default_value: "10000", },
  { field: "limit", flag: "limit", default_value: "20", },
  { field: "export.format", flag: "format", default_value: "bibtex", },
  {
    field: "citation.style",
    flag: "style",
    default_value: "chicago-shortened-notes-bibliography",
  },
  { field: "citation.locale", flag: "locale", default_value: "en-US", },
]

///|
fn numeric_setting(field : String) -> Bool {
  field is ("limit" | "timeout_ms")
}

///|
fn check_setting(field : String, value : String) -> Unit raise {
  match field {
    _ if numeric_setting(field) => {
      guard decimal_digits(value) && @string.parse_int(value, radix=10) > 0 else {
        fail("invalid number")
      }
    }
    "base_url" => ignore(@sdk.Client::new(base_url=value))
    "library" => ignore(library_group_digits(value))
    "export.format" => {
      guard value
        is ("bibtex"
        | "biblatex"
        | "ris"
        | "refer"
        | "csljson"
        | "csv"
        | "mods"
        | "tei"
        | "rdf_bibliontology"
        | "rdf_dc"
        | "rdf_zotero"
        | "bookmarks"
        | "coins"
        | "wikipedia"
        | "zotero") else {
        fail("invalid format")
      }
    }
    "citation.style" | "citation.locale" => {
      guard cell(value) == value &&
        value
        .iter()
        .any(c => {
          !(c is (' ' | '\u00a0' | '\u1680' | '\u202f' | '\u205f' | '\u3000') ||
          (c >= '\u2000' && c <= '\u200a'))
        }) else {
        fail("invalid text")
      }
    }
    _ => fail("unknown setting")
  }
}

///|
async fn file_values(path : String, explicit : Bool) -> Map[String, String] {
  let kind = @fs.kind(path, follow_symlink=false) catch {
    @os_error.OsError(NotFound, ..) if !explicit => return Map([])
    e => raise e
  }
  guard kind is Regular else { fail("expected regular file") }
  parse_settings(@fs.read_text(path))
}

///|
fn parse_settings(text : String) -> Map[String, String] raise {
  let result : Map[String, String] = Map([])
  if text.replace_all(old="\r\n", new="\n").contains("\r") {
    fail("bare CR")
  }
  // toml 0.5.2 uses NUL-prefixed table markers and accepts escaped
  // apostrophes in basic strings. Probe suspect sequences with an invalid
  // escape: the lexer ignores them in comments and literal strings.
  let probe = text
    .replace_all(old="\\u0000", new="\\q0000")
    .replace_all(old="\\U00000000", new="\\q00000000")
    .replace_all(old="\\x00", new="\\q00")
    .replace_all(old="\\'", new="\\q'")
  if text != probe {
    ignore(@toml.parse(probe))
  }
  guard @toml.parse(text) is TomlTable(fields) else { fail("table") }
  fn put(key : String, v : @toml.TomlValue) -> Unit raise {
    let number = numeric_setting(key)
    let raw = match v {
      TomlString(s) if !number => s
      TomlInteger(n) if number => n.to_string()
      _ => fail("invalid type")
    }
    check_setting(key, raw)
    result[key] = raw
  }
  for key, v in fields {
    if v is TomlTable(children) {
      guard key is ("export" | "citation") else { fail("unknown table") }
      for field, child in children {
        put(key + "." + field, child)
      }
    } else {
      guard !key.contains(".") else { fail("unknown field") }
      put(key, v)
    }
  }
  result
}

///|
priv struct ResolvedSetting {
  value : String
  source : String
}

///|
fn effective_settings(
  options : @clap.ArgMatches,
  file : Map[String, String],
  inspect~ : Bool,
  group_target~ : Bool = false,
) -> Map[String, ResolvedSetting] raise {
  let result = Map([])
  for setting in settings {
    let field = setting.field
    let env = "ZOTCTL_" + field.replace_all(old=".", new="_").to_upper()
    let variable = @env.get_env_var(env)
    if variable is Some(v) {
      check_setting(field, v)
    }
    let flag = options.get_one(setting.flag)
    if flag is Some(v) &&
      (inspect || field is ("base_url" | "timeout_ms" | "library")) {
      check_setting(field, v)
    }
    let stored = file.get(field)
    if group_target && field == "library" {
      // Validate every configured target, even when a higher source wins.
      for source in [flag, variable, stored] {
        if source is Some(value) {
          ignore(parse_group_target(value))
        }
      }
    }
    let (value, source) = match (flag, variable, stored) {
      (Some(v), _, _) => (v, "cli")
      (_, Some(v), _) => (v, "env")
      (_, _, Some(v)) => (v, "file")
      _ => (setting.default_value, "default")
    }
    result[field] = { value, source, }
  }
  result
}

///|
async fn[T] report_invalid_request_settings(options : @clap.ArgMatches) -> T {
  report(
    options.get_flag("json"),
    "INVALID_CONFIG",
    "INVALID_CONFIG: invalid settings",
    2,
  )
}

///|
async fn request_settings(
  options : @clap.ArgMatches,
  group_target~ : Bool = false,
) -> Map[String, ResolvedSetting] {
  try {
    let path = config_path(options)
    let file = file_values(path, options.get_one("config") is Some(_))
    effective_settings(options, file, inspect=false, group_target~)
  } catch {
    _ => report_invalid_request_settings(options)
  }
}

///|
async fn request_item_settings(
  options : @clap.ArgMatches,
) -> Map[String, ResolvedSetting] {
  request_settings(options, group_target=true)
}

///|
fn request_client(values : Map[String, ResolvedSetting]) -> @sdk.Client raise {
  @sdk.Client::new(
    base_url=values["base_url"].value,
    timeout_ms=@string.parse_int(values["timeout_ms"].value, radix=10),
  )
}

///|
// Validate library syntax without imposing Int64 bounds on stored settings or refs.
fn library_group_digits(value : String) -> StringView? raise {
  if value == "personal" {
    return None
  }
  guard value.strip_prefix("group:") is Some(raw) && decimal_digits(raw) else {
    fail("invalid library")
  }
  let digits = raw.trim_start(chars="0")
  guard !digits.is_empty() else { fail("invalid library") }
  Some(digits)
}

///|
fn parse_group_target(value : String) -> @sdk.GroupId? raise {
  match library_group_digits(value) {
    None => None
    Some(digits) => Some(@sdk.GroupId::parse(digits.to_owned()))
  }
}

///|
fn format_group_target(id : @sdk.GroupId) -> String {
  "group:\{id.0}"
}

///|
fn item_target(
  values : Map[String, ResolvedSetting],
  client? : @sdk.Client,
) -> (@sdk.Items, String) raise {
  let client = match client {
    Some(client) => client
    None => request_client(values)
  }
  let (library, name) = item_library(values, client)
  (library.items(), name)
}

///|
fn item_library(
  values : Map[String, ResolvedSetting],
  client : @sdk.Client,
) -> (@sdk.Library, String) raise {
  match parse_group_target(values["library"].value) {
    None => (client.personal_library(), "personal")
    Some(id) => (client.group_library(id), format_group_target(id))
  }
}

///|
async fn run_config(command : @clap.ArgMatches) -> Unit {
  let (action, options) = command.subcommand().unwrap()
  if action is ("get" | "set" | "unset") &&
    !settings.iter().any(s => Some(s.field) == options.get_one("field")) {
    return report(
      options.get_flag("json"),
      "INVALID_INPUT",
      "INVALID_INPUT: unknown configuration field",
      2,
    )
  }
  let path = config_path(options) catch {
    _ =>
      return report(
        options.get_flag("json"),
        "INVALID_CONFIG",
        "INVALID_CONFIG: invalid configuration path",
        2,
      )
  }
  let editing = action is ("set" | "unset")
  let json = options.get_flag("json")
  let explicit = options.get_one("config") is Some(_)
  let file = if action == "path" {
    Map([])
  } else {
    file_values(path, explicit) catch {
      @os_error.OsError(NotDirectory, ..) if editing && !explicit =>
        return report(
          json, "IO_ERROR", "IO_ERROR: invalid configuration directory", 1,
        )
      _ =>
        return report(
          json, "INVALID_CONFIG", "INVALID_CONFIG: cannot load configuration", 2,
        )
    }
  }
  if editing {
    let field = options.get_one("field").unwrap()
    let before = file.get(field)
    if options.get_one("value") is Some(raw) {
      check_setting(field, raw) catch {
        _ =>
          return report(
            json, "INVALID_CONFIG", "INVALID_CONFIG: invalid value", 2,
          )
      }
      file[field] = if numeric_setting(field) {
        @string.parse_int(raw, radix=10).to_string()
      } else {
        raw
      }
    } else {
      file.remove(field)
    }
    let changed = before != file.get(field)
    if changed {
      let content = StringBuilder()
      for s in settings {
        if file.get(s.field) is Some(v) {
          let literal = if numeric_setting(s.field) {
            v
          } else {
            Json::string(v).stringify()
          }
          content.write_string(s.field + " = " + literal + "\n")
        }
      }
      let text = content.to_string()
      guard parse_settings(text) == file else { fail("invalid configuration") }
      try {
        if options.get_one("config") is None {
          @fs.mkdir(
            @path.Path(path).dirname().to_string(),
            recursive=true,
            allow_existing=true,
            permission=0o700,
          )
        }
        replace_output(path, text)
      } catch {
        _ =>
          return report(
            json, "IO_ERROR", "IO_ERROR: cannot save configuration", 1,
          )
      }
    }
    let doc : Json = {
      "data": { "field": field, "changed": changed },
      "meta": { "schema_version": 1 },
    }
    return @stdio.stdout.text.write(
      (if options.get_flag("json") {
        doc.stringify()
      } else {
        field + (if changed { " changed" } else { " unchanged" })
      }) +
      "\n",
    )
  }
  if action != "path" {
    let mut single = ""
    let table = [["Field", "Value", "Source"]]

    let rows : Array[Json] = []
    let values = effective_settings(options, file, inspect=true) catch {
      _ =>
        return report(
          json, "INVALID_CONFIG", "INVALID_CONFIG: invalid setting", 2,
        )
    }
    for setting in settings {
      let field = setting.field
      if action == "get" && options.get_one("field") != Some(field) {
        continue
      }
      let { value: raw, source, } = values[field]
      let value = if numeric_setting(setting.field) {
        Json::number(@string.parse_int(raw).to_double())
      } else {
        Json::string(raw)
      }
      if action == "get" {
        single = cell(raw) + "\t" + source + "\n"
      } else {
        table.push([field, cell(raw), source])
      }
      rows.push({ "field": field, "value": value, "source": source })
    }
    if !options.get_flag("json") {
      if action == "get" {
        return @stdio.stdout.text.write(single)
      }
      return @stdio.stdout.text.write(
        @tabular.Table::from_rows(table).to_string() + "\n",
      )
    }
    let output : Json = {
      "data": if action == "get" {
        rows[0]
      } else {
        Json::array(rows)
      },
      "meta": { "schema_version": 1 },
    }
    return @stdio.stdout.text.write(output.stringify() + "\n")
  }
  let doc : Json = { "data": { "path": path }, "meta": { "schema_version": 1 } }
  @stdio.stdout.text.write(
    (if options.get_flag("json") { doc.stringify() } else { path }) + "\n",
  )
}
