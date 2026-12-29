///|
/// Read-only, redacted description of an attachment creation or edit. This is
/// not a reservation or a guarantee of write permission. `previously_set`
/// lists the changed fields with an existing value; their values stay private.
///
/// ```mbt check
/// test {
///   let fields : (@zotctl.AttachmentPreview) -> ReadOnlyArray[String] = p => {
///     p.fields
///   }
///   ignore(fields)
/// }
/// ```
pub struct AttachmentPreview {
  server_id : ServerId
  library : LibraryId
  mode : String
  parent : ItemKey?
  parent_version : ObjectVersion?
  key : ItemKey?
  version : ObjectVersion?
  fields : ReadOnlyArray[String]
  previously_set : ReadOnlyArray[String]
  priv submission : AttachmentSubmission
}

///|
priv struct AttachmentSubmission {
  client : Client
  intent : AttachmentIntent
  library_record_id : String?
  token : String
  mut running : Bool
  mut result : AttachmentWriteOutcome?
}

///|
priv enum AttachmentIntent {
  Create(AttachmentDraft)
  Update(Map[String, AttachmentChange])
}

///|
priv struct AttachmentChange {
  before : String?
  after : String
}

///|
/// Discover the target for an immutable attachment draft without authorization
/// or a write. Attachment field values are deliberately omitted from the summary.
///
/// ```mbt check
/// test {
///   let preview : async () -> @zotctl.AttachmentPreview = () => {
///     let draft = @zotctl.AttachmentDraft::linked_url(
///       "Example", "https://example.invalid/",
///     )
///     @zotctl.Client::new().personal_library().attachments().preview_create(draft)
///   }
///   ignore(preview)
/// }
/// ```
pub async fn Attachments::preview_create(
  self : Attachments,
  draft : AttachmentDraft,
) -> AttachmentPreview {
  let library = self.library.target_id()
  guard !(draft.target is Local(_) && library is Group(_)) else {
    raise diagnostic(InputError, operation="attachments.preview_create")
  }
  let info = self.library.client.attachment_write_server()
  let parent = self.library.items().read_attachment_parent(draft.parent)
  let parent_version = parent.map(item => item.version)
  {
    server_id: info.server_id,
    library,
    mode: draft.target.mode(),
    parent: draft.parent,
    parent_version,
    key: None,
    version: None,
    fields: draft.creation_fields(),
    previously_set: ReadOnlyArray::from_array([]),
    submission: {
      client: self.library.client,
      intent: Create(draft),
      library_record_id: parent.map(item => item.record_library_id()),
      token: creation_token(),
      running: false,
      result: None,
    },
  }
}

///|
async fn Client::attachment_write_server(self : Client) -> ServerInfo {
  let info = self.discover_server(strict_instance=true)
  // Unlike raw SDK reads, write previews and recovery echo the instance as
  // controlled CLI metadata. Refuse IDs that could carry a path or URL.
  guard info.server_id.0
    .iter()
    .all(c => c is ('a'..<='z' | 'A'..<='Z' | '0'..<='9' | '-' | '_' | ':')) else {
    raise diagnostic(InvalidResponse, operation="server_info", status=200)
  }
  info
}

///|
fn AttachmentDraft::creation_fields(
  self : AttachmentDraft,
) -> ReadOnlyArray[String] {
  let fields = []
  for name in self.creation_payload().keys() {
    match name {
      "itemType" | "linkMode" | "parentItem" => ()
      "contentType" => fields.push("content_type")
      _ => fields.push(name)
    }
  }
  ReadOnlyArray::from_array(fields)
}

///|
/// The result of submitting one attachment record. Unknown does not mean the
/// record was rolled back; do not replay a submission with this result.
///
/// ```mbt check
/// test {
///   let confirmed : (@zotctl.AttachmentWriteOutcome) -> Bool = result => {
///     result is Created(_, _)
///   }
///   ignore(confirmed)
/// }
/// ```
pub enum AttachmentWriteOutcome {
  Created(ItemKey, ObjectVersion)
  Updated(ItemKey, ObjectVersion)
  Unchanged
  VersionConflict(AttachmentWriteCheck)
  Failed(Int32)
  Rejected(Failure)
  Unknown(UnconfirmedAttachmentWrite)
}

