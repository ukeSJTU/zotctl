///|
pub struct ServerId(String)

///|
pub struct ServerInfo {
  desktop_version : String
  api_version : Int32
  zotero_schema_version : Int32
  server_id : ServerId
}

///|
priv struct Reply {
  status : Int32
  headers : Map[@http.CaseInsensitiveString, String]
  body : Bytes
}

///|
priv struct Request {
  url : String
  operation : String
  headers : Map[@http.CaseInsensitiveString, String]
  require_instance_on_success : Bool
}

///|
struct Client {
  mut instance : ServerId?
  schema_snapshot : Ref[SchemaSnapshot?]
  url : String
  timeout : Int32
  service : String
  cooldowns : Map[String, BigInt]
  cooldown_privacy : (BigInt) -> Bool
  now_ms : () -> Int64
  start_elapsed_us : () -> () -> Double
  wait : async (Int32) -> Unit noraise
  send : async (Request, Int32) -> Reply
  open_creation : async (String, Request) -> CreationWire
  send_auth : async (Request, Bytes, Int32) -> Reply
}

///|
fn transport_reason(e : Error) -> Reason {
  if e is @async.TimeoutError {
    Timeout
  } else {
    Connection
  }
}

///|
fn Request::conflicts(
  self : Request,
  actual : String,
  expected : String,
  strict_instance~ : Bool = false,
) -> Bool {
  // Schema validates a missing or blank identity with the other required headers.
  actual != expected &&
  (!strict_instance || valid_record_instance(actual)) &&
  (self.operation != "schema" || !actual.trim().is_empty())
}

///|
fn Request::rejects_malformed_headers(self : Request) -> Bool {
  (self.operation == "server_info" && self.require_instance_on_success) ||
  self.operation == GET_GROUP ||
  self.operation == GROUP_INFO ||
  self.attachment_read_mode() is Some(_) ||
  self.requires_record_instance()
}

///|
fn schema_response_version(headers : @http.Headers) -> Int32? {
  headers.get("Zotero-Schema-Version").bind(value => decimal(value))
}

///|
async fn get(
  req : Request,
  timeout : Int32,
  catalog_version? : Int32,
  strict_instance~ : Bool = false,
) -> Reply {
  let mut status = None
  let attachment_source = req.attachment_read_mode().map(mode => mode.source())
  @async.with_timeout(timeout, () => {
    let (header, body) = @http.get_stream(req.url, headers=req.headers)
    defer body.close()
    status = Some(header.code)
    let instance = header.headers.get("Zotero-Server-ID")
    if header.code == 200 && catalog_version is Some(expected) {
      let observed = schema_response_version(header.headers)
      if observed != Some(expected) {
        if req.operation == TRASH_WRITE &&
          req.headers.get("Zotero-Server-ID") is Some(bound) &&
          instance is Some(actual) &&
          valid_record_instance(actual) {
          if actual != bound {
            raise diagnostic(InstanceChanged, status?, operation=req.operation)
          }
          if observed is Some(_) {
            raise diagnostic(VersionConflict, status?, operation=req.operation)
          }
        }
        raise diagnostic(InvalidResponse, status?, operation=req.operation)
      }
    }
    if (
        req.operation == ATTACHMENT_UPLOAD ||
        (req.operation == "server_info" && req.require_instance_on_success)
      ) &&
      instance is Some(id) &&
      !valid_record_instance(id) {
      raise diagnostic(InvalidResponse, status?, operation=req.operation)
    }
    let attachment_success = attachment_source.filter(source => {
      header.code == source.status()
    })
    if attachment_success is Some(_) ||
      (
        header.code == 200 &&
        (req.requires_record_instance() || catalog_version is Some(_))
      ) ||
      (header.code == 304 && req.operation.has_prefix("collections.")) ||
      (
        header.code == 404 &&
        req.operation
        is (FULLTEXT_ATTACHMENT
        | FULLTEXT_GET
        | ATTACHMENT_UPLOAD
        | "collections.get"
        | "collections.get_if_modified")
      ) {
      // The HTTP parser joins repeated headers with a comma, even when
      // the resulting value would equal the root discovery's instance ID.
      guard instance is Some(id) && valid_record_instance(id) else {
        raise diagnostic(InvalidResponse, status?, operation=req.operation)
      }
    }
    if req.headers.get("Zotero-Server-ID") is Some(expected) &&
      instance is Some(actual) &&
      req.conflicts(
        actual,
        expected,
        strict_instance=strict_instance || catalog_version is Some(_),
      ) {
      raise diagnostic(InstanceChanged, status?, operation=req.operation)
    }
    if header.code == 200 && req.require_instance_on_success && instance is None {
      raise diagnostic(InvalidResponse, status?, operation=req.operation)
    }
    if attachment_success is Some(PlainTextBody) {
      guard header.headers.get("Content-Type") is Some(media) &&
        is_attachment_url_media_type(media) else {
        raise diagnostic(InvalidResponse, status?, operation=req.operation)
      }
    }
    let read_body = match attachment_source {
      Some(PlainTextBody) => attachment_success is Some(_)
      Some(LocationHeader) => false
      None => header.code == 200
    }
    {
      status: header.code,
      headers: header.headers,
      body: if read_body {
        body.read_all()
      } else {
        b""
      },
    }
  }) catch {
    e => {
      if @async.is_being_cancelled() {
        raise e
      }
      if e is ClientError(_) {
        raise e
      }
      // The HTTP parser did not return a response header, so no status is known.
      if (req.rejects_malformed_headers() || catalog_version is Some(_)) &&
        status is None &&
        e is @utf8.Malformed::_ {
        raise diagnostic(InvalidResponse, operation=req.operation)
      }
      raise diagnostic(transport_reason(e), status?, operation=req.operation)
    }
  }
}

