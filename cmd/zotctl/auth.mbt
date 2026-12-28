///|
#borrow(service, account)
extern "c" fn credential_status(service : Bytes, account : Bytes) -> Int32 = "zotctl_credential_status"

///|
fn saved_status(id : @sdk.ServerId) -> String {
  let bytes = @utf8.encode(id.0)
  guard bytes.length() <= 256 else { return "unavailable" }
  let account = StringBuilder()
  for b in bytes {
    account.write_string(b.to_hex())
  }
  match
    credential_status(b"zotctl.local.v1", @utf8.encode(account.to_string())) {
    1 => "saved"
    0 => "missing"
    _ => "unavailable"
  }
}

///|
async fn print_auth_status(info : @sdk.ServerInfo, json : Bool) -> Unit {
  let state = saved_status(info.server_id)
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
