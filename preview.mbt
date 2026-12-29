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
/// Preview a standalone or child note in the selected personal or group
/// library without requesting permission or writing. Each call checks the
/// service and reads only the specified parent, if any, from that library.
/// Only a live, top-level bibliographic item can be a parent.
/// Discovery does not establish that a group exists or that a write is allowed.
/// Like `Items::get`, a parent read accepts a missing response instance header;
/// its absence is not proof of origin. A preview is not a reservation or a
/// promise of success. `Items::create`, `Items::create_batch`, and
/// `Items::create_many` support group creation with explicit authorization;
/// use `Notes::preview_update` and `Notes::update` to replace an existing
/// personal or group note with explicit authorization instead.
///
/// ```mbt check
/// test {
///   let id = @zotctl.GroupId::parse("9007199254740993")
///   let items = @zotctl.Client::new().group_library(id).items()
///   let parent = @zotctl.ItemKey::parse("ABCD2345")
///   let draft = @zotctl.NewItem::note(Text("Summary"), parent~)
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
    library: self.library.target_id(),
    parent: draft.parent,
    parent_version,
    after: draft.to_json(),
  }
}
