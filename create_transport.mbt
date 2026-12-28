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
async fn open_creation(service : String, req : Request) -> CreationWire {
  let conn = @http.ClientConnection("http://" + service + "/")
  {
    start: () => {
      conn.request(Post, "/api/users/0/items", extra_headers=req.headers)
    },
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
  let client = self.items.0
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
    (wire.start)()
    (wire.write)(payload)
    let reply = (wire.response)()
    status = Some(reply.status)
    if reply.status == 200 &&
      reply.headers.get("Zotero-Server-ID") == Some(plan.server_id.0) {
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