///|
/// Read-only observations after a conflict or uncertain write. `Current`
/// carries the observed version, then whether the edited fields and record
/// identity match the before and after states, respectively. Neither a
/// matching current record nor a candidate key proves this operation wrote.
/// `Candidates` carries the observed keys and whether the check was complete.
///
/// ```mbt check
/// test {
///   let checked : (@zotctl.AttachmentWriteCheck) -> Bool = result => {
///     !(result is NotChecked)
///   }
///   ignore(checked)
/// }
/// ```
pub enum AttachmentWriteCheck {
  NotChecked
  Missing
  Current(ObjectVersion, Bool, Bool)
  Candidates(ReadOnlyArray[ItemKey], Bool)
}

///|
/// Evidence of possible dispatch. `key` and `version` identify the original
/// update target, not a confirmed new state.
///
/// ```mbt check
/// test {
///   let failure = (e : @zotctl.UnconfirmedAttachmentWrite) => e.failure
///   ignore(failure)
/// }
/// ```
pub struct UnconfirmedAttachmentWrite {
  index : Int32
  server_id : ServerId
  library : LibraryId
  parent : ItemKey?
  key : ItemKey?
  version : ObjectVersion?
  failure : Failure
  item_code : Int32?
  check : AttachmentWriteCheck
}

