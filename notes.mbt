///|
struct Notes {
  library : Library
}

///|
/// Obtain a note handle sharing the client's binding without connecting.
/// Preview a replacement or append for an existing note in the selected
/// personal or group library. Submission requires explicit authorization. For note creation use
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
/// An observation of a proposed note update. Both bodies are sensitive HTML;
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
  let item = self.read_note_snapshot(key)
  let (before, parent) = item.note_update_snapshot()
  item.note_preview(parent, before, after)
}

///|
const PREVIEW_NOTE_APPEND = "notes.preview_append"

///|
/// Preview appending to the selected personal or group note. Like
/// `Notes::preview_update`, this reads one strict snapshot without requesting
/// permission or writing. `before` is the exact stored body; `after` inserts
/// the rendered fragment inside a recognized schema div, or at the end of an
/// ordinary body. There is no delimiter or deduplication.
///
/// Both bodies must fit the limited, balanced HTML subset documented in the
/// README. Ambiguous boundaries or unsupported markup return `InputError`
/// after a valid snapshot is read. Text is escaped. Html must already be
/// trusted; neither preview body is sanitized, and both are sensitive.
///
/// Inspect the complete result before using `Notes::update` with explicit
/// authorization. The preview does not reserve the version. Submission does
/// not reapply the fragment to a newer version; do not replay `Unknown`.
///
/// ```mbt check
/// test {
///   let preview : async (@zotctl.Library, @zotctl.ItemKey) -> @zotctl.NoteUpdatePreview = (
///     library,
///     key,
///   ) => library.notes().preview_append(key, Text("Next steps"))
///   ignore(preview)
/// }
/// ```
pub async fn Notes::preview_append(
  self : Notes,
  key : ItemKey,
  body : NoteBody,
) -> NoteUpdatePreview {
  let fragment = body.to_html(PREVIEW_NOTE_APPEND)
  let item = self.read_note_snapshot(key)
  let (before, parent) = item.note_update_snapshot(
    operation=PREVIEW_NOTE_APPEND,
  )
  guard note_fragment_insertion(before, allow_schema=true) is Some(offset) &&
    note_fragment_insertion(fragment, allow_schema=false) is Some(_) else {
    raise diagnostic(
      InputError,
      operation=PREVIEW_NOTE_APPEND,
      status=200,
      item_key=key,
    )
  }
  let after = "\{before[:offset]}\{fragment}\{before[offset:]}"
  item.note_preview(parent, before, after)
}

///|
async fn Notes::read_note_snapshot(self : Notes, key : ItemKey) -> Item {
  ignore(self.library.client.server_info())
  self.library.items().get_detail(key, require_instance_on_success=true)
}

///|
fn Item::note_preview(
  self : Item,
  parent : ItemKey?,
  before : String,
  after : String,
) -> NoteUpdatePreview {
  {
    server_id: self.server_id,
    library: self.library,
    key: self.key,
    parent,
    version: self.version,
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