///|
/// Structured failure reasons. `VersionConflict` includes an inconsistent
/// collection scan or a collection that changed after its initial proof.
///
/// ```mbt check
/// test {
///   let is_conflict : (@zotctl.Reason) -> Bool = reason => {
///     reason is VersionConflict
///   }
///   ignore(is_conflict)
/// }
/// ```
#derive(Eq, Debug)
pub enum Reason {
  InputError
  NotFound
  ApiDisabled
  AuthRequired
  AuthDenied
  ReadOnly
  HttpError
  InvalidResponse
  UnsupportedVersion
  InstanceChanged
  VersionConflict
  LibraryMismatch
  Connection
  Timeout
}

///|
/// A safe diagnostic. When present, `input_index` is the zero-based position
/// in the caller's original input, not the position after deduplication.
///
/// ```mbt check
/// test {
///   let input_index = (failure : @zotctl.Failure) => failure.input_index
///   ignore(input_index)
/// }
/// ```
#derive(Debug)
pub struct Failure {
  operation : String
  item_key : ItemKey?
  input_index : Int32?
  reason : Reason
  http_status : Int32?
  retry_after_seconds : BigInt?
}

///|
#derive(Debug)
pub suberror ClientError {
  ClientError(Failure)
}

///|
fn digits(s : StringView) -> Bool {
  !s.is_empty() && s.iter().all(c => c >= '0' && c <= '9')
}

///|
fn decimal(s : StringView) -> Int32? {
  guard digits(s) else { return None }
  Some(@string.parse_int(s, radix=10)) catch {
    _ => None
  }
}

///|
fn local_service(url : String) -> String? {
  guard url.strip_prefix("http://") is Some(rest) else { return None }
  let parts = rest.split("/").to_array()
  guard parts is ([authority, "api"] | [authority, "api", ""]) else {
    return None
  }
  let (host, port) = if authority.has_prefix("[::1]") {
    ("[::1]"[:], authority[5:])
  } else {
    let n = authority.find(":").unwrap_or(authority.length())
    (authority[:n], authority[n:])
  }
  let number = if !port.is_empty() {
    guard port.strip_prefix(":") is Some(s) &&
      decimal(s) is Some(p) &&
      p > 0 &&
      p <= 65535 else {
      return None
    }
    p
  } else {
    80
  }
  let host = if host == "localhost" { "127.0.0.1" } else { host.to_owned() }
  if host != "[::1]" {
    let octets = host.split(".").to_array()
    guard octets.length() == 4 &&
      octets[0] == "127" &&
      octets
      .iter()
      .all(s => decimal(s) is Some(n) && n <= 255 && n.to_string()[:] == s) else {
      return None
    }
  }
  Some("\{host}:\{number}")
}

///|
/// Validate a local HTTP endpoint without opening a connection.
/// The timeout applies separately to each attempt.
///
/// ```mbt check
/// test {
///   ignore(@zotctl.Client::new(timeout_ms=3000))
/// }
/// ```
pub fn Client::new(
  base_url~ : String = "http://localhost:23119/api/",
  timeout_ms~ : Int32 = 10000,
) -> Client raise ClientError {
  guard timeout_ms > 0 && local_service(base_url) is Some(service) else {
    raise diagnostic(InputError, operation="new")
  }
  let url = if base_url.has_suffix("/") { base_url } else { base_url + "/" }
  // Never resolve a local service name through external DNS.
  let url = url.replace(old="http://localhost", new="http://127.0.0.1")
  {
    url,
    instance: None,
    schema_snapshot: Ref(None),
    timeout: timeout_ms,
    send: (req, timeout) => get(req, timeout),
    send_auth: post_authorization,
    open_creation,
    service,
    cooldowns: deadlines,
    cooldown_privacy: _ => false,
    now_ms: () => @env.now().reinterpret_as_int64(),
    start_elapsed_us: () => {
      let start = @bench.monotonic_clock_start()
      () => @bench.monotonic_clock_end(start)
    },
    wait: @async.sleep,
  }
}

