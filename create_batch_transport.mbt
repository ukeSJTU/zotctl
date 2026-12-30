///|
async fn CreateBatchOperation::send_batch(
  self : CreateBatchOperation,
  grant : Authorization,
  plan : CreateBatchPlan,
  request : Request,
  payload : Bytes,
  allowed : (String) -> Bool,
) -> Unit {
  let parents = plan.parents
  let client = self.batch_client()
  let id = grant.server_id
  let mut status = None
  let response = @async.with_timeout(client.timeout, () => {
    let wire = (client.open_creation)(client.service, request)
    defer (wire.close)()
    if client.remaining() > 0 {
      return None
    }
    guard !grant.used.val else {
      raise diagnostic(AuthRequired, operation=CREATE_BATCH)
    }
    if !grant.remember {
      grant.used.val = true
    }
    let ClientError(pending) = diagnostic(Connection, operation=CREATE_BATCH)
    self.result = Some(self.unconfirmed(id, parents, pending))
    mark_submission_dispatched(id)
    (wire.start)()
    (wire.write)(payload)
    let reply = (wire.response)()
    status = Some(reply.status)
    if reply.has_creation_report(id) {
      let ClientError(reading) = diagnostic(
        Connection,
        operation=CREATE_BATCH,
        status?,
      )
      self.result = Some(self.unconfirmed(id, parents, reading))
      Some({ ..reply, body: (wire.read)(), })
    } else {
      Some(reply)
    }
  }) catch {
    e => {
      let error = diagnostic(
        transport_reason(e),
        operation=CREATE_BATCH,
        status?,
      )
      if self.result is Some(_) {
        let ClientError(f) = error
        self.result = Some(self.unconfirmed(id, parents, f))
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
      None
    }
  }
  // Classify only after the transfer: a transport error may replace pending
  // evidence, never a completed report.
  if response is Some(reply) {
    if self.import_snapshot is Some(_) &&
      !(reply.headers.get("Zotero-Server-ID") is Some(actual) &&
      valid_record_instance(actual)) {
      let delay = client.record_cooldown(reply)
      let ClientError(failure) = diagnostic(
        InvalidResponse,
        operation=CREATE_BATCH,
        status=reply.status,
        delay?,
      )
      self.result = Some(self.unconfirmed(id, parents, failure))
      return
    }
    match client.classify_creation_reply(id, reply, CREATE_BATCH) {
      CreationReport =>
        self.result = Some(self.decode_batch(id, plan, reply, allowed))
      UnconfirmedRequest(f) =>
        self.result = Some(self.unconfirmed(id, parents, f))
      RejectedRequest(f) => {
        self.result = Some(Array::make(self.drafts.length(), Rejected(f)))
        raise ClientError(f)
      }
    }
  }
}
