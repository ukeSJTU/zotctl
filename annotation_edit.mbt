///|
const ANNOTATION_UPDATE = "annotations.update"

///|
/// An immutable edit. Omit fields to keep their values; set optional text to
/// the empty string to clear it. Parent and object identity cannot be edited.
///
/// ```mbt check
/// test {
///   let edit : @zotctl.AnnotationEdit = @zotctl.AnnotationEdit::new(comment="")
///   ignore(edit)
/// }
/// ```
struct AnnotationEdit {
  proposed : Map[String, Json]
}

///|
/// Validate at least one proposed change without contacting Zotero. A changed
/// position must be accompanied by the corresponding sort index in this edit.
///
/// ```mbt check
/// test {
///   ignore(@zotctl.AnnotationEdit::new(comment="", color="#ffd400"))
/// }
/// ```
pub fn AnnotationEdit::new(
  kind? : AnnotationType,
  position? : String,
  sort_index? : String,
  color? : String,
  selected_text? : String,
  comment? : String,
  page_label? : String,
  author_name? : String,
) -> AnnotationEdit raise ClientError {
  let invalid = diagnostic(InputError, operation=ANNOTATION_UPDATE)
  guard !(color is Some(color) && !valid_annotation_color(color)) &&
    !(sort_index is Some(index) && annotation_sort_mime(index) is None) &&
    !(position is Some(position) && !valid_annotation_position(position)) &&
    !(selected_text is Some(_) &&
    kind is Some(kind) &&
    !(kind is (Highlight | Underline))) else {
    raise invalid
  }
  let proposed : Map[String, Json] = Map([])
  for
    (name, value) in [
      ("annotationType", kind.map(kind => kind.annotation_name())),
      ("annotationPosition", position),
      ("annotationSortIndex", sort_index),
      ("annotationColor", color),
      ("annotationText", annotation_text_input(selected_text, invalid)),
      ("annotationComment", annotation_text_input(comment, invalid)),
      ("annotationPageLabel", annotation_text_input(page_label, invalid)),
      ("annotationAuthorName", annotation_text_input(author_name, invalid)),
    ] {
    if value is Some(value) {
      proposed[name] = Json::string(value)
    }
  }
  guard !proposed.is_empty() else { raise invalid }
  { proposed, }
}

///|
/// Read an annotation and its parent in the selected library. Compare trimmed
/// optional text and exact position strings, and summarize only changed fields.
/// When the summary is empty, no authorization or submission is needed.
///
/// ```mbt check
/// test {
///   let preview = async fn(key : @zotctl.ItemKey) {
///     let edit = @zotctl.AnnotationEdit::new(comment="Corrected")
///     @zotctl.Client::new()
///     .personal_library()
///     .annotations()
///     .preview_update(key, edit)
///   }
///   ignore(preview)
/// }
/// ```
pub async fn Annotations::preview_update(
  self : Annotations,
  key : ItemKey,
  edit : AnnotationEdit,
) -> AnnotationPreview {
  let operation = ANNOTATION_UPDATE
  let invalid = diagnostic(InputError, operation~, item_key=key)
  let client = self.library.client
  let info = client.attachment_write_server()
  let items = self.library.items()
  let item = items.read_annotation_target(key, operation)
  let (parent, original) = item.annotation_state(operation)
  let attachment = items.read_annotation_target(parent, operation)
  guard attachment.record_library_id() == item.record_library_id() else {
    raise diagnostic(LibraryMismatch, operation~, item_key=key, status=200)
  }
  let (mode, mime) = attachment.annotation_attachment(operation)
  guard original.get("annotationSortIndex") is Some(String(index)) &&
    annotation_sort_mime(index) == Some(mime) else {
    raise diagnostic(InvalidResponse, operation~, status=200)
  }
  let previous_type = original.get("annotationType")
  let proposed_type = match edit.proposed.get("annotationType") {
    Some(_) as kind => kind
    None => previous_type
  }
  if previous_type != proposed_type {
    guard annotation_selects_text(previous_type) &&
      annotation_selects_text(proposed_type) else {
      raise invalid
    }
  }
  guard !edit.proposed.contains("annotationText") ||
    annotation_selects_text(proposed_type) else {
    raise invalid
  }
  let sort_index = edit.proposed.get("annotationSortIndex")
  guard !(sort_index is Some(String(index)) &&
    annotation_sort_mime(index) != Some(mime)) else {
    raise invalid
  }
  if edit.proposed.get("annotationPosition") is Some(position) &&
    Some(position) != original.get("annotationPosition") {
    guard sort_index is Some(_) else { raise invalid }
  }
  let changes : Map[String, Json] = Map([])
  for name, value in edit.proposed {
    if original.get(name) != Some(value) {
      changes[name] = value
    }
  }
  {
    server_id: info.server_id,
    library: self.library.target_id(),
    parent,
    parent_version: attachment.version,
    mode,
    content_type: mime,
    key: Some(key),
    version: Some(item.version),
    fields: ReadOnlyArray::from_array(changes.keys().to_array()),
    prepared: {
      handle: self,
      attachment,
      payload: changes,
      expected_fields: edit.proposed,
      original: Some(original),
      token: "",
      running: false,
      result: if changes.is_empty() {
        Some(Unchanged)
      } else {
        None
      },
    },
  }
}

///|
fn annotation_selects_text(kind : Json?) -> Bool {
  kind is Some(String("highlight" | "underline"))
}

///|
fn Item::annotation_state(
  self : Item,
  operation : String,
) -> (ItemKey, Map[String, Json]) raise ClientError {
  guard self.data is Annotation else {
    raise diagnostic(InputError, operation~, status=200, item_key=self.key)
  }
  let invalid = diagnostic(
    InvalidResponse,
    operation~,
    status=200,
    item_key=self.key,
  )
  let data = self.annotation_data(operation)
  guard self.parent_key(operation~) is Some(parent) &&
    parent.0 != self.key.0 &&
    data.get("annotationType") is Some(String(kind)) &&
    kind is ("highlight" | "underline" | "note" | "text" | "image" | "ink") &&
    data.get("annotationPosition") is Some(String(position)) &&
    valid_annotation_position(position) &&
    data.get("annotationColor") is Some(String(color)) &&
    valid_annotation_color(color) &&
    data.get("annotationSortIndex") is Some(String(index)) &&
    annotation_sort_mime(index) is Some(_) else {
    raise invalid
  }
  let text = annotation_read_text(data, "annotationText", operation)
  guard text.is_empty() || annotation_selects_text(Some(Json::string(kind))) else {
    raise invalid
  }
  let state : Map[String, Json] = {
    "annotationType": Json::string(kind),
    "annotationPosition": Json::string(position),
    "annotationSortIndex": Json::string(index),
    "annotationColor": Json::string(color),
    "annotationText": Json::string(text),
    "annotationComment": Json::string(
      annotation_read_text(data, "annotationComment", operation),
    ),
    "annotationPageLabel": Json::string(
      annotation_read_text(data, "annotationPageLabel", operation),
    ),
    "annotationAuthorName": Json::string(
      annotation_read_text(data, "annotationAuthorName", operation),
    ),
  }
  (parent, state)
}
