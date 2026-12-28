///|
#borrow(service, account)
extern "c" fn credential_status(service : Bytes, account : Bytes) -> Int32 = "zotctl_credential_status"

///|
#borrow(service, account)
extern "c" fn credential_clear(service : Bytes, account : Bytes) -> Int32 = "zotctl_credential_clear"

///|
fn inspect_or_clear(id : @sdk.ServerId, action : StatusAction) -> String {
  let bytes = @utf8.encode(id.0)
  guard bytes.length() <= 256 else { return "unavailable" }
  let account = StringBuilder()
  for b in bytes {
    account.write_string(b.to_hex())
  }
  let service = b"zotctl.local.v1"
  let encoded = @utf8.encode(account.to_string())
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
