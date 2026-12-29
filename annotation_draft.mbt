///|
/// An annotation type accepted by Zotero's file annotation API.
///
/// ```mbt check
/// test {
///   let kind : @zotctl.AnnotationType = Highlight
///   assert_true(kind is Highlight)
/// }
/// ```
pub(all) enum AnnotationType {
  Highlight
  Underline
  StickyNote
  FreeText
  Image
  Ink
}

///|
/// An immutable file annotation draft, validated without contacting Zotero.
///
/// ```mbt check
/// test {
///   let parent = @zotctl.ItemKey::parse("FILE2345")
///   let draft : @zotctl.AnnotationDraft = @zotctl.AnnotationDraft::new(
///     parent,
///     Highlight,
///     position="{\"pageIndex\":0}",
///     sort_index="00000|000000|00000",
///     color="#ffd400",
///   )
///   ignore(draft)
/// }
/// ```
struct AnnotationDraft {
  parent : ItemKey
  kind : AnnotationType
  position : String
  sort_index : String
  color : String
  selected_text : String?
  comment : String?
  page_label : String?
  author_name : String?
}

///|
/// Describe an annotation at a caller-supplied reader position. The position
/// must be a nonempty JSON object string and is preserved verbatim. This does
/// not validate geometry or infer coordinates.
///
/// ```mbt check
/// test {
///   let parent = @zotctl.ItemKey::parse("FILE2345")
///   ignore(
///     @zotctl.AnnotationDraft::new(
///       parent,
///       Highlight,
///       position="{\"pageIndex\":0}",
///       sort_index="00000|000000|00000",
///       color="#ffd400",
///     ),
///   )
/// }
/// ```
pub fn AnnotationDraft::new(
  parent : ItemKey,
  kind : AnnotationType,
  position~ : String,
  sort_index~ : String,
  color~ : String,
  selected_text? : String,
  comment? : String,
  page_label? : String,
  author_name? : String,
) -> AnnotationDraft raise ClientError {
  let invalid = diagnostic(InputError, operation="annotations.draft")
  guard valid_annotation_color(color) &&
    annotation_sort_mime(sort_index) is Some(_) else {
    raise invalid
  }
  guard selected_text is None || kind is (Highlight | Underline) else {
    raise invalid
  }
  guard valid_annotation_position(position) else { raise invalid }
  {
    parent,
    kind,
    position,
    sort_index,
    color,
    selected_text: annotation_text_input(selected_text, invalid),
    comment: annotation_text_input(comment, invalid),
    page_label: annotation_text_input(page_label, invalid),
    author_name: annotation_text_input(author_name, invalid),
  }
}

///|
fn annotation_text_input(
  value : String?,
  invalid : ClientError,
) -> String? raise ClientError {
  match value {
    None => None
    Some(text) => {
      guard !text.contains("\u0000") else { raise invalid }
      Some(text.trim().to_owned())
    }
  }
}

///|
fn valid_annotation_position(position : String) -> Bool {
  let parsed = @json.parse(position, reject_duplicate_keys=true) catch {
    _ => return false
  }
  parsed is Object(fields) && !fields.is_empty()
}

///|
fn valid_annotation_color(color : String) -> Bool {
  color.length() == 7 &&
  color[0] == '#' &&
  color[1:].iter().all(c => c is ('0'..<='9' | 'a'..<='f'))
}

///|
fn annotation_sort_mime(index : String) -> String? {
  fn digits_at(start : Int32, end : Int32) -> Bool {
    index[start:end].iter().all(c => c is ('0'..<='9'))
  }
  match index.length() {
    18 if index[5] == '|' &&
      index[12] == '|' &&
      digits_at(0, 5) &&
      digits_at(6, 12) &&
      digits_at(13, 18) => Some("application/pdf")
    14 if index[5] == '|' && digits_at(0, 5) && digits_at(6, 14) =>
      Some("application/epub+zip")
    7 | 8 if digits_at(0, index.length()) => Some("text/html")
    _ => None
  }
}
