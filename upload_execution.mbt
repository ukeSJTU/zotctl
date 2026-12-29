///|
/// The last confirmed upload stage; this does not say what an unconfirmed
/// request may already have changed.
///
/// ```mbt check
/// test {
///   let prepared = (phase : @zotctl.UploadPhase) => phase is Prepared
///   ignore(prepared)
/// }
/// ```
pub enum UploadPhase {
  Prepared
  ApplicationConfirmed
  Staged
  RegistrationConfirmed
}

///|
/// The result of an upload attempt. `Stopped` means the next upload POST
/// was not dispatched; `Rejected` carries a definitive HTTP refusal.
/// `Unknown` means the dispatched step was not confirmed, not that it was
/// rolled back. Never replay a possibly dispatched step.
///
/// ```mbt check
/// test {
///   let exists = (status : @zotctl.UploadStatus) => status is Exists
///   ignore(exists)
/// }
/// ```
pub enum UploadStatus {
  Exists
  Registered(LibraryVersion)
  Rejected(Failure)
  Unknown(Failure, UploadCheck)
  Stopped(Failure)
}

///|
/// Evidence from a read-only check after unknown registration. A matching
/// filename and digest do not establish that this upload was responsible.
/// `disk_mtime` is an observation, not a comparison with the requested mtime.
///
/// ```mbt check
/// test {
///   let checked = (check : @zotctl.UploadCheck) => !(check is NotChecked)
///   ignore(checked)
/// }
/// ```
pub enum UploadCheck {
  NotChecked
  Observed(
    ObjectVersion,
    md5_matches~ : Bool?,
    filename_matches~ : Bool?,
    disk_mtime~ : Int64?,
  )
}

///|
/// Safe diagnostic information; no request body or credentials are included.
/// `can_resume` reports continuation eligibility as of this snapshot; the
/// target and grant lifetime must still be checked before registration.
///
/// ```mbt check
/// test {
///   let phase = (outcome : @zotctl.UploadOutcome) => outcome.phase
///   ignore(phase)
/// }
/// ```
pub struct UploadOutcome {
  phase : UploadPhase
  status : UploadStatus
  can_resume : Bool
}

///|
priv struct UploadProgress {
  mut running : Bool
  mut latest : UploadOutcome?
  mut pending_key : String?
  mut application_started : UploadStart?
}

///|
priv struct UploadStart {
  wall_ms : Int64
  elapsed_us : () -> Double
}

///|
/// Inspect the latest upload outcome, including after cancellation. Before
/// starting the session there is no outcome.
///
/// ```mbt check
/// test {
///   let outcome = (session : @zotctl.UploadSession) => session.outcome()
///   ignore(outcome)
/// }
/// ```
pub fn UploadSession::outcome(self : UploadSession) -> UploadOutcome? {
  self.progress.latest
}

///|
/// Run the upload once with an on-demand authorization callback. The callback
/// may use `Client::authorize` on the original client. The byte transfer sends
/// no authentication or instance headers, only the HTTP transport's stateless
/// Host, content, User-Agent and Accept-Encoding headers.
///
/// ```mbt check
/// test {
///   let run = async fn(session : @zotctl.UploadSession, client : @zotctl.Client) {
///     session.run(() => client.authorize("Example"))
///   }
///   ignore(run)
/// }
/// ```
pub async fn UploadSession::run(
  self : UploadSession,
  authorize : async () -> Authorization,
) -> UploadOutcome {
  guard !self.progress.running && self.progress.latest is None else {
    raise diagnostic(InputError, operation=ATTACHMENT_UPLOAD)
  }
  self.progress.running = true
  defer self.release_run()
  ignore(self.mark(Prepared, Stopped(upload_failure(Connection))))
  let grant = self.request_grant(authorize) catch {
    e => return self.mark(Prepared, Stopped(upload_error(e)))
  }
  let body = @utf8.encode(
    "md5=\{self.md5}&filename=\{@percent.encode(self.filename[:])}&filesize=\{self.bytes.length()}&mtime=\{self.mtime}",
  )
  let reply = self.post_form(grant, body, Prepared) catch {
    e => return self.mark(Prepared, Stopped(upload_error(e)))
  }
  guard reply is Some(reply) &&
    self.application_receipt(reply, grant) is Some(key) else {
    return self.progress.latest.unwrap()
  }
  let phase : UploadPhase = ApplicationConfirmed
  ignore(self.mark(phase, Stopped(upload_failure(Connection))))
  let request : Request = {
    url: self.upload_url(key),
    operation: ATTACHMENT_UPLOAD,
    headers: {
      "Content-Type": "application/octet-stream",
      "Content-Length": self.bytes.length().to_string(),
    },
    require_instance_on_success: true,
  }
  let response = self.post(request, self.bytes, phase, grant=None) catch {
    e => return self.mark(phase, Stopped(upload_error(e)))
  }
  guard response is Some(response) &&
    !self.receipt_failure(response, phase, 201) else {
    return self.progress.latest.unwrap()
  }
  self.progress.pending_key = Some(key)
  self.register(authorize)
}

