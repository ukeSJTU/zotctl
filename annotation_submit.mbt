///|
const ANNOTATION_SUBMIT_CREATE = "annotations.create"

///|
/// Result of an annotation submission. `Unknown` is not proof that nothing
/// was saved and must not be replayed.
///
/// ```mbt check
/// test {
///   let created = (outcome : @zotctl.AnnotationWriteOutcome) => {
///     outcome is Created(_, _)
///   }
///   ignore(created)
/// }
/// ```
pub enum AnnotationWriteOutcome {
  Created(ItemKey, ObjectVersion)
  Updated(ItemKey, ObjectVersion)
  Unchanged
  Missing
  VersionConflict(AnnotationWriteCheck)
  Failed(Int32)
  Rejected(Failure)
  Unknown(UnconfirmedAnnotationWrite)
}

///|
/// Evidence about a possibly dispatched write. Identifiers refer to the
/// original target, not a newly confirmed state.
///
/// ```mbt check
/// test {
///   let status = (write : @zotctl.UnconfirmedAnnotationWrite) => {
///     write.failure.http_status
///   }
///   ignore(status)
/// }
/// ```
pub struct UnconfirmedAnnotationWrite {
  server_id : ServerId
  library : LibraryId
  parent : ItemKey
  key : ItemKey?
  version : ObjectVersion?
  failure : Failure
  item_code : Int32?
  check : AnnotationWriteCheck
}

///|
fn AnnotationPreview::annotation_unknown(
  self : AnnotationPreview,
  failure : Failure,
  item_code? : Int32,
) -> AnnotationWriteOutcome {
  Unknown({
    server_id: self.server_id,
    library: self.library,
    parent: self.parent,
    key: self.key,
    version: self.version,
    failure,
    item_code,
    check: NotChecked,
  })
}

///|
/// Inspect the outcome after submission, including after cancellation. `None`
/// means no observed definitive result or possible dispatch.
///
/// ```mbt check
/// test {
///   let result = (preview : @zotctl.AnnotationPreview) => preview.outcome()
///   ignore(result)
/// }
/// ```
pub fn AnnotationPreview::outcome(
  self : AnnotationPreview,
) -> AnnotationWriteOutcome? {
  self.prepared.result
}

