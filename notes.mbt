///|
struct Notes {
  library : Library
}

///|
/// Obtain a note handle sharing the client's binding without connecting.
/// Preview and strictly replace an existing note in the selected personal or
/// group library. Submission requires explicit authorization. For note creation use
/// `Items::preview_create` and `Items::create`.
///
/// ```mbt check
/// test {
///   ignore(@zotctl.Client::new().personal_library().notes())
/// }
/// ```
pub fn Library::notes(self : Library) -> Notes {
  { library: self, }
}

///|
/// An observation of a proposed note replacement. Both bodies are sensitive HTML;
/// neither is sanitized. Do not log them or render them without checking trust.
pub struct NoteUpdatePreview {
  server_id : ServerId
  library : LibraryId
  key : ItemKey
  parent : ItemKey?
  version : ObjectVersion
  before : String
  after : String
  changed : Bool
}

///|
const PREVIEW_NOTE_UPDATE = "notes.preview_update"

///|
/// Rediscover the instance and read only the selected personal or group note.
/// A successful detail response must include the matching instance header.
/// The note must be live and have a positive object version. The preview
/// compares its stored HTML with the proposed replacement without moving it.
/// Text is escaped; pass Html only if you already trust it. `before` is
/// unsanitized: do not render it directly or log either body. `changed`
/// compares the strings, not how they render.
///
/// This read neither requests permission nor writes. It does not reserve the
/// observed version or guarantee later state. Use `Notes::update` on the same
/// library to prepare a replacement for explicit authorization and submission.
///
/// ```mbt check
/// test {
///   let notes = @zotctl.Client::new().personal_library().notes()
///   let key = @zotctl.ItemKey::parse("ABCD2345")
///   let preview : async () -> @zotctl.NoteUpdatePreview = () => {
///     notes.preview_update(key, Text("Summary & next steps"))
///   }
///   ignore(preview)
/// }
/// ```
pub async fn Notes::preview_update(
  self : Notes,
  key : ItemKey,
  body : NoteBody,
) -> NoteUpdatePreview {
  let after = body.to_html(PREVIEW_NOTE_UPDATE)
  ignore(self.library.client.server_info())
  let item = self.library
    .items()
    .get_detail(key, require_instance_on_success=true)
  let (before, parent) = item.note_update_snapshot()
  {
    server_id: item.server_id,
    library: item.library,
    key: item.key,
    parent,
    version: item.version,
    before,
    after,
    changed: before != after,
  }
}

///|
fn Item::note_update_snapshot(
  self : Item,
  operation~ : String = PREVIEW_NOTE_UPDATE,
) -> (String, ItemKey?) raise ClientError {
  let key = self.key
  let unsuitable = diagnostic(InputError, operation~, status=200, item_key=key)
  guard self.data is Note else { raise unsuitable }
  let invalid = diagnostic(
    InvalidResponse,
    operation~,
    status=200,
    item_key=key,
  )
  guard self.raw is { "data": Object(fields), .. } &&
    fields.get("note") is Some(String(before)) &&
    !before.contains("\u0000") else {
    raise invalid
  }
  let parent = match fields.get("parentItem") {
    None => None
    Some(String(value)) => {
      let parent = ItemKey::parse(value) catch { _ => raise invalid }
      guard parent.0 != key.0 else { raise invalid }
      Some(parent)
    }
    _ => raise invalid
  }
  match fields.get("deleted") {
    None | Some(False) => ()
    Some(True) => raise unsuitable
    _ => raise invalid
  }
  guard self.version.0 > 0L else { raise unsuitable }
  (before, parent)
}