///|
fn AttachmentPreview::uncertain(
  self : AttachmentPreview,
  failure : Failure,
  item_code? : Int32,
) -> AttachmentWriteOutcome {
  Unknown({
    index: 0,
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
/// Inspect the result, including after cancellation. `None` means no possible
/// dispatch and no definitive result yet.
///
/// ```mbt check
/// test {
///   let inspect = (p : @zotctl.AttachmentPreview) => p.outcome()
///   ignore(inspect)
/// }
/// ```
pub fn AttachmentPreview::outcome(
  self : AttachmentPreview,
) -> AttachmentWriteOutcome? {
  self.submission.result
}

///|
/// Submit the immutable creation or edit once to the original client, instance
/// and library. Authorization is not proof of write permission. A request
/// rejection can raise `ClientError` and is retained as `Rejected`; inspect
/// `outcome` after possible dispatch, including after cancellation.
///
/// ```mbt check
/// test {
///   let submit = async fn(
///     p : @zotctl.AttachmentPreview,
///     grant : @zotctl.Authorization,
///   ) {
///     p.submit(grant)
///   }
///   ignore(submit)
/// }
/// ```
pub async fn AttachmentPreview::submit(
  self : AttachmentPreview,
  grant : Authorization,
) -> AttachmentWriteOutcome {
  let operation = if self.key is None {
    "attachments.create"
  } else {
    ATTACHMENT_UPDATE
  }
  let submission = self.submission
  if self.fields.is_empty() && submission.result is Some(Unchanged) {
    return Unchanged
  }
  let client = submission.client
  guard !submission.running && submission.result is None else {
    raise diagnostic(InputError, operation~)
  }
  guard client.service == grant.service && self.server_id.0 == grant.server_id.0 else {
    raise diagnostic(InstanceChanged, operation~)
  }
  guard is_not_write_secret(self.server_id.0, grant, submission.token) &&
    !(self.library is Group(id) && id.0.to_string() == grant.key) &&
    self.key.map(k => k.0) != Some(grant.key) &&
    self.parent.map(k => k.0) != Some(grant.key) else {
    raise diagnostic(InputError, operation~)
  }
  submission.running = true
  defer {
    submission.running = false
  }
  let fields = match submission.intent {
    Create(draft) => draft.creation_payload()
    Update(changes) => {
      let version = self.version.unwrap().0
      let fields : Map[String, Json] = {
        "key": self.key.unwrap().0,
        "version": Json::number(version.to_double(), repr=version.to_string()),
      }
      for name, change in changes {
        fields[name] = Json::string(change.after)
      }
      fields
    }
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
  if submission.intent is Create(_) {
    request.headers["Zotero-Write-Token"] = submission.token
  }
  let items = (match self.library {
    Personal => client.personal_library()
    Group(id) => client.group_library(id)
  }).items()
  let before = async fn() -> Unit {
    wait_for_submission(self.server_id)
    guard !grant.used.val else { raise diagnostic(AuthRequired, operation~) }
  }
  client.dispatch(request, None, before~, () => {
    let info = client.server_info()
    guard info.server_id.0 == self.server_id.0 else {
      raise diagnostic(InstanceChanged, operation~)
    }
    let observed = match submission.intent {
      Create(_) => {
        if items.read_attachment_parent(self.parent) is Some(parent) &&
          !self.has_attachment_library_id(parent) {
          raise diagnostic(InvalidResponse, operation~, status=200)
        }
        None
      }
      Update(changes) => {
        let item = items.read_record(self.key.unwrap(), operation)
        Some(self.compare_attachment(item, changes))
      }
    }
    if submission_in_progress(self.server_id) || client.remaining() > 0 {
      return None
    }
    serialize_submission(self.server_id, () => {
      guard !grant.used.val else { raise diagnostic(AuthRequired, operation~) }
      if client.remaining() > 0 {
        return None
      }
      match observed {
        Some(Current(version, _, _) as check) if Some(version.0) !=
          self.version.map(v => v.0) =>
          submission.result = Some(VersionConflict(check))
        Some(Current(_, false, _)) =>
          raise diagnostic(InvalidResponse, operation~, status=200)
        _ => self.send_attachment(grant, request, payload)
      }
      if submission.result is None {
        None
      } else {
        Some(())
      }
    })
  })
  match submission.result {
    Some(VersionConflict(NotChecked)) =>
      submission.result = Some(
        VersionConflict(self.recheck_attachment(items, grant)),
      )
    Some(Unknown(info)) if info.failure.reason != InstanceChanged => {
      let check = self.recheck_attachment(items, grant)
      submission.result = Some(Unknown({ ..info, check, }))
    }
    _ => ()
  }
  submission.result.unwrap()
}

///|
async fn AttachmentPreview::send_attachment(
  self : AttachmentPreview,
  grant : Authorization,
  request : Request,
  payload : Bytes,
) -> Unit {
  let submission = self.submission
  let client = submission.client
  let operation = request.operation
  let mut status = None
  let reply = @async.with_timeout(client.timeout, () => {
    let wire = (client.open_creation)(client.service, request)
    defer (wire.close)()
    if client.remaining() > 0 {
      return None
    }
    guard !grant.used.val else { raise diagnostic(AuthRequired, operation~) }
    if !grant.remember {
      grant.used.val = true
    }
    let ClientError(pending) = diagnostic(Connection, operation~)
    submission.result = Some(self.uncertain(pending))
    mark_submission_dispatched(self.server_id)
    (wire.start)()
    (wire.write)(payload)
    let reply = (wire.response)()
    status = Some(reply.status)
    if reply.has_creation_report(self.server_id) {
      let ClientError(reading) = diagnostic(Connection, operation~, status?)
      submission.result = Some(self.uncertain(reading))
      Some({ ..reply, body: (wire.read)(), })
    } else {
      Some(reply)
    }
  }) catch {
    e => {
      let error = diagnostic(transport_reason(e), operation~, status?)
      if submission.result is Some(_) {
        let ClientError(f) = error
        submission.result = Some(self.uncertain(f))
      }
      if @async.is_being_cancelled() {
        raise e
      }
      if submission.result is None {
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
      submission.result = Some(
        self.decode_attachment_receipt(reply, grant) catch {
          _ => {
            let ClientError(f) = diagnostic(
              InvalidResponse,
              operation~,
              status=reply.status,
            )
            self.uncertain(f)
          }
        },
      )
    RejectedRequest(f) => {
      submission.result = Some(Rejected(f))
      raise ClientError(f)
    }
    UnconfirmedRequest(f) if self.key is Some(_) &&
      reply.status == 412 &&
      f.reason != InstanceChanged => {
      let failure = { ..f, reason: InstanceChanged, }
      submission.result = Some(Rejected(failure))
      raise ClientError(failure)
    }
    UnconfirmedRequest(f) => submission.result = Some(self.uncertain(f))
  }
}

///|
fn AttachmentPreview::decode_attachment_receipt(
  self : AttachmentPreview,
  reply : Reply,
  grant : Authorization,
) -> AttachmentWriteOutcome raise {
  let doc = parse_creation_report(reply.body)
  guard creation_report_maps(doc, reply) is Some(maps) else {
    fail("invalid attachment receipt")
  }
  if maps.successful.is_empty() && maps.success.is_empty() {
    let key = self.key.map(k => k.0).unwrap_or("")
    if self.key is Some(_) &&
      maps.failed.is_empty() &&
      maps.unchanged.length() == 1 &&
      maps.unchanged.get("0") == Some(Json::string(key)) {
      return Unchanged
    }
    if maps.unchanged.is_empty() &&
      maps.failed.length() == 1 &&
      maps.failed.get("0")
      is Some(
        {
          "key": String(actual),
          "message": String(_),
          "code": Number(_, ..) as code,
          ..
        },
      ) &&
      actual == key &&
      decimal(code.stringify()) is Some(n) &&
      n is (400..<600) {
      return match n {
        400 => {
          let ClientError(f) = diagnostic(
            HttpError,
            operation=if self.key is None {
              "attachments.create"
            } else {
              ATTACHMENT_UPDATE
            },
            status=200,
          )
          self.uncertain(f, item_code=n)
        }
        412 if self.key is Some(_) => VersionConflict(NotChecked)
        _ => Failed(n)
      }
    }
  }
  guard maps.successful.length() == 1 &&
    maps.success.length() == 1 &&
    maps.failed.is_empty() &&
    maps.unchanged.is_empty() &&
    maps.success.get("0") is Some(String(key)) &&
    is_not_write_secret(key, grant, self.submission.token) &&
    maps.successful.get("0") is Some(raw) else {
    fail("invalid attachment receipt")
  }
  let item = decode_item(raw, self.server_id, library=self.library)
  guard self.has_attachment_library_id(item) &&
    item.key.0 == key &&
    item.data is Attachment &&
    item.raw is { "data": { "linkMode": String(mode), .. }, .. } &&
    mode == self.mode &&
    item.parent_key(operation="attachments.create").map(key => key.0) ==
    self.parent.map(key => key.0) else {
    fail("wrong attachment receipt")
  }
  guard item.version.0 > 0L &&
    item.version.0 <= 9007199254740991L &&
    reply.headers.get("Last-Modified-Version") is Some(header) &&
    item.version.0 <= @string.parse_int64(header, radix=10) else {
    fail("invalid attachment version")
  }
  if self.key is Some(expected) && self.version is Some(previous) {
    guard item.key.0 == expected.0 && item.version.0 > previous.0 else {
      fail("wrong updated attachment")
    }
    ignore(item.attachment_update_state())
    Updated(item.key, item.version)
  } else {
    Created(item.key, item.version)
  }
}

///|
fn AttachmentPreview::has_attachment_library_id(
  self : AttachmentPreview,
  item : Item,
) -> Bool {
  match self.submission.library_record_id {
    None => true
    Some(id) => item.record_library_id() == id
  }
}

///|
async fn Items::read_attachment_parent(
  self : Items,
  parent : ItemKey?,
) -> Item? {
  guard parent is Some(key) else { return None }
  let operation = "attachments.preview_create"
  let item = self.get_detail(key, require_instance_on_success=true)
  guard item.version.0 > 0L else {
    raise diagnostic(InvalidResponse, operation~, status=200, item_key=key)
  }
  ignore(item.note_parent_version(operation~))
  Some(item)
}
