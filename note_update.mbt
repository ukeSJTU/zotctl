///|
/// The result of one strict note replacement.
pub enum NoteUpdateOutcome {
  Updated(ObjectVersion)
  Unchanged
  NotFound
  Failed(Int32)
  Rejected(Failure)
  Unknown(UnconfirmedNoteUpdate)
  VersionConflict(NoteUpdateCheck)
}

///|
/// Current, validated note state compared with the original preview.
pub struct NoteUpdateCurrent {
  version : ObjectVersion
  same_parent : Bool
  matches_before : Bool
  matches_after : Bool
}

///|
/// Read-only evidence, not attribution of a write to this operation. `Missing`
/// means the original detail path returned a 404 with the matching instance.
/// For a group, the group itself may be missing; this does not prove the note
/// was deleted or change the original conflict or unknown outcome.
pub enum NoteUpdateCheck {
  NotChecked
  Missing
  Current(NoteUpdateCurrent)
}

///|
/// Evidence for a possibly dispatched update. A matching read does not prove
/// that this operation saved the note.
pub struct UnconfirmedNoteUpdate {
  index : Int32
  server_id : ServerId
  library : LibraryId
  key : ItemKey
  version : ObjectVersion
  failure : Failure
  check : NoteUpdateCheck
}

///|
struct NoteUpdateOperation {
  notes : Notes
  preview : NoteUpdatePreview
  mut running : Bool
  mut result : NoteUpdateOutcome?
}

///|
/// Prepare a strict replacement from a preview without connecting or changing
/// the selected personal or group library. The preview is neither a reservation
/// nor authorization; its bodies are sensitive.
///
/// ```mbt check
/// test {
///   let client = @zotctl.Client::new()
///   let replace : async (@zotctl.ItemKey) -> @zotctl.NoteUpdateOutcome = key => {
///     let notes = client.personal_library().notes()
///     let preview = notes.preview_update(key, Text("Summary & next steps"))
///     let operation = notes.update(preview)
///     let grant = client.authorize("Reading notes")
///     operation.submit(grant)
///   }
///   ignore(replace)
/// }
/// ```
pub fn Notes::update(
  self : Notes,
  preview : NoteUpdatePreview,
) -> NoteUpdateOperation {
  { notes: self, preview, running: false, result: None, }
}

///|
/// Inspect the outcome so far, even after a cancelled submission. `None`
/// means no possible dispatch and no definitive result. `Unknown` must not
/// be replayed, even if a check found a note matching the proposed body.
///
/// ```mbt check
/// test {
///   let confirmed : (@zotctl.NoteUpdateOperation) -> Bool = operation => {
///     operation.outcome() is Some(Updated(_) | Unchanged)
///   }
///   ignore(confirmed)
/// }
/// ```
pub fn NoteUpdateOperation::outcome(
  self : NoteUpdateOperation,
) -> NoteUpdateOutcome? {
  self.result
}

///|
const NOTE_UPDATE = "notes.update"

