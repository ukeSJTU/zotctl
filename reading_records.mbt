///|
fn is_reading_record_operation(operation : String) -> Bool {
  operation
  is (GET_NOTE
  | GET_ANNOTATION
  | LIST_NOTES
  | LIST_ANNOTATIONS
  | READING_PARENT
  | READING_CHILDREN
  | READING_ANNOTATIONS
  | ANNOTATION_CREATE
  | ANNOTATION_UPDATE
  | ANNOTATION_SUBMIT_CREATE
  | CHECK_ANNOTATION_WRITE)
}

///|
/// The stored note body is raw, unsanitized HTML. The parent, when present,
/// is a reference from this record, not a separately verified ancestor.
pub struct NoteRecord {
  item : Item
  parent : ItemKey?
  note : String
}

///|
const GET_NOTE = "notes.get"

///|
/// Read one note by key in the selected library without requesting write access.
///
/// ```mbt check
/// test {
///   let notes = @zotctl.Client::new().personal_library().notes()
///   let key = @zotctl.ItemKey::parse("NATE2345")
///   let read : async () -> @zotctl.NoteRecord = () => notes.get(key)
///   ignore(read)
/// }
/// ```
pub async fn Notes::get(self : Notes, key : ItemKey) -> NoteRecord {
  let item = self.library.items().read_record(key, GET_NOTE)
  guard item.data is Note else {
    raise diagnostic(InputError, operation=GET_NOTE, status=200, item_key=key)
  }
  item.note_record(GET_NOTE)
}

///|
fn Item::note_record(
  self : Item,
  operation : String,
) -> NoteRecord raise ClientError {
  guard self.raw is { "data": { "note": String(note), .. }, .. } else {
    raise diagnostic(InvalidResponse, operation~, status=200)
  }
  { item: self, parent: self.parent_key(operation~), note, }
}

///|
struct Annotations {
  library : Library
}

///|
/// Obtain an annotation handle sharing the client's instance binding. Reads
/// and write previews need no authorization.
///
/// ```mbt check
/// test {
///   let client = @zotctl.Client::new()
///   let annotations : @zotctl.Annotations = client
///     .personal_library()
///     .annotations()
///   ignore(annotations)
/// }
/// ```
pub fn Library::annotations(self : Library) -> Annotations {
  { library: self, }
}

///|
/// An annotation and its recorded parent attachment key. The stored type is
/// a nonempty string preserved verbatim. Optional values are opaque Zotero
/// strings, including the page label and position.
pub struct AnnotationRecord {
  item : Item
  parent : ItemKey
  annotation_type : String
  annotation_text : String?
  annotation_comment : String?
  annotation_color : String?
  annotation_sort_index : String?
  annotation_page_label : String?
  annotation_position : String?
}

///|
const GET_ANNOTATION = "annotations.get"

///|
/// Read one annotation by key without reading its parent or any file.
///
/// ```mbt check
/// test {
///   let group = @zotctl.GroupId::parse("7")
///   let annotations = @zotctl.Client::new().group_library(group).annotations()
///   let key = @zotctl.ItemKey::parse("MARK2345")
///   let read : async () -> @zotctl.AnnotationRecord = () => annotations.get(key)
///   ignore(read)
/// }
/// ```
pub async fn Annotations::get(
  self : Annotations,
  key : ItemKey,
) -> AnnotationRecord {
  let item = self.library.items().read_record(key, GET_ANNOTATION)
  guard item.data is Annotation else {
    raise diagnostic(
      InputError,
      operation=GET_ANNOTATION,
      status=200,
      item_key=key,
    )
  }
  item.annotation_record(GET_ANNOTATION)
}

