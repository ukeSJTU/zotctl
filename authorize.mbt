///|
/// A local write grant, not a guarantee that a particular library is editable.
/// The key stays private. Zotero consumes a single-use grant when it
/// authenticates a write, even if it later rejects the data. The SDK treats
/// the grant as spent once a write may have been dispatched, even if it
/// cannot confirm that Zotero received or authenticated the request.
pub struct Authorization {
  server_id : ServerId
  remember : Bool
  priv key : String
  priv service : String
  priv used : Ref[Bool]
}

///|
/// Check an import report identifier without returning credential material.
///
/// ```mbt check
/// #warnings("-alert_internal")
/// test {
///   let allowed = (grant : @zotctl.Authorization, id : String) => {
///     grant.allows_import_identifier(id)
///   }
///   ignore(allowed)
/// }
/// ```
#internal(internal, "for import report sanitization only")
pub fn Authorization::allows_import_identifier(
  self : Authorization,
  id : String,
) -> Bool {
  !id.contains(self.key)
}

///|
#internal(internal, "for the bundled CLI credential adapter only")
#doc(hidden)
pub fn Authorization::store_remembered(
  self : Authorization,
  writer : @credential.Writer,
) -> Bool {
  self.remember && writer.store(self.server_id.0, @utf8.encode(self.key))
}

///|
fn prompt_failure(e : Error, status : Int32?) -> Error {
  if @async.is_being_cancelled() || e is ClientError(_) {
    e
  } else {
    diagnostic(transport_reason(e), status?, operation="authorize")
  }
}

///|
async fn post_authorization(
  req : Request,
  payload : Bytes,
  timeout : Int32,
) -> Reply {
  let mut status = None
  @async.with_timeout(timeout, () => {
    let body = @http.post_stream(req.url, headers=req.headers)
    defer body.close()
    body.write(payload)
    let response = body.end_request()
    status = Some(response.code)
    if response.code == 412 ||
      (
        response.headers.get("Zotero-Server-ID") is Some(actual) &&
        Some(actual) != req.headers.get("Zotero-Server-ID")
      ) {
      raise diagnostic(InstanceChanged, status?, operation=req.operation)
    }
    {
      status: response.code,
      headers: response.headers,
      body: if response.code is (200 | 403) {
        body.read_all()
      } else {
        b""
      },
    }
  }) catch {
    e => raise prompt_failure(e, status)
  }
}

///|
priv struct SubmissionGate {
  lock : @async.Mutex
  mut users : Int32
  mut revision : Int64
}

///|
let submissions : Map[String, SubmissionGate] = Map([])

///|
// Hold a reference while waiting, validating, or submitting. An idle
// instance retains neither its identifier nor a synchronization primitive.
async fn[T] with_submission_gate(
  id : ServerId,
  body : async (SubmissionGate) -> T,
) -> T {
  let gate = match submissions.get(id.0) {
    Some(gate) => gate
    None => {
      let gate : SubmissionGate = {
        lock: @async.Mutex(),
        users: 0,
        revision: 0L,
      }
      submissions[id.0] = gate
      gate
    }
  }
  gate.users += 1
  defer {
    gate.users -= 1
    if gate.users == 0 {
      submissions.remove(id.0)
    }
  }
  body(gate)
}

///|
async fn[T] serialize_submission(id : ServerId, submit : async () -> T) -> T {
  with_submission_gate(id, gate => {
    gate.lock.acquire()
    defer gate.lock.release()
    submit()
  })
}

///|
async fn wait_for_submission(id : ServerId) -> Unit {
  with_submission_gate(id, gate => {
    gate.lock.acquire()
    gate.lock.release()
  })
}

///|
fn submission_in_progress(id : ServerId) -> Bool {
  match submissions.get(id.0) {
    Some(gate) if gate.lock.try_acquire() => {
      gate.lock.release()
      false
    }
    Some(_) => true
    None => false
  }
}

///|
// Called with the submission lock held, at the first possible write dispatch.
fn mark_submission_dispatched(id : ServerId) -> Unit {
  guard! submissions.get(id.0) is Some(gate)
  gate.revision += 1L
}

///|
/// Explicitly ask this Zotero instance for permission to write to local
/// libraries the user can edit. This may display a desktop prompt. Allow
/// up to 120 seconds for the prompt; the POST is never retried. A remembered
/// grant is reusable until revoked. This call does not persist credentials.
///
/// ```mbt check
/// test {
///   let client = @zotctl.Client::new()
///   let ask : async () -> @zotctl.Authorization = () => {
///     client.authorize("Example")
///   }
///   ignore(ask)
/// }
/// ```
pub async fn Client::authorize(
  self : Client,
  app_name : String,
) -> Authorization {
  self.request_authorization(app_name, serialized=true)
}