///|
/// Continue a confirmed staged upload whose registration was not dispatched.
/// Recheck the original target and obtain authorization again; never repeat
/// application or transfer. `can_resume` does not bypass these checks.
///
/// ```mbt check
/// test {
///   let finish = async fn(
///     session : @zotctl.UploadSession,
///     client : @zotctl.Client,
///   ) {
///     session.continue_registration(() => client.authorize("Example"))
///   }
///   ignore(finish)
/// }
/// ```
pub async fn UploadSession::continue_registration(
  self : UploadSession,
  authorize : async () -> Authorization,
) -> UploadOutcome {
  guard !self.progress.running && self.progress.pending_key is Some(_) else {
    raise diagnostic(InputError, operation=ATTACHMENT_UPLOAD)
  }
  self.progress.running = true
  defer self.release_run()
  self.register(authorize)
}

///|
async fn UploadSession::register(
  self : UploadSession,
  authorize : async () -> Authorization,
) -> UploadOutcome {
  let phase : UploadPhase = Staged
  ignore(self.mark(phase, Stopped(upload_failure(Connection))))
  self.check_upload_age() catch {
    e => return self.stop_registration(e)
  }
  ignore(self.preflight()) catch {
    e => return self.stop_registration(e)
  }
  self.check_upload_age() catch {
    e => return self.stop_registration(e)
  }
  let grant = self.request_grant(authorize) catch {
    e => {
      self.check_upload_age() catch {
        expired => return self.stop_registration(expired)
      }
      return self.mark(phase, Stopped(upload_error(e)))
    }
  }
  let key = self.progress.pending_key.unwrap()
  let body = @utf8.encode("upload=" + key)
  let reply = self.post_form(grant, body, phase) catch {
    e => return self.stop_registration(e)
  }
  if reply is Some(reply) && !self.receipt_failure(reply, phase, 204) {
    if upload_library_version(reply) is Some(version) {
      return self.mark(RegistrationConfirmed, Registered(version))
    }
    ignore(
      self.mark(
        phase,
        Unknown(upload_failure(InvalidResponse, status=204), NotChecked),
      ),
    )
  }
  let last = self.progress.latest.unwrap()
  if last.status is Unknown(failure, _) && failure.reason != InstanceChanged {
    let check = self.check_registration()
    return self.mark(phase, Unknown(failure, check))
  }
  last
}

///|
async fn UploadSession::check_registration(self : UploadSession) -> UploadCheck {
  let item = self.preflight() catch { _ => return NotChecked }
  guard item.raw is { "data": Object(fields), .. } else { return NotChecked }
  let md5_matches = match fields.get("md5") {
    Some(String(md5)) if valid_upload_md5(md5) => Some(md5 == self.md5)
    _ => None
  }
  let filename_matches = match fields.get("filename") {
    Some(String(name)) => Some(name == self.filename)
    _ => None
  }
  let disk_mtime = match fields.get("mtime") {
    Some(value) => Some(nonnegative(value)) catch { _ => None }
    None => None
  }
  Observed(item.version, md5_matches~, filename_matches~, disk_mtime~)
}