///|
/// Recheck the target in the selected library and submit at most once, with
/// explicit local authorization. Inspect `outcome` after cancellation. A
/// service rejection raises `ClientError` and is retained in the outcome.
///
/// ```mbt check
/// test {
///   let write = async fn(
///     preview : @zotctl.AnnotationPreview,
///     grant : @zotctl.Authorization,
///   ) {
///     preview.submit(grant)
///   }
///   ignore(write)
/// }
/// ```
pub async fn AnnotationPreview::submit(
  self : AnnotationPreview,
  grant : Authorization,
) -> AnnotationWriteOutcome {
  let prepared = self.prepared
  if self.fields.is_empty() && prepared.result is Some(Unchanged) {
    return Unchanged
  }
  let operation = if self.key is Some(_) {
    ANNOTATION_UPDATE
  } else {
    ANNOTATION_SUBMIT_CREATE
  }
  let client = prepared.handle.library.client
  guard !prepared.running && prepared.result is None else {
    raise diagnostic(InputError, operation~)
  }
  guard client.service == grant.service && self.server_id.0 == grant.server_id.0 else {
    raise diagnostic(InstanceChanged, operation~)
  }
  guard is_not_write_secret(self.server_id.0, grant, prepared.token) &&
    is_not_write_secret(self.parent.0, grant, prepared.token) &&
    self.key.map(key => key.0) != Some(grant.key) &&
    !(self.library is Group(id) && id.0.to_string() == grant.key) else {
    raise diagnostic(InputError, operation~)
  }
  prepared.running = true
  defer {
    prepared.running = false
  }
  let fields = if self.key is Some(key) && self.version is Some(version) {
    let fields : Map[String, Json] = {
      "key": Json::string(key.0),
      "version": Json::number(version.0.to_double(), repr=version.0.to_string()),
    }
    for name, value in prepared.payload {
      fields[name] = value
    }
    fields
  } else {
    prepared.payload
  }
  let data : Json = [Json::object(fields)]
  let payload = @utf8.encode(data.stringify())
  let request : Request = {
    url: client.item_write_url(self.library),
    operation,
    headers: {
      "Zotero-Server-ID": self.server_id.0,
      "Zotero-API-Version": "3",
      "Zotero-API-Key": grant.key,
      "Content-Type": "application/json",
      "Content-Length": payload.length().to_string(),
    },
    require_instance_on_success: false,
  }
  if self.key is None {
    request.headers["Zotero-Write-Token"] = prepared.token
  }
  let before = async fn() -> Unit {
    wait_for_submission(self.server_id)
    guard !grant.used.val else { raise diagnostic(AuthRequired, operation~) }
  }
  client.dispatch(request, None, before~, () => {
    ignore(client.attachment_write_server())
    let items = prepared.handle.library.items()
    if self.key is Some(key) &&
      self.version is Some(version) &&
      prepared.original is Some(original) {
      let item = items.read_annotation_target(key, operation)
      let (parent, current) = item.annotation_state(operation)
      guard item.record_library_id() == prepared.attachment.record_library_id() &&
        item.server_id.0 == self.server_id.0 &&
        parent.0 == self.parent.0 else {
        raise diagnostic(InvalidResponse, operation~, status=200)
      }
      if item.version.0 != version.0 {
        prepared.result = Some(
          VersionConflict(
            self.compare_annotation(item.version, current, original),
          ),
        )
        return Some(())
      }
      guard current == original else {
        raise diagnostic(InvalidResponse, operation~, status=200)
      }
    }
    let parent = items.read_annotation_target(self.parent, operation)
    let (mode, mime) = parent.annotation_attachment(operation)
    guard parent.server_id.0 == self.server_id.0 &&
      parent.record_library_id() == prepared.attachment.record_library_id() &&
      parent.version.0 == self.parent_version.0 &&
      mode == self.mode &&
      mime == self.content_type else {
      raise diagnostic(InvalidResponse, operation~, status=200)
    }
    if submission_in_progress(self.server_id) || client.remaining() > 0 {
      return None
    }
    serialize_submission(self.server_id, () => {
      guard !grant.used.val else { raise diagnostic(AuthRequired, operation~) }
      if client.remaining() > 0 {
        return None
      }
      self.send_annotation(grant, request, payload)
      prepared.result.map(_ => ())
    })
  })
  if @async.is_being_cancelled() {
    @async.pause()
  }
  match prepared.result {
    Some(Unknown(info)) if info.failure.reason != InstanceChanged => {
      let check = self.recheck_annotation(grant)
      prepared.result = Some(Unknown({ ..info, check, }))
    }
    Some(VersionConflict(NotChecked)) =>
      prepared.result = Some(VersionConflict(self.recheck_annotation(grant)))
    _ => ()
  }
  prepared.result.unwrap()
}

///|
async fn AnnotationPreview::send_annotation(
  self : AnnotationPreview,
  grant : Authorization,
  request : Request,
  payload : Bytes,
) -> Unit {
  let prepared = self.prepared
  let client = prepared.handle.library.client
  let operation = request.operation
  let mut status = None
  let reply = @async.with_timeout(client.timeout, () => {
    let wire = (client.open_creation)(client.service, request)
    defer (wire.close)()
    if client.remaining() > 0 {
      return None
    }
    // A pending cancellation must not spend a grant or mark possible dispatch.
    if @async.is_being_cancelled() {
      @async.pause()
    }
    guard !grant.used.val else { raise diagnostic(AuthRequired, operation~) }
    if !grant.remember {
      grant.used.val = true
    }
    let ClientError(pending) = diagnostic(Connection, operation~)
    prepared.result = Some(self.annotation_unknown(pending))
    mark_submission_dispatched(self.server_id)
    (wire.start)()
    (wire.write)(payload)
    let response = (wire.response)()
    status = Some(response.status)
    if response.has_creation_report(self.server_id) {
      let ClientError(reading) = diagnostic(Connection, operation~, status?)
      prepared.result = Some(self.annotation_unknown(reading))
      Some({ ..response, body: (wire.read)(), })
    } else {
      Some(response)
    }
  }) catch {
    e => {
      let error = diagnostic(transport_reason(e), operation~, status?)
      if prepared.result is Some(_) {
        let ClientError(failure) = error
        prepared.result = Some(self.annotation_unknown(failure))
      }
      if @async.is_being_cancelled() {
        raise e
      }
      if prepared.result is None {
        if e is ClientError(_) {
          raise e
        }
        raise error
      }
      return
    }
  }
  guard reply is Some(reply) else { return }
  match client.classify_creation_reply(self.server_id, reply, operation) {
    CreationReport =>
      prepared.result = Some(
        self.decode_annotation_receipt(reply, grant, operation) catch {
          _ => {
            let ClientError(failure) = diagnostic(
              InvalidResponse,
              operation~,
              status=reply.status,
            )
            self.annotation_unknown(failure)
          }
        },
      )
    RejectedRequest(failure) => {
      prepared.result = Some(Rejected(failure))
      raise ClientError(failure)
    }
    UnconfirmedRequest(failure) =>
      prepared.result = Some(self.annotation_unknown(failure))
  }
}