///|
async fn Client::request_authorization(
  self : Client,
  app_name : String,
  serialized~ : Bool,
  hide_delay? : (BigInt) -> Bool,
) -> Authorization {
  let name = app_name.trim(
    chars=" \t\n\r\u000b\u000c\u0085\u00a0\u1680\u2000\u2001\u2002\u2003\u2004\u2005\u2006\u2007\u2008\u2009\u200a\u2028\u2029\u202f\u205f\u3000\ufeff",
  )
  guard !name.is_empty() else {
    raise diagnostic(InputError, operation="authorize")
  }
  let (server_id, headers) = self.bound_headers(hide_delay?)
  headers["Content-Type"] = "application/json"
  let data : Json = { "appName": name.to_owned() }
  let payload = @utf8.encode(data.stringify())
  headers["Content-Length"] = payload.length().to_string()
  let request : Request = {
    url: self.url + "local/authorize",
    headers,
    operation: "authorize",
    require_instance_on_success: false,
  }
  let send = async fn() {
    if self.remaining() > 0 {
      return None
    }
    if serialized {
      mark_submission_dispatched(server_id)
    }
    Some((self.send_auth)(request, payload, 120000))
  }
  let response = self.dispatch(
    request,
    None,
    () => {
      if serialized {
        serialize_submission(server_id, send)
      } else {
        send()
      }
    },
    hide_delay?,
  ) catch {
    e => raise prompt_failure(e, None)
  }
  if response.status == 403 {
    let bytes = response.body
    let doc = @json.parse(@utf8.decode(bytes), reject_duplicate_keys=true) catch {
      _ => Json::null()
    }
    let reason : Reason = if doc is { "denied": True, .. } &&
      !(doc is { "key": _, .. }) &&
      !(doc is { "remember": _, .. }) {
      AuthDenied
    } else {
      HttpError
    }
    raise diagnostic(reason, status=403, operation="authorize")
  }
  if response.status != 200 {
    let reason : Reason = match response.status {
      401 => AuthRequired
      501 => UnsupportedVersion
      _ => HttpError
    }
    let delay = self.record_cooldown(response, hide_delay?)
    raise diagnostic(
      reason,
      status=response.status,
      delay?,
      operation="authorize",
    )
  }
  let invalid = diagnostic(
    InvalidResponse,
    status=response.status,
    operation="authorize",
  )
  guard response.headers.get("Zotero-Server-ID") == Some(server_id.0) else {
    raise invalid
  }
  let bytes = response.body
  let json = @json.parse(@utf8.decode(bytes), reject_duplicate_keys=true) catch {
    _ => raise invalid
  }
  guard json is { "key": String(key), "remember": True | False as reusable, .. } &&
    !(json is { "denied": True, .. }) else {
    raise invalid
  }
  let grant : Authorization = {
    server_id,
    remember: reusable is True,
    key,
    service: self.service,
    used: Ref(false),
  }
  guard valid_grant_key(grant.key) else { raise invalid }
  grant
}

///|
/// Request a fresh import grant. A pending desktop prompt does not hold
/// the library submission gate; the import rechecks its plan after approval.
///
/// ```mbt check
/// test {
///   let ask : async (@zotctl.Client) -> @zotctl.Authorization = client => {
///     client.authorize_import("Example importer")
///   }
///   ignore(ask)
/// }
/// ```
pub async fn Client::authorize_import(
  self : Client,
  app_name : String,
) -> Authorization {
  // A later prompt can run on an unscoped client with no import history.
  // Enforce the cooldown without publishing a potentially sensitive delay.
  self.request_authorization(app_name, serialized=false, hide_delay=_ => true)
}

///|
fn valid_grant_key(key : String) -> Bool {
  !key.is_empty() &&
  key
  .iter()
  .all(c => {
    (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
  })
}

///|
#internal(internal, "for the bundled CLI credential adapter only")
#doc(hidden)
pub fn Client::restore_saved(
  self : Client,
  reader : @credential.Reader,
) -> Authorization? {
  guard self.instance is Some(server_id) else { return None }
  let bytes = reader.load(server_id.0)
  let key = @utf8.decode(bytes) catch { _ => return None }
  guard valid_grant_key(key) else { return None }
  Some({
    server_id,
    key,
    service: self.service,
    remember: true,
    used: Ref(false),
  })
}
