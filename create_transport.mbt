///|
// Split connection establishment from the first possible dispatch. An
// operation can be retried after the former fails, never after the latter.
priv struct CreationWire {
  start : async () -> Unit
  write : async (Bytes) -> Unit
  response : async () -> Reply
  read : async () -> Bytes
  close : () -> Unit
}

///|
fn Client::item_write_url(self : Client, library : LibraryId) -> String {
  "http://\{self.service}/api/\{library.api_path()}/items"
}

///|
async fn open_creation(service : String, req : Request) -> CreationWire {
  open_submission(service, req, Post)
}

///|
async fn open_submission(
  service : String,
  req : Request,
  verb : @http.RequestMethod,
) -> CreationWire {
  let origin = "http://" + service
  // Write URLs are built from the canonical service and a typed library.
  guard req.url.strip_prefix(origin) is Some(path) && path.has_prefix("/api/") else {
    raise diagnostic(InputError, operation=req.operation)
  }
  let conn = @http.ClientConnection(origin + "/")
  {
    start: () => conn.request(verb, path.to_owned(), extra_headers=req.headers),
    write: bytes => conn.write(bytes),
    response: () => {
      let reply = conn.end_request()
      { status: reply.code, headers: reply.headers, body: b"", }
    },
    read: () => conn.read_all(),
    close: () => conn.close(),
  }
}

///|
async fn CreateOperation::send(
  self : CreateOperation,
  plan : CreatePreview,
  grant : Authorization,
  request : Request,
  payload : Bytes,
) -> Unit {
  let client = self.items.library.client
  let mut status = None
  let operation = request.operation
  @async.with_timeout(client.timeout, () => {
    let wire = (client.open_creation)(client.service, request)
    defer (wire.close)()
    if client.remaining() > 0 {
      return
    }
    guard !grant.used.val else { raise diagnostic(AuthRequired, operation~) }
    let ClientError(pending) = diagnostic(Connection, operation~)
    if !grant.remember {
      grant.used.val = true
    }
    self.result = Some(uncertain(plan, pending))
    mark_submission_dispatched(grant.server_id)
    (wire.start)()
    (wire.write)(payload)
    let reply = (wire.response)()
    status = Some(reply.status)
    if reply.has_creation_report(plan.server_id) {
      let ClientError(reading) = diagnostic(Connection, operation~, status?)
      self.result = Some(uncertain(plan, reading))
      let body = (wire.read)()
      self.classify(plan, grant, { ..reply, body, })
    } else {
      self.classify(plan, grant, reply)
    }
  }) catch {
    e => {
      if self.result is Some(Rejected(_)) {
        raise e
      }
      let error = diagnostic(transport_reason(e), operation~, status?)
      if self.result is Some(Unknown(_)) {
        let ClientError(f) = error
        self.result = Some(uncertain(plan, f))
      }
      if @async.is_being_cancelled() {
        raise e
      }
      if self.result is None {
        if e is ClientError(_) {
          raise e
        }
        raise error
      }
    }
  }
}