///|
fn diagnostic(
  reason : Reason,
  status? : Int32,
  delay? : BigInt,
  operation~ : String = "server_info",
  item_key? : ItemKey,
  input_index? : Int32,
) -> ClientError {
  ClientError({
    operation,
    item_key,
    input_index,
    reason,
    http_status: status,
    retry_after_seconds: delay,
  })
}

///|
let read_slots : @async.Semaphore = @async.Semaphore(4)

///|
async fn Client::read_attempt(
  self : Client,
  req : Request,
  catalog_version : Int32?,
  strict_instance : Bool,
) -> Reply? {
  read_slots.acquire()
  defer read_slots.release()
  if self.remaining() > 0 {
    return None
  }
  if catalog_version is Some(_) || strict_instance {
    Some(get(req, self.timeout, catalog_version?, strict_instance~))
  } else {
    Some((self.send)(req, self.timeout))
  }
}

///|
async fn Client::read(
  self : Client,
  req : Request,
  catalog_version? : Int32,
  strict_instance~ : Bool = false,
  hide_delay? : (BigInt) -> Bool,
) -> Reply {
  let backoff = [500, 1000]
  for attempt = 0, previous = None {
    let exhausted = attempt == backoff.length()
    let r = self.dispatch(
      req,
      previous,
      () => self.read_attempt(req, catalog_version, strict_instance),
      hide_delay?,
    ) catch {
      e => {
        if @async.is_being_cancelled() {
          raise e
        }
        if e
          is ClientError(
            { reason: InstanceChanged | VersionConflict | HttpError, .. },
          ) ||
          (
            (req.require_instance_on_success || req.rejects_malformed_headers()) &&
            e is ClientError({ reason: InvalidResponse, .. })
          ) {
          raise e
        }
        if exhausted {
          if e is ClientError(_) {
            raise e
          }
          raise diagnostic(transport_reason(e), operation=req.operation)
        }
        (self.wait)(backoff[attempt])
        let status = match e {
          ClientError(f) => f.http_status
          _ => None
        }
        continue attempt + 1, status
      }
    }
    if !retryable(r.status) {
      break r
    }
    if self.instance is Some(id) &&
      r.headers.get("Zotero-Server-ID") is Some(actual) &&
      req.conflicts(
        actual,
        id.0,
        strict_instance=strict_instance || catalog_version is Some(_),
      ) {
      raise diagnostic(
        InstanceChanged,
        status=r.status,
        operation=req.operation,
      )
    }
    let seconds = self.observe_cooldown(r, hide_delay?)
    if exhausted || (seconds is Some(n) && n > 30) {
      raise diagnostic(
        HttpError,
        status=r.status,
        delay?=self.public_cooldown_delay(seconds, hide_delay?),
        operation=req.operation,
      )
    }
    if seconds is None {
      (self.wait)(backoff[attempt])
    }
    if seconds is Some(n) && n == 0 {
      (self.wait)(0)
    }
    continue attempt + 1, Some(r.status)
  }
}

///|
/// Discover the service. Once identified, this client rejects a different instance.
/// Prepare a query without running it:
///
/// ```mbt check
/// test {
///   let client = @zotctl.Client::new()
///   let probe : async () -> @zotctl.ServerInfo = () => client.server_info()
///   ignore(probe)
/// }
/// ```
pub async fn Client::server_info(self : Client) -> ServerInfo {
  self.discover_server(strict_instance=false)
}

///|
async fn Client::discover_server(
  self : Client,
  strict_instance~ : Bool,
  hide_delay? : (BigInt) -> Bool,
) -> ServerInfo {
  let reply = self.read(
    {
      url: self.url,
      operation: "server_info",
      headers: {},
      require_instance_on_success: strict_instance,
    },
    hide_delay?,
  )
  guard reply.status == 200 else {
    let reason = match reply.status {
      403 => ApiDisabled
      401 => AuthRequired
      _ => HttpError
    }
    raise diagnostic(reason, status=reply.status)
  }
  let h = reply.headers
  let invalid = diagnostic(InvalidResponse, status=200)
  let body = @utf8.decode(reply.body) catch { _ => raise invalid }
  guard !body.contains("\u0000") &&
    h.get("X-Zotero-Version") is Some(desktop_version) &&
    decimal(desktop_version.split(".").next().unwrap_or("")) is Some(major) &&
    h.get("Zotero-API-Version") is Some(api) &&
    decimal(api) is Some(api_version) &&
    h.get("Zotero-Schema-Version") is Some(schema) &&
    decimal(schema) is Some(zotero_schema_version) &&
    h.get("Zotero-Server-ID") is Some(id) &&
    !id.trim().is_empty() &&
    (!strict_instance || valid_record_instance(id)) else {
    raise invalid
  }
  guard major == 10 && api_version == 3 else {
    raise diagnostic(UnsupportedVersion, status=200)
  }
  if self.instance is Some(previous) && previous.0 != id {
    raise diagnostic(InstanceChanged, status=200)
  }
  self.instance = Some(ServerId(id))
  {
    desktop_version,
    api_version,
    zotero_schema_version,
    server_id: ServerId(id),
  }
}
