///|
const CHECK_ANNOTATION_WRITE = "annotations.write.check"

///|
/// Read-only evidence about an annotation write, not proof that the write
/// occurred. `Candidates` lists matches from a complete scan in the selected
/// library. An empty list does not prove that no annotation was saved.
/// `Current` carries the observed object version and whether the relevant
/// fields match their previous and desired states, respectively.
///
/// ```mbt check
/// test {
///   let checked = (check : @zotctl.AnnotationWriteCheck) => !(check is NotChecked)
///   ignore(checked)
/// }
/// ```
pub enum AnnotationWriteCheck {
  NotChecked
  Missing
  Current(ObjectVersion, Bool, Bool)
  Candidates(ReadOnlyArray[ItemKey])
}

///|
async fn AnnotationPreview::recheck_annotation(
  self : AnnotationPreview,
  grant : Authorization,
) -> AnnotationWriteCheck {
  let operation = CHECK_ANNOTATION_WRITE
  let prepared = self.prepared
  let selected = prepared.handle.library
  try {
    ignore(selected.client.attachment_write_server())
    if self.key is Some(key) && prepared.original is Some(original) {
      let item = selected.items().read_annotation_target(key, operation)
      guard item.record_library_id() == prepared.attachment.record_library_id() else {
        return NotChecked
      }
      let (parent, current) = item.annotation_state(operation)
      guard parent.0 == self.parent.0 &&
        current.get("annotationSortIndex") is Some(String(index)) &&
        annotation_sort_mime(index) == Some(self.content_type) else {
        return Current(item.version, false, false)
      }
      return self.compare_annotation(item.version, current, original)
    }
    let scan = selected
      .items()
      .scan_records(
        ItemsByType("annotation"),
        Some(prepared.attachment),
        operation,
      )
    let keys = []
    for item in scan.entries {
      guard item.parent_key(operation~) is Some(parent) &&
        item.key.0 != parent.0 else {
        raise diagnostic(InvalidResponse, operation~, status=200)
      }
      if parent.0 != self.parent.0 ||
        !is_not_write_secret(item.key.0, grant, prepared.token) {
        continue
      }
      if item.raw is { "data": { "deleted": True, .. }, .. } {
        continue
      }
      let (_, state) = item.annotation_state(operation)
      guard state.get("annotationSortIndex") is Some(String(index)) &&
        annotation_sort_mime(index) == Some(self.content_type) else {
        raise diagnostic(InvalidResponse, operation~, status=200)
      }
      if state
        .iter()
        .all(pair => {
          let (name, value) = pair
          prepared.expected_fields.get(name).unwrap_or(Json::string("")) ==
          value
        }) {
        keys.push(item.key)
      }
    }
    Candidates(ReadOnlyArray::from_array(keys))
  } catch {
    ClientError(failure) if failure.reason == NotFound && self.key is Some(_) =>
      Missing
    e => {
      if @async.is_being_cancelled() {
        raise e
      }
      NotChecked
    }
  }
}

///|
fn AnnotationPreview::expected_annotation_type(
  self : AnnotationPreview,
  original : Map[String, Json],
) -> Json? {
  match self.prepared.expected_fields.get("annotationType") {
    Some(_) as kind => kind
    None => original.get("annotationType")
  }
}

///|
fn AnnotationPreview::compare_annotation(
  self : AnnotationPreview,
  version : ObjectVersion,
  current : Map[String, Json],
  original : Map[String, Json],
) -> AnnotationWriteCheck {
  let kind = current.get("annotationType")
  let mut before = kind == original.get("annotationType")
  let mut after = kind == self.expected_annotation_type(original)
  for name, value in self.prepared.expected_fields {
    let field = current.get(name)
    if field != original.get(name) {
      before = false
    }
    if field != Some(value) {
      after = false
    }
  }
  Current(version, before, after)
}
