///|
const CREATE_ONLY : Int32 = 0

///|
const REPLACE_EXISTING : Int32 = 1

///|
#borrow(service, account, key)
extern "c" fn credential_save(
  service : Bytes,
  account : Bytes,
  key : Bytes,
  replace : Int32,
) -> Int32 = "zotctl_credential_save"

///|
extern "c" fn terminal_pair() -> Int32 = "zotctl_terminal_pair"

///|
async fn request_authorization(options : @clap.ArgMatches) -> Unit {
  let json = options.get_flag("json")
  let client = request_client(request_settings(options))
  if options.get_flag("non-interactive") || terminal_pair() != 1 {
    return report(
      json, "AUTH_REQUIRED", "Interactive authorization required", 3,
    )
  }
  let grant = client.authorize("Zotctl") catch {
    @sdk.ClientError(f) => return report_failure(json, f)
    e => raise e
  }
  let (storage, message) = if !grant.remember {
    (
      "single_use", "Single use: not saved. Zotctl cannot reuse this grant after exit. First successful authentication consumes it.",
    )
  } else if grant.store_remembered(
      @credential.writer((id, key) => {
        guard account_for(id) is Some(account) else { return false }
        credential_save(service, account, key, REPLACE_EXISTING) == 1
      }),
    ) {
    ("saved", "Reusable credential saved.")
  } else {
    ("unavailable", "Saving could not be confirmed. Do not rely on reuse.")
  }
  if json {
    let result : Json = {
      "data": { "remember": grant.remember, "storage": storage },
      "meta": { "schema_version": 1, "server_id": grant.server_id.0 },
    }
    return @stdio.stdout.text.write(result.stringify() + "\n")
  }
  @stdio.stdout.text.write(
    "Permission requested for editable libraries on this instance. Writes are not guaranteed.\n" +
    message +
    "\n",
  )
}

///|
#borrow(service, account)
extern "c" fn credential_status(service : Bytes, account : Bytes) -> Int32 = "zotctl_credential_status"

///|
#borrow(service, account)
extern "c" fn credential_clear(service : Bytes, account : Bytes) -> Int32 = "zotctl_credential_clear"

///|
let service : Bytes = b"zotctl.local.v1"

///|
fn account_for(id : String) -> Bytes? {
  let bytes = @utf8.encode(id)
  guard !bytes.is_empty() && bytes.length() <= 256 else { return None }
  let account = StringBuilder()
  for b in bytes {
    account.write_string(b.to_hex())
  }
  Some(@utf8.encode(account.to_string()))
}

///|
fn inspect_or_clear(id : @sdk.ServerId, action : StatusAction) -> String {
  guard account_for(id.0) is Some(encoded) else { return "unavailable" }
  if action is Clear {
    return if credential_clear(service, encoded) == 0 {
      "missing"
    } else {
      "unavailable"
    }
  }
  match credential_status(service, encoded) {
    1 => "saved"
    0 => "missing"
    _ => "unavailable"
  }
}

///|
async fn run_credential_action(
  info : @sdk.ServerInfo,
  json : Bool,
  action : StatusAction,
) -> Unit {
  let state = inspect_or_clear(info.server_id, action)
  let clear = action is Clear
  if clear && state != "missing" {
    return report(
      json, "IO_ERROR", "Could not confirm local credential removal", 1,
    )
  }
  if clear && !json {
    return @stdio.stdout.text.write(
      "No credential saved locally. Zotero permission was not revoked.\n",
    )
  }
  if !json {
    return @stdio.stdout.text.write(
      "Credential: " + state + " (validity not checked)\n",
    )
  }
  let result : Json = {
    "data": { "credential_status": state },
    "meta": { "schema_version": 1, "server_id": info.server_id.0 },
  }
  @stdio.stdout.text.write(result.stringify() + "\n")
}