///|
/// Recheck the live note in the selected personal or group library and attempt
/// one replacement at the original positive object version using `grant`. A
/// preview from another library raises `LibraryMismatch` before any request or
/// use of the grant. Authorization does not establish edit permission or
/// eliminate races. The service may normalize HTML. Whole-request refusals
/// raise `ClientError` and are retained as `Rejected`. After possible dispatch
/// or a terminal result, the operation cannot be submitted again.
///
/// ```mbt check
/// test {
///   let submit = async fn(
///     operation : @zotctl.NoteUpdateOperation,
///     grant : @zotctl.Authorization,
///   ) -> @zotctl.NoteUpdateOutcome {
///     operation.submit(grant)
///   }
///   ignore(submit)
/// }
/// ```
pub async fn NoteUpdateOperation::submit(
  self : NoteUpdateOperation,
  grant : Authorization,
) -> NoteUpdateOutcome {
  let target = self.notes.library.target_id()
  let preview = self.preview
  guard target.same_library(preview.library) else {
    raise diagnostic(LibraryMismatch, operation=NOTE_UPDATE)
  }
  let client = self.notes.library.client
  guard !self.running && self.result is None else {
    raise diagnostic(InputError, operation=NOTE_UPDATE)
  }
  guard !preview.key.0.contains(grant.key) &&
    !preview.server_id.0.contains(grant.key) &&
    !(target is Group(group) && group.0.to_string().contains(grant.key)) else {
    raise diagnostic(InputError, operation=NOTE_UPDATE)
  }
  guard client.service == grant.service &&
    preview.server_id.0 == grant.server_id.0 else {
    raise diagnostic(InstanceChanged, operation=NOTE_UPDATE)
  }
  self.running = true
  defer {
    self.running = false
  }
  grant.require_unused_for_update()
  let data : Json = [
    {
      "key": preview.key.0,
      "version": Json::number(
        preview.version.0.to_double(),
        repr=preview.version.0.to_string(),
      ),
      "note": preview.after,
    },
  ]
  let payload = @utf8.encode(data.stringify())
  let request : Request = {
    url: client.item_write_url(target),
    operation: NOTE_UPDATE,
    headers: {
      "Zotero-API-Version": "3",
      "Zotero-Server-ID": preview.server_id.0,
      "Zotero-API-Key": grant.key,
      "Content-Type": "application/json",
      "Content-Length": payload.length().to_string(),
    },
    require_instance_on_success: false,
  }
  let before = async fn() -> Unit {
    wait_for_submission(grant.server_id)
    grant.require_unused_for_update()
  }
  client.dispatch(request, None, before~, () => {
    let current = self.reread(grant)
    // Do not hold the submission gate during a read or cooldown. If a
    // competitor acquired it during the pre-read, discard that observation.
    if submission_in_progress(grant.server_id) || client.remaining() > 0 {
      return None
    }
    serialize_submission(grant.server_id, () => {
      grant.require_unused_for_update()
      if client.remaining() > 0 {
        return None
      }
      if current.version.0 != preview.version.0 {
        self.result = Some(VersionConflict(Current(current)))
      } else {
        guard current.matches_before && current.same_parent else {
          raise diagnostic(InvalidResponse, operation=NOTE_UPDATE)
        }
        if !preview.changed {
          self.result = Some(Unchanged)
        } else {
          self.send_update(grant, request, payload)
        }
      }
      if self.result is None {
        None
      } else {
        Some(())
      }
    })
  })
  match self.result {
    Some(VersionConflict(NotChecked)) => {
      let check = self.reconcile()
      self.result = Some(VersionConflict(check))
    }
    Some(Unknown(info)) if info.failure.reason != InstanceChanged => {
      let check = self.reconcile()
      self.result = Some(Unknown({ ..info, check, }))
    }
    _ => ()
  }
  self.result.unwrap()
}

///|
fn Authorization::require_unused_for_update(
  self : Authorization,
) -> Unit raise ClientError {
  guard !self.used.val else {
    raise diagnostic(AuthRequired, operation=NOTE_UPDATE)
  }
}

///|
async fn NoteUpdateOperation::reread(
  self : NoteUpdateOperation,
  grant : Authorization,
) -> NoteUpdateCurrent {
  let client = self.notes.library.client
  let preview = self.preview
  let info = client.server_info()
  guard info.server_id.0 == preview.server_id.0 &&
    info.server_id.0 == grant.server_id.0 else {
    raise diagnostic(InstanceChanged, operation=NOTE_UPDATE)
  }
  let item = self.notes.library
    .items()
    .get_detail(preview.key, require_instance_on_success=true)
  let (body, parent) = item.note_update_snapshot(operation=NOTE_UPDATE)
  preview.compare(item.version, body, parent)
}

///|
fn NoteUpdatePreview::compare(
  self : NoteUpdatePreview,
  version : ObjectVersion,
  body : String,
  parent : ItemKey?,
) -> NoteUpdateCurrent {
  {
    version,
    same_parent: parent.map(k => k.0) == self.parent.map(k => k.0),
    matches_before: body == self.before,
    matches_after: body == self.after,
  }
}

///|
fn NoteUpdateOperation::uncertain(
  self : NoteUpdateOperation,
  reason : Reason,
  status? : Int32,
  delay? : BigInt,
) -> NoteUpdateOutcome {
  let ClientError(failure) = diagnostic(
    reason,
    status?,
    delay?,
    operation=NOTE_UPDATE,
  )
  Unknown({
    index: 0,
    server_id: self.preview.server_id,
    library: self.preview.library,
    key: self.preview.key,
    version: self.preview.version,
    failure,
    check: NotChecked,
  })
}

