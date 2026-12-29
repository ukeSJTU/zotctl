///|
const ANNOTATION_CREATE = "annotations.preview_create"

///|
/// Immutable annotation write target and a redacted list of affected JSON
/// fields. A preview neither requests authorization nor reserves its target.
///
/// ```mbt check
/// test {
///   let parent = (preview : @zotctl.AnnotationPreview) => preview.parent
///   ignore(parent)
/// }
/// ```
pub struct AnnotationPreview {
  server_id : ServerId
  library : LibraryId
  parent : ItemKey
  parent_version : ObjectVersion
  mode : String
  content_type : String
  key : ItemKey?
  version : ObjectVersion?
  fields : ReadOnlyArray[String]
  priv prepared : AnnotationPreparation
}

///|
priv struct AnnotationPreparation {
  handle : Annotations
  attachment : Item
  payload : Map[String, Json]
  // Update expectations also include explicit fields omitted from the POST.
  expected_fields : Map[String, Json]
  original : Map[String, Json]?
  token : String
  mut running : Bool
  mut result : AnnotationWriteOutcome?
}

///|
/// Preview creating a batch of exactly one annotation on the selected file
/// attachment. Discovery and pre-reading require no write authorization.
///
/// ```mbt check
/// test {
///   let preview = async fn(draft : @zotctl.AnnotationDraft) {
///     @zotctl.Client::new().personal_library().annotations().preview_create(draft)
///   }
///   ignore(preview)
/// }
/// ```
pub async fn Annotations::preview_create(
  self : Annotations,
  draft : AnnotationDraft,
) -> AnnotationPreview {
  let info = self.library.client.attachment_write_server()
  let attachment = self.library
    .items()
    .read_annotation_target(draft.parent, ANNOTATION_CREATE)
  let (mode, content_type) = attachment.annotation_attachment(ANNOTATION_CREATE)
  guard annotation_sort_mime(draft.sort_index) == Some(content_type) else {
    raise diagnostic(
      InputError,
      operation=ANNOTATION_CREATE,
      item_key=draft.parent,
    )
  }
  let payload = draft.annotation_payload()
  let fields = payload
    .keys()
    .filter(name => name.has_prefix("annotation"))
    .to_array()
  {
    server_id: info.server_id,
    library: self.library.target_id(),
    parent: draft.parent,
    parent_version: attachment.version,
    mode,
    content_type,
    key: None,
    version: None,
    fields: ReadOnlyArray::from_array(fields),
    prepared: {
      handle: self,
      attachment,
      payload,
      expected_fields: payload,
      original: None,
      token: creation_token(),
      running: false,
      result: None,
    },
  }
}

///|
async fn Items::read_annotation_target(
  self : Items,
  key : ItemKey,
  operation : String,
) -> Item {
  match
    self.read_detail(
      key,
      None,
      operation,
      require_instance_on_success=true,
      require_instance_on_not_found=true,
    ) {
    Modified(item) => item
    NotModified => raise diagnostic(InvalidResponse, operation~, status=304)
  }
}

///|
fn Item::annotation_data(
  self : Item,
  operation : String,
) -> Map[String, Json] raise ClientError {
  let invalid = diagnostic(
    InvalidResponse,
    operation~,
    status=200,
    item_key=self.key,
  )
  guard self.version.0 > 0L &&
    self.version.0 <= 9007199254740991L &&
    self.raw is { "data": Object(data), .. } else {
    raise invalid
  }
  if data.get("deleted") is Some(True) {
    raise diagnostic(InputError, operation~, status=200, item_key=self.key)
  }
  guard data.get("deleted") is (None | Some(False)) else { raise invalid }
  data
}

///|
fn Item::annotation_attachment(
  self : Item,
  operation : String,
) -> (String, String) raise ClientError {
  let invalid = diagnostic(
    InputError,
    operation~,
    status=200,
    item_key=self.key,
  )
  guard self.data is Attachment else { raise invalid }
  let data = self.annotation_data(operation)
  ignore(self.parent_key(operation~))
  guard data.get("linkMode") is Some(String(mode)) &&
    data.get("contentType") is Some(String(mime)) else {
    raise diagnostic(InvalidResponse, operation~, status=200, item_key=self.key)
  }
  guard mode is ("imported_file" | "imported_url" | "linked_file") &&
    !(mode == "linked_file" && self.library is Group(_)) &&
    mime is ("application/pdf" | "application/epub+zip" | "text/html") else {
    raise invalid
  }
  (mode, mime)
}

///|
fn AnnotationType::annotation_name(self : AnnotationType) -> String {
  match self {
    Highlight => "highlight"
    Underline => "underline"
    StickyNote => "note"
    FreeText => "text"
    Image => "image"
    Ink => "ink"
  }
}

///|
fn AnnotationDraft::annotation_payload(
  self : AnnotationDraft,
) -> Map[String, Json] {
  // Zotero dispatches annotation setters in object order and needs type first.
  let fields : Map[String, Json] = {
    "itemType": "annotation",
    "parentItem": Json::string(self.parent.0),
    "annotationType": Json::string(self.kind.annotation_name()),
    "annotationPosition": Json::string(self.position),
    "annotationSortIndex": Json::string(self.sort_index),
    "annotationColor": Json::string(self.color),
  }
  for
    (name, value) in [
      ("annotationText", self.selected_text),
      ("annotationComment", self.comment),
      ("annotationPageLabel", self.page_label),
      ("annotationAuthorName", self.author_name),
    ] {
    if value is Some(text) && !text.is_empty() {
      fields[name] = Json::string(text)
    }
  }
  fields
}