///|
fn UploadSession::upload_expired(self : UploadSession) -> Bool {
  guard self.progress.application_started is Some(started) else { return false }
  let now = (self.target.client.now_ms)()
  // The wall clock can expire the key early but cannot extend its lifetime.
  let elapsed = (started.elapsed_us)()
  !(elapsed >= 0.0 && elapsed < 3_600_000_000.0) ||
  now < started.wall_ms ||
  BigInt::from_int64(now) - BigInt::from_int64(started.wall_ms) >= 3_600_000N
}

///|
fn UploadSession::check_upload_age(
  self : UploadSession,
) -> Unit raise ClientError {
  if self.upload_expired() {
    self.progress.pending_key = None
    raise ClientError(upload_failure(Timeout))
  }
}

///|
fn UploadSession::release_run(self : UploadSession) -> Unit {
  self.progress.running = false
  if self.progress.pending_key is Some(_) && self.upload_expired() {
    self.progress.pending_key = None
    ignore(self.mark(Staged, Stopped(upload_failure(Timeout))))
  }
}

///|
fn UploadSession::stop_registration(
  self : UploadSession,
  error : Error,
) -> UploadOutcome {
  let failure = upload_error(error)
  if failure.reason
    is (InstanceChanged
    | LibraryMismatch
    | NotFound
    | InputError
    | UnsupportedVersion) {
    self.progress.pending_key = None
  }
  self.mark(Staged, Stopped(failure))
}

///|
fn UploadSession::mark(
  self : UploadSession,
  phase : UploadPhase,
  status : UploadStatus,
) -> UploadOutcome {
  let value : UploadOutcome = {
    phase,
    status,
    can_resume: self.progress.pending_key is Some(_),
  }
  self.progress.latest = Some(value)
  value
}

///|
fn upload_failure(reason : Reason, status? : Int32, delay? : BigInt) -> Failure {
  let ClientError(f) = diagnostic(
    reason,
    operation=ATTACHMENT_UPLOAD,
    status?,
    delay?,
  )
  f
}

///|
fn upload_error(e : Error) -> Failure {
  match e {
    ClientError(f) =>
      upload_failure(
        f.reason,
        status?=f.http_status,
        delay?=f.retry_after_seconds,
      )
    _ => upload_failure(transport_reason(e))
  }
}

///|
async fn UploadSession::request_grant(
  self : UploadSession,
  authorize : async () -> Authorization,
) -> Authorization {
  let result = Ok(authorize()) catch { e => Err(e) }
  // A callback can temporarily shield itself. Observe pending cancellation
  // before revalidating the target or issuing any new request.
  if @async.is_being_cancelled() {
    @async.pause()
  }
  let grant = match result {
    Ok(grant) => grant
    Err(ClientError(f)) => {
      if f.reason is InstanceChanged {
        self.progress.pending_key = None
      }
      raise ClientError(upload_failure(f.reason, status?=f.http_status))
    }
    Err(_) => raise ClientError(upload_failure(AuthRequired))
  }
  self.check_grant(grant)
  grant
}

///|
fn UploadSession::check_grant(
  self : UploadSession,
  grant : Authorization,
) -> Unit raise ClientError {
  guard self.target.client.service == grant.service else {
    raise ClientError(upload_failure(InstanceChanged))
  }
  guard grant.server_id.0 == self.server_id.0 else {
    self.progress.pending_key = None
    raise ClientError(upload_failure(InstanceChanged))
  }
  guard !grant.used.val else { raise ClientError(upload_failure(AuthRequired)) }
  guard Some(grant.key) != self.progress.pending_key &&
    grant.key != self.server_id.0 &&
    grant.key != self.key.0 &&
    !(self.library is Group(id) && grant.key == id.0.to_string()) else {
    raise ClientError(upload_failure(InputError))
  }
}