///|
async fn NoteUpdateOperation::send_update(
  self : NoteUpdateOperation,
  grant : Authorization,
  request : Request,
  payload : Bytes,
) -> Unit {
  let client = self.notes.library.client
  let mut status = None
  let reply = @async.with_timeout(client.timeout, () => {
    let wire = (client.open_creation)(client.service, request) catch {
      e => {
        if @async.is_being_cancelled() {
          raise e
        }
        raise diagnostic(transport_reason(e), operation=NOTE_UPDATE)
      }
    }
    defer (wire.close)()
    grant.require_unused_for_update()
    if client.remaining() > 0 {
      return None
    }
    if !grant.remember {
      grant.used.val = true
    }
    self.result = Some(self.uncertain(Connection))
    mark_submission_dispatched(grant.server_id)
    (wire.start)()
    (wire.write)(payload)
    let reply = (wire.response)()
    status = Some(reply.status)
    Some(
      if reply.has_creation_report(self.preview.server_id) {
        self.result = Some(self.uncertain(Connection, status?))
        { ..reply, body: (wire.read)(), }
      } else {
        reply
      },
    )
  }) catch {
    e => {
      let reason = transport_reason(e)
      if self.result is Some(_) {
        self.result = Some(self.uncertain(reason, status?))
      }
      if @async.is_being_cancelled() {
        raise e
      }
      if self.result is None {
        if e is ClientError(_) {
          raise e
        }
        raise diagnostic(reason, operation=NOTE_UPDATE, status?)
      }
      return
    }
  }
  guard reply is Some(reply) else { return }
  match
    client.classify_creation_reply(self.preview.server_id, reply, NOTE_UPDATE) {
    CreationReport =>
      self.result = Some(
        self.decode_update_report(reply) catch {
          _ => self.uncertain(InvalidResponse, status=reply.status)
        },
      )
    UnconfirmedRequest(f) if reply.status != 412 || f.reason == InstanceChanged =>
      self.result = Some(
        self.uncertain(
          f.reason,
          status?=f.http_status,
          delay?=f.retry_after_seconds,
        ),
      )
    UnconfirmedRequest(f) => self.reject({ ..f, reason: InstanceChanged, })
    RejectedRequest(f) => self.reject(f)
  }
}

///|
fn NoteUpdateOperation::reject(
  self : NoteUpdateOperation,
  failure : Failure,
) -> Unit raise ClientError {
  self.result = Some(Rejected(failure))
  raise ClientError(failure)
}

///|
fn NoteUpdateOperation::decode_update_report(
  self : NoteUpdateOperation,
  reply : Reply,
) -> NoteUpdateOutcome raise {
  let preview = self.preview
  guard reply.has_creation_report(preview.server_id) else {
    fail("missing update report")
  }
  let doc = parse_creation_report(reply.body)
  guard creation_report_maps(doc, reply) is Some(maps) else {
    fail("invalid update report")
  }
  let key = Json::string(preview.key.0)
  if maps.successful.is_empty() && maps.success.is_empty() {
    if maps.failed.is_empty() &&
      maps.unchanged.length() == 1 &&
      maps.unchanged.get("0") == Some(key) {
      return Unchanged
    }
    if maps.unchanged.is_empty() &&
      maps.failed.length() == 1 &&
      maps.failed.get("0")
      is Some(
        {
          "key": actual,
          "message": String(_),
          "code": Number(_, ..) as code,
          ..
        },
      ) &&
      actual == key &&
      decimal(code.stringify()) is Some(n) &&
      n is (400..<600) {
      return match n {
        404 => NotFound
        412 => VersionConflict(NotChecked)
        _ => Failed(n)
      }
    }
  }
  guard maps.successful.length() == 1 &&
    maps.success.length() == 1 &&
    maps.unchanged.is_empty() &&
    maps.failed.is_empty() &&
    maps.successful.get("0") is Some(raw) &&
    maps.success.get("0") == Some(key) &&
    reply.headers.get("Last-Modified-Version") is Some(library_version) else {
    fail("invalid update report")
  }
  let library_version = @string.parse_int64(library_version, radix=10)
  let item = decode_item(raw, preview.server_id, library=preview.library)
  let (_, parent) = item.note_update_snapshot()
  guard item.key.0 == preview.key.0 &&
    parent.map(k => k.0) == preview.parent.map(k => k.0) &&
    item.version.0 > preview.version.0 &&
    item.version.0 <= library_version else {
    fail("invalid updated note")
  }
  Updated(item.version)
}

///|
async fn NoteUpdateOperation::reconcile(
  self : NoteUpdateOperation,
) -> NoteUpdateCheck {
  let client = self.notes.library.client
  let preview = self.preview
  let info = client.server_info() catch {
    e => {
      if @async.is_being_cancelled() {
        raise e
      }
      return NotChecked
    }
  }
  guard info.server_id.0 == preview.server_id.0 else { return NotChecked }
  let detail = self.notes.library
    .items()
    .read_detail(
      preview.key,
      None,
      GET_ITEM,
      require_instance_on_success=true,
      require_instance_on_not_found=true,
    ) catch {
      ClientError({ reason: Reason::NotFound, .. }) => return Missing
      e => {
        if @async.is_being_cancelled() {
          raise e
        }
        return NotChecked
      }
    }
  guard detail is Modified(item) else { return NotChecked }
  let (body, parent) = item.note_update_snapshot() catch {
    _ => return NotChecked
  }
  Current(preview.compare(item.version, body, parent))
}