///|
fn Item::annotation_record(
  self : Item,
  operation : String,
) -> AnnotationRecord raise ClientError {
  let invalid = diagnostic(InvalidResponse, operation~, status=200)
  guard self.raw is { "data": Object(fields), .. } &&
    fields.get("annotationType") is Some(String(annotation_type)) &&
    !annotation_type.is_empty() &&
    self.parent_key(operation~) is Some(parent) else {
    raise invalid
  }
  fn text(field : String) -> String? raise ClientError {
    match fields.get(field) {
      None => None
      Some(String(value)) => Some(value)
      _ => raise invalid
    }
  }
  {
    item: self,
    parent,
    annotation_type,
    annotation_text: text("annotationText"),
    annotation_comment: text("annotationComment"),
    annotation_color: text("annotationColor"),
    annotation_sort_index: text("annotationSortIndex"),
    annotation_page_label: text("annotationPageLabel"),
    annotation_position: text("annotationPosition"),
  }
}

///|
const LIST_NOTES = "notes.list"

///|
/// Read direct notes of a bibliographic parent, or scan all notes in the
/// selected library (including independent notes). Paginate after filtering.
///
/// ```mbt check
/// test {
///   let notes = @zotctl.Client::new().personal_library().notes()
///   let parent = @zotctl.ItemKey::parse("PPPP2345")
///   let read : async () -> @zotctl.Page[@zotctl.NoteRecord] = () => {
///     notes.list(parent~, limit=10)
///   }
///   ignore(read)
/// }
/// ```
pub async fn Notes::list(
  self : Notes,
  parent? : ItemKey,
  start? : Int32,
  limit? : Int32,
  all~ : Bool = false,
) -> Page[NoteRecord] {
  let operation = LIST_NOTES
  let (offset, size) = record_page_bounds(start, limit, all, operation)
  let items = self.library.items()
  let (scope, anchor) = match parent {
    Some(parent) => {
      let book = items.read_record(parent, operation)
      guard book.data is Bibliography(_) else {
        raise diagnostic(InputError, operation~, status=200, item_key=parent)
      }
      ignore(book.parent_key(operation~))
      (DirectChildren(parent), Some(book))
    }
    None => (ItemsByType("note"), None)
  }
  let scan = items.scan_records(scope, anchor, operation)
  let notes = []
  for item in scan.entries {
    if item.data is Note {
      notes.push(item.note_record(operation))
    }
  }
  scan.page(notes, offset, size, all)
}

///|
const LIST_ANNOTATIONS = "annotations.list"

///|
/// Validate the attachment in the selected library, then scan that library's
/// annotation pages. Filter by parent and exact type before applying pagination.
/// A type filter must not be blank. An empty result means the service returned
/// no match, not that the attachment has no annotations.
///
/// ```mbt check
/// test {
///   let annotations = @zotctl.Client::new().personal_library().annotations()
///   let attachment = @zotctl.ItemKey::parse("FILE2345")
///   let read : async () -> @zotctl.Page[@zotctl.AnnotationRecord] = () => {
///     annotations.list(attachment, annotation_type="highlight", all=true)
///   }
///   ignore(read)
/// }
/// ```
pub async fn Annotations::list(
  self : Annotations,
  attachment : ItemKey,
  annotation_type? : String,
  start? : Int32,
  limit? : Int32,
  all~ : Bool = false,
) -> Page[AnnotationRecord] {
  let operation = LIST_ANNOTATIONS
  let (offset, size) = record_page_bounds(start, limit, all, operation)
  guard !(annotation_type is Some(kind) && kind.trim().is_empty()) else {
    raise diagnostic(InputError, operation~)
  }
  let items = self.library.items()
  let attachment_item = items.read_record(attachment, operation)
  guard attachment_item.data is Attachment else {
    raise diagnostic(InputError, operation~, status=200, item_key=attachment)
  }
  ignore(attachment_item.parent_key(operation~))
  attachment_item.check_attachment_metadata(operation)
  let scan = items.scan_records(
    ItemsByType("annotation"),
    Some(attachment_item),
    operation,
  )
  let matches = []
  for item in scan.entries {
    let record = item.annotation_record(operation)
    if record.parent.0 == attachment.0 &&
      annotation_type.unwrap_or(record.annotation_type) ==
      record.annotation_type {
      matches.push(record)
    }
  }
  scan.page(matches, offset, size, all)
}