///|
async fn UploadSession::preflight(self : UploadSession) -> Item {
  let info = self.target.client.attachment_write_server()
  guard info.server_id.0 == self.server_id.0 else {
    raise ClientError(upload_failure(InstanceChanged))
  }
  let (item, mode) = self.target.upload_record(self.key)
  guard item.record_library_id() == self.library_record_id else {
    raise ClientError(upload_failure(LibraryMismatch, status=200))
  }
  guard mode == self.mode else {
    raise ClientError(upload_failure(InputError, status=200))
  }
  item
}

///|
fn UploadSession::authority(self : UploadSession) -> String {
  // The validated URL supplies exactly the authority written in Host (with
  // localhost already pinned to a numeric loopback address by Client::new).
  self.target.client.url
  .strip_prefix("http://")
  .unwrap()
  .strip_suffix("/api/")
  .unwrap()
  .to_owned()
}

///|
async fn UploadSession::post_form(
  self : UploadSession,
  grant : Authorization,
  body : Bytes,
  phase : UploadPhase,
) -> Reply? {
  let headers : @http.Headers = {
    "Zotero-Server-ID": self.server_id.0,
    "Zotero-API-Version": "3",
    "Zotero-API-Key": grant.key,
    "Content-Type": "application/x-www-form-urlencoded",
    "Content-Length": body.length().to_string(),
  }
  match self.condition {
    New => headers["If-None-Match"] = "*"
    Replace(hash) => headers["If-Match"] = hash
  }
  let request : Request = {
    url: "http://\{self.authority()}/api/\{self.library.api_path()}/items/\{self.key.0}/file",
    operation: ATTACHMENT_UPLOAD,
    headers,
    require_instance_on_success: true,
  }
  self.post(request, body, phase, grant=Some(grant))
}

///|
async fn UploadSession::post(
  self : UploadSession,
  request : Request,
  body : Bytes,
  phase : UploadPhase,
  grant~ : Authorization?,
) -> Reply? {
  let client = self.target.client
  let mut dispatched = false
  let mut status = None
  client.dispatch(request, None, before=() => self.check_upload_age(), () => {
    with_submission_gate(self.server_id, gate => {
      gate.lock.acquire()
      let revision = gate.revision
      gate.lock.release()
      if client.remaining() > 0 {
        return None
      }
      self.check_upload_age()
      // Read without the lock. Revalidate if a POST may have been dispatched
      // meanwhile, not merely because another operation waited on the gate.
      ignore(self.preflight())
      gate.lock.acquire()
      defer gate.lock.release()
      if gate.revision != revision || client.remaining() > 0 {
        return None
      }
      self.check_upload_age()
      @async.with_timeout(client.timeout, () => {
        let wire = (client.open_creation)(self.authority(), request)
        defer (wire.close)()
        if client.remaining() > 0 {
          return None
        }
        self.check_upload_age()
        if grant is Some(grant) {
          self.check_grant(grant)
          if !grant.remember {
            grant.used.val = true
          }
        }
        mark_submission_dispatched(self.server_id)
        dispatched = true
        if phase is Prepared {
          self.progress.application_started = Some({
            wall_ms: (client.now_ms)(),
            elapsed_us: (client.start_elapsed_us)(),
          })
        }
        if phase is Staged {
          self.progress.pending_key = None
        }
        ignore(
          self.mark(phase, Unknown(upload_failure(Connection), NotChecked)),
        )
        (wire.start)()
        (wire.write)(body)
        let reply = (wire.response)()
        status = Some(reply.status)
        if phase is Prepared &&
          reply.status == 200 &&
          reply.headers.get("Zotero-Server-ID") == Some(self.server_id.0) {
          ignore(
            self.mark(
              phase,
              Unknown(upload_failure(Connection, status?), NotChecked),
            ),
          )
          Some(Some({ ..reply, body: (wire.read)(), }))
        } else {
          Some(Some(reply))
        }
      })
    })
  }) catch {
    e => {
      if !dispatched {
        raise e
      }
      ignore(
        self.mark(
          phase,
          Unknown(upload_failure(transport_reason(e), status?), NotChecked),
        ),
      )
      None
    }
  }
}

///|
fn UploadSession::upload_url(self : UploadSession, key : String) -> String {
  "http://\{self.authority()}/api/local/uploads/\{key}"
}
