///|
/// An immutable subset of editable attachment metadata. Omission leaves the
/// field untouched; link mode, parent and file information are not editable.
///
/// ```mbt check
/// test {
///   ignore(@zotctl.AttachmentEdit::new(title="New title"))
/// }
/// ```
struct AttachmentEdit {
  title : String?
  url : String?
  content_type : String?
}

///|
/// Validate proposed fields offline. Supply at least one field.
///
/// ```mbt check
/// test {
///   ignore(
///     @zotctl.AttachmentEdit::new(title="Summary", content_type="text/plain"),
///   )
/// }
/// ```
pub fn AttachmentEdit::new(
  title? : String,
  url? : String,
  content_type? : String,
) -> AttachmentEdit raise ClientError {
  guard title is Some(_) || url is Some(_) || content_type is Some(_) else {
    raise diagnostic(InputError, operation=ATTACHMENT_UPDATE)
  }
  {
    title: match title {
      Some(title) => Some(attachment_title(title))
      None => None
    },
    url: match url {
      Some(url) => Some(attachment_url(url))
      None => None
    },
    content_type: attachment_optional_content_type(content_type),
  }
}

///|
const ATTACHMENT_UPDATE = "attachments.update"

///|
/// Strictly read an existing attachment in the selected library, validate the
/// proposed edit against its mode, and calculate redacted changes. An empty
/// change list needs no permission and does not write.
///
/// ```mbt check
/// test {
///   let preview : async (@zotctl.ItemKey) -> @zotctl.AttachmentPreview = key => {
///     let edit = @zotctl.AttachmentEdit::new(title="Summary")
///     @zotctl.Client::new()
///     .personal_library()
///     .attachments()
///     .preview_update(key, edit)
///   }
///   ignore(preview)
/// }
/// ```
pub async fn Attachments::preview_update(
  self : Attachments,
  key : ItemKey,
  edit : AttachmentEdit,
) -> AttachmentPreview {
  let client = self.library.client
  let info = client.attachment_write_server()
  let item = self.library.items().read_record(key, ATTACHMENT_UPDATE)
  let (mode, parent, data) = item.attachment_update_state()
  guard !(mode == "linked_url" && edit.content_type is Some(_)) &&
    !((mode == "linked_file" || mode == "imported_file") && edit.url is Some(_)) else {
    raise diagnostic(InputError, operation=ATTACHMENT_UPDATE, item_key=key)
  }
  let fields = []
  let previously_set = []
  let changes : Map[String, AttachmentChange] = Map([])
  for
    (wire, display, proposed) in [
      ("title", "title", edit.title),
      ("url", "url", edit.url),
      ("contentType", "content_type", edit.content_type),
    ] {
    if proposed is Some(value) {
      let previous = attachment_text(data, wire)
      if previous != Some(value) {
        fields.push(display)
        if previous is Some(_) {
          previously_set.push(display)
        }
        changes[wire] = { before: previous, after: value, }
      }
    }
  }
  {
    server_id: info.server_id,
    library: self.library.target_id(),
    mode,
    parent,
    parent_version: None,
    key: Some(key),
    version: Some(item.version),
    fields: ReadOnlyArray::from_array(fields),
    previously_set: ReadOnlyArray::from_array(previously_set),
    submission: {
      client,
      intent: Update(changes),
      library_record_id: Some(item.record_library_id()),
      token: "",
      running: false,
      result: if fields.is_empty() {
        Some(Unchanged)
      } else {
        None
      },
    },
  }
}

///|
fn Item::attachment_update_state(
  self : Item,
) -> (String, ItemKey?, Map[String, Json]) raise ClientError {
  let key = self.key
  let operation = ATTACHMENT_UPDATE
  let invalid = diagnostic(
    InvalidResponse,
    operation~,
    status=200,
    item_key=key,
  )
  guard self.version.0 > 0L &&
    self.version.0 <= 9007199254740991L &&
    self.raw is { "data": Object(data), .. } else {
    raise invalid
  }
  guard self.data is Attachment &&
    data.get("deleted") != Some(Json::boolean(true)) else {
    raise diagnostic(InputError, operation~, status=200, item_key=key)
  }
  guard data.get("deleted") is (None | Some(False)) &&
    data.get("linkMode") is Some(String(mode)) else {
    raise invalid
  }
  guard mode
    is ("linked_url" | "linked_file" | "imported_file" | "imported_url") &&
    !(mode == "linked_file" && self.library is Group(_)) else {
    raise diagnostic(InputError, operation~, status=200, item_key=key)
  }
  (mode, self.parent_key(operation~), data)
}

///|
fn attachment_text(
  data : Map[String, Json],
  key : String,
) -> String? raise ClientError {
  match data.get(key) {
    None => None
    Some(String(value)) =>
      Some(if key == "title" { value.trim().to_owned() } else { value })
    _ =>
      raise diagnostic(InvalidResponse, operation=ATTACHMENT_UPDATE, status=200)
  }
}

///|
fn AttachmentPreview::compare_attachment(
  self : AttachmentPreview,
  item : Item,
  changes : Map[String, AttachmentChange],
) -> AttachmentWriteCheck raise ClientError {
  guard self.has_attachment_library_id(item) else {
    raise diagnostic(InvalidResponse, operation=ATTACHMENT_UPDATE, status=200)
  }
  let (mode, parent, data) = item.attachment_update_state()
  let same_identity = mode == self.mode &&
    parent.map(k => k.0) == self.parent.map(k => k.0)
  let mut matches_before = same_identity
  let mut matches_after = same_identity
  for name, change in changes {
    let value = attachment_text(data, name)
    if value != change.before {
      matches_before = false
    }
    if value != Some(change.after) {
      matches_after = false
    }
  }
  Current(item.version, matches_before, matches_after)
}

///|
async fn AttachmentPreview::recheck_attachment(
  self : AttachmentPreview,
  items : Items,
  grant : Authorization,
) -> AttachmentWriteCheck {
  let check = try {
    let info = self.submission.client.discover_server(strict_instance=true)
    guard info.server_id.0 == self.server_id.0 else { return NotChecked }
    match self.submission.intent {
      Create(draft) => self.find_attachment_candidates(items, draft, grant)
      Update(changes) =>
        match
          items.read_detail(
            self.key.unwrap(),
            None,
            ATTACHMENT_UPDATE,
            require_instance_on_success=true,
            require_instance_on_not_found=true,
          ) {
          Modified(item) => self.compare_attachment(item, changes)
          NotModified => NotChecked
        }
    }
  } catch {
    ClientError(f) if f.reason == NotFound => Missing
    e => {
      if @async.is_being_cancelled() {
        raise e
      }
      NotChecked
    }
  }
  check
}
