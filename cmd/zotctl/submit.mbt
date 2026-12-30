///|
#borrow(service, account)
extern "c" fn credential_load(service : Bytes, account : Bytes) -> Bytes = "zotctl_credential_load"

///|
// Absence is encoded by an empty result. Any malformed nonempty
// response must not authorize replacing a credential.
fn stored_payload(raw : Bytes) -> Bytes {
  guard raw.length() > 4 &&
    raw[0].to_int() +
    raw[1].to_int() * 256 +
    raw[2].to_int() * 65536 +
    raw[3].to_int() * 16777216 ==
    raw.length() - 4 else {
    return b""
  }
  raw[4:].to_owned()
}

///|
async fn note_authorization(
  client : @sdk.Client,
  options : @clap.ArgMatches,
) -> (@sdk.Authorization, String) {
  let json = options.get_flag("json")
  let grant = write_authorization(client, options) catch {
    @sdk.ClientError(f) => return report_failure(json, f)
    e => raise e
  }
  guard grant is Some(grant) else {
    return report(json, "AUTH_REQUIRED", "Write authorization required", 3)
  }
  grant
}

///|
async fn write_authorization(
  client : @sdk.Client,
  options : @clap.ArgMatches,
  allow_prompt~ : Bool = true,
  for_import~ : Bool = false,
) -> (@sdk.Authorization, String)? {
  let mut missing = false
  let saved = client.restore_saved(
    @credential.reader(id => {
      guard account_for(id) is Some(account) else { return b"" }
      let raw = credential_load(service, account)
      missing = raw.is_empty()
      stored_payload(raw)
    }),
  )
  match saved {
    Some(g) => Some((g, "restored"))
    None => {
      if !allow_prompt ||
        options.get_flag("non-interactive") ||
        terminal_pair() != 1 {
        return None
      }
      let g = if for_import {
        client.authorize_import("Zotctl")
      } else {
        client.authorize("Zotctl")
      }
      let state = if !g.remember {
        "single_use"
      } else if missing &&
        g.store_remembered(
          @credential.writer((id, key) => {
            guard account_for(id) is Some(account) else { return false }
            credential_status(service, account) == 0 &&
            credential_save(service, account, key, CREATE_ONLY) == 1
          }),
        ) {
        "saved"
      } else {
        "unavailable"
      }
      Some((g, state))
    }
  }
}

///|
async fn submit_note(
  client : @sdk.Client,
  items : @sdk.Items,
  plan : @sdk.CreatePreview,
  draft : @sdk.NewItem,
  options : @clap.ArgMatches,
) -> Unit {
  submit_create_operation(
    client,
    items.create(draft),
    plan,
    options,
    bibliography=false,
  )
}

///|
async fn submit_create_operation(
  client : @sdk.Client,
  op : @sdk.CreateOperation,
  plan : @sdk.CreatePreview,
  options : @clap.ArgMatches,
  bibliography~ : Bool,
) -> Unit {
  let json = options.get_flag("json")
  let (grant, storage) = note_authorization(client, options)
  let library = note_library_name(plan.library)
  let kind = if bibliography { "Bibliographic item" } else { "Note" }
  let result = op.submit(grant) catch {
    @sdk.ClientError(f) if bibliography &&
      f.operation == "items.create.collection" &&
      f.reason is HttpError &&
      f.http_status == Some(412) =>
      return report(
        json,
        "VERSION_CONFLICT",
        "Collection changed before item creation",
        4,
        status=412,
        storage~,
      )
    @sdk.ClientError(f) if bibliography =>
      return report_item_create_input(json, f, library, storage~)
    @sdk.ClientError(f) => return report_failure(json, f, library~, storage~)
    e => raise e
  }
  let (key, version) = match result {
    Created(k, v) => (k, v)
    Failed(n) => {
      let (code, exit) = match n {
        401 => ("AUTH_REQUIRED", 3)
        403 => ("READ_ONLY", 3)
        404 => ("ITEM_NOT_FOUND", 1)
        412 => ("VERSION_CONFLICT", 4)
        _ => ("HTTP_ERROR", 1)
      }
      return report(
        json,
        code,
        "\{kind} creation reported failure (\{n}); check before retrying",
        exit,
        status=200,
        details={ "index": 0, "item_code": Json::number(n.to_double()) },
        storage~,
      )
    }
    Rejected(f) => return report_failure(json, f, library~, storage~)
    Unknown(u) => {
      let (reason, _, _) = failure_label(u.failure)
      let details : Map[String, Json] = {
        "operation": Json::string(u.failure.operation),
        "index": 0,
        "library": note_library_name(u.library),
        "server_id": Json::string(u.server_id.0),
        "parent": match u.parent {
          None => null
          Some(k) => Json::string(k.0)
        },
        "parent_version": match u.parent_version {
          None => null
          Some(v) => Json::number(v.0.to_double(), repr=v.0.to_string())
        },
        "response_keys": Json::array(
          u.response_keys.map(k => Json::string(k.0)),
        ),
        "candidates": Json::array(u.candidates.map(k => Json::string(k.0))),
        "checked_complete": Json::boolean(u.checked_complete),
        "reason": Json::string(reason),
      }
      let msg = "Write unknown; do not retry blindly"
      return report(
        json,
        "WRITE_UNKNOWN",
        if json {
          msg
        } else {
          msg + ": " + terminal_json(Json::object(details))
        },
        5,
        details~,
        storage~,
        status?=u.failure.http_status,
        delay?=u.failure.retry_after_seconds,
      )
    }
  }
  if !json {
    if bibliography {
      return @stdio.stdout.text.write(
        "Created item \{key.0} version \{version.0}; library: \{library}; credential: \{storage}\n",
      )
    }
    let target = match plan.parent {
      None => "standalone"
      Some(k) => "parent " + k.0
    }
    let library_suffix = if plan.library is Group(_) {
      "; library: " + library
    } else {
      ""
    }
    return @stdio.stdout.text.write(
      "Created note \{key.0} version \{version.0} (\{target})\{library_suffix}; credential: \{storage}\n",
    )
  }
  let parent : Json = match plan.parent {
    None => null
    Some(k) => Json::string(k.0)
  }
  let data : Map[String, Json] = { "key": key.0 }
  if !bibliography {
    data["parent"] = parent
  }
  data["version"] = Json::number(
    version.0.to_double(),
    repr=version.0.to_string(),
  )
  let doc : Json = {
    "data": Json::object(data),
    "meta": {
      "schema_version": 1,
      "library": library,
      "server_id": plan.server_id.0,
      "storage": storage,
    },
  }
  @stdio.stdout.text.write(doc.stringify() + "\n")
}
