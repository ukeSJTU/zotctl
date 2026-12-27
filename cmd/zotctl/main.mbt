///|
fn command() -> @clap.Command {
  @clap.Command::new("zotctl")
  .bin_name("zotctl")
  .version(@sdk.VERSION)
  .about("An independent CLI for Zotero. Only the offline demo is available.")
  .subcommand(
    @clap.Command::new("demo")
    .about("Show the version and platform without contacting Zotero")
    .arg(
      @clap.Arg::new("json")
      .long("json")
      .action(SetTrue)
      .help("Print a JSON object instead of a table"),
    ),
  )
}

///|
fn render(args : Array[String]) -> String raise @clap.ClapError {
  let cli = command()
  let matches = cli.try_get_matches_from(args)
  guard matches.subcommand() is Some(("demo", demo)) else {
    return cli.render_help(false)
  }
  let platform = match @directories.platform() {
    Darwin => "macOS"
    Linux => "Linux"
    Windows => "Windows"
    _ => "unknown"
  }
  if demo.get_flag("json") {
    let result : Json = {
      "name": "zotctl",
      "version": @sdk.VERSION,
      "platform": platform,
    }
    result.stringify() + "\n"
  } else {
    @tabular.Table::from_rows([
      ["Program", "Version", "Platform"],
      ["zotctl", @sdk.VERSION, platform],
    ]).to_string() +
    "\n"
  }
}

///|
async fn main {
  let output = render(@env.args()) catch {
    e => {
      if e.use_stderr() {
        @stdio.stderr.text.write(e.message())
        @env.exit(e.exit_code())
      }
      e.message()
    }
  }
  @stdio.stdout.text.write(output)
}
