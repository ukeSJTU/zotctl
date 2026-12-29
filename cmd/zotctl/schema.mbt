///|
async fn run_schema(options : @clap.ArgMatches) -> Unit {
  let json = options.get_flag("json")
  let schema = request_client(request_settings(options)).schema() catch {
    @sdk.ClientError(f) => return report_failure(json, f)
    e => raise e
  }
  let result : Json = if json {
    {
      "data": schema.raw,
      "meta": {
        "schema_version": 1,
        "server_id": schema.server_id.0,
        "zotero_schema_version": schema.zotero_schema_version,
      },
    }
  } else {
    schema.raw
  }
  @stdio.stdout.text.write(result.stringify() + "\n")
}
