///|
fn render(args : Array[String]) -> String raise @clap.ClapError {
  let cli = command()
  render_offline(cli, cli.try_get_matches_from(args))
}

///|
test "no arguments lists the offline demo" {
  let help = render(["zotctl"])
  assert_true(help.contains("demo"))
  assert_true(help.contains("Usage: zotctl"))
}

///|
test "demo table includes the shared version" {
  let table = render(["zotctl", "demo"])
  assert_true(table.contains("Platform"))
  assert_true(table.contains(@sdk.VERSION))
}

///|
test "demo JSON is one machine-readable record" {
  let output = render(["zotctl", "demo", "--json"])
  assert_eq(output.split("\n").count(), 2)
  let data = @json.parse(output)
  assert_true(
    data
    is {
      "name": "zotctl",
      "version": String(version),
      "platform": String(_),
      ..
    } &&
    version == @sdk.VERSION,
  )
}

///|
test "help and version are successful, unknown options are usage errors" {
  for (arg, code) in [("--help", 0), ("--version", 0), ("--invalid", 2)] {
    let result = Ok(render(["zotctl", arg])) catch { e => Err(e) }
    guard result is Err(e) else {
      fail("expected help, version or usage error")
    }
    assert_eq(e.exit_code(), code)
    assert_eq(e.use_stderr(), code != 0)
  }
}
