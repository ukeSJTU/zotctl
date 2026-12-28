///|
/// A read-only observation of a proposed creation. The JSON is a fresh copy.
pub struct CreatePreview {
  server_id : ServerId
  library : LibraryId
  parent : ItemKey?
  parent_version : ObjectVersion?
  after : Json
}

///|
fn Item::note_parent_version(self : Item) -> ObjectVersion raise ClientError {
  fn reject(reason : Reason) -> ClientError {
    diagnostic(
      reason,
      operation="items.preview_create",
      status=200,
      item_key=self.key,
    )
  }
  guard self.data is Bibliography(_) else { raise reject(InputError) }
  guard self.raw is { "data": Object(fields), .. } &&
    !fields.contains("parentItem") else {
    raise reject(InvalidResponse)
  }
  match fields.get("deleted") {
    None | Some(False) => self.version
    Some(True) => raise reject(InputError)
    _ => raise reject(InvalidResponse)
  }
}

///|
/// Check the current target without requesting permission or writing.
/// Only a live, top-level bibliographic item can be a parent.
/// A preview is not a reservation; check again before submitting.
///
/// ```mbt check
/// test {
///   let items = @zotctl.Client::new().personal_library().items()
///   let draft = @zotctl.NewItem::note(Text("Summary"))
///   let preview : async () -> @zotctl.CreatePreview = () => {
///     items.preview_create(draft)
///   }
///   ignore(preview)
/// }
/// ```
pub async fn Items::preview_create(
  self : Items,
  draft : NewItem,
) -> CreatePreview {
  self.library.require_personal("items.preview_create")
  self.preview_target(draft, self.library.client.server_info())
}

///|
async fn Items::preview_target(
  self : Items,
  draft : NewItem,
  info : ServerInfo,
) -> CreatePreview {
  let parent_version = match draft.parent {
    Some(key) => Some(self.get(key).note_parent_version())
    None => None
  }
  {
    server_id: info.server_id,
    library: Personal,
    parent: draft.parent,
    parent_version,
    after: draft.to_json(),
  }
}