///|
fn AnnotationPreview::decode_annotation_receipt(
  self : AnnotationPreview,
  reply : Reply,
  grant : Authorization,
  operation : String,
) -> AnnotationWriteOutcome raise {
  let doc = parse_creation_report(reply.body)
  guard creation_report_maps(doc, reply) is Some(maps) else {
    fail("invalid annotation receipt")
  }
  if self.key is Some(key) &&
    maps.successful.is_empty() &&
    maps.success.is_empty() &&
    maps.failed.is_empty() &&
    maps.unchanged.length() == 1 &&
    maps.unchanged.get("0") == Some(Json::string(key.0)) {
    return Unchanged
  }
  if maps.successful.is_empty() &&
    maps.success.is_empty() &&
    maps.unchanged.is_empty() &&
    maps.failed.length() == 1 &&
    maps.failed.get("0")
    is Some(
      {
        "key": String(key),
        "message": String(_),
        "code": Number(_, ..) as code,
        ..
      },
    ) &&
    key == self.key.map(key => key.0).unwrap_or("") {
    let code = @string.parse_int(code.stringify(), radix=10)
    if code == 404 {
      return Missing
    }
    if code == 400 {
      let ClientError(failure) = diagnostic(
        HttpError,
        operation~,
        status=reply.status,
      )
      return self.annotation_unknown(failure, item_code=code)
    }
    if code == 412 {
      return VersionConflict(NotChecked)
    }
    return Failed(code)
  }
  guard maps.successful.length() == 1 &&
    maps.success.length() == 1 &&
    maps.unchanged.is_empty() &&
    maps.failed.is_empty() &&
    maps.success.get("0") is Some(String(key)) &&
    is_not_write_secret(key, grant, self.prepared.token) &&
    maps.successful.get("0") is Some(raw) else {
    fail("invalid annotation receipt")
  }
  let item = decode_item(raw, self.server_id, library=self.library)
  let data = item.annotation_data(operation)
  guard item.key.0 == key &&
    key != self.parent.0 &&
    item.record_library_id() == self.prepared.attachment.record_library_id() &&
    reply.headers.get("Last-Modified-Version") is Some(header) &&
    item.version.0 <= @string.parse_int64(header, radix=10) &&
    item.data is Annotation &&
    item.parent_key(operation~).map(parent => parent.0) == Some(self.parent.0) &&
    annotation_fields_match(data, self.prepared.expected_fields, operation) else {
    fail("wrong annotation receipt")
  }
  if self.key is Some(previous_key) &&
    self.version is Some(version) &&
    self.prepared.original is Some(original) {
    guard key == previous_key.0 &&
      item.version.0 > version.0 &&
      data.get("annotationType") == self.expected_annotation_type(original) else {
      fail("wrong updated annotation")
    }
    return Updated(item.key, item.version)
  }
  guard annotation_empty_omissions(
    data,
    self.prepared.expected_fields,
    operation,
  ) else {
    fail("unexpected annotation text in receipt")
  }
  Created(item.key, item.version)
}

///|
fn annotation_empty_omissions(
  data : Map[String, Json],
  target : Map[String, Json],
  operation : String,
) -> Bool raise ClientError {
  for
    name in [
      "annotationText", "annotationComment", "annotationPageLabel", "annotationAuthorName",
    ] {
    if !target.contains(name) &&
      annotation_read_text(data, name, operation) != "" {
      return false
    }
  }
  true
}

///|
fn annotation_read_text(
  data : Map[String, Json],
  name : String,
  operation : String,
) -> String raise ClientError {
  let invalid = diagnostic(InvalidResponse, operation~, status=200)
  let value = match data.get(name) {
    None => None
    Some(String(value)) => Some(value)
    _ => raise invalid
  }
  annotation_text_input(value, invalid).unwrap_or("")
}

///|
fn annotation_fields_match(
  data : Map[String, Json],
  target : Map[String, Json],
  operation : String,
) -> Bool raise ClientError {
  for name, value in target {
    match name {
      "annotationText"
      | "annotationComment"
      | "annotationPageLabel"
      | "annotationAuthorName" =>
        if Json::string(annotation_read_text(data, name, operation)) != value {
          return false
        }
      _ => if data.get(name) != Some(value) { return false }
    }
  }
  true
}
