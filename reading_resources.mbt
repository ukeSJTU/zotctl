///|
const READING_PARENT = "reading.parent"

///|
/// Strict record reads bound to one selected library and server instance.
/// Use one handle per sequential read. It checks the raw library ID across
/// related requests but does not establish a snapshot. Observed conflicting
/// attachment identities cannot be used for annotations or fulltext.
///
/// ```mbt check
/// test {
///   let prepare : async () -> @zotctl.ReadingResources = () => {
///     @zotctl.Client::new().personal_library().reading_resources()
///   }
///   ignore(prepare)
/// }
/// ```
pub struct ReadingResources {
  server_id : ServerId
  library_id : LibraryId
  priv library : Library
  priv mut raw_library_id : String?
  priv verified_parents : Map[String, Item]
  priv verified_attachments : Map[String, Map[String, Item]]
  // Keep previous ownership observations so rescanning cannot clear a dispute.
  priv child_owners : Map[String, String]
  priv disputed_children : Set[String]
}

///|
/// Strictly discover the instance if the client is not yet bound.
///
/// ```mbt check
/// test {
///   let library = @zotctl.Client::new().personal_library()
///   let prepare : async () -> @zotctl.ReadingResources = () => {
///     library.reading_resources()
///   }
///   ignore(prepare)
/// }
/// ```
pub async fn Library::reading_resources(self : Library) -> ReadingResources {
  let (server_id, _) = self.client.bound_headers(strict_instance=true)
  {
    server_id,
    library_id: self.target_id(),
    library: self,
    raw_library_id: None,
    verified_parents: Map([]),
    verified_attachments: Map([]),
    child_owners: Map([]),
    disputed_children: Set([]),
  }
}

///|
/// Read a bibliographic detail, checking key, version, instance and library.
///
/// ```mbt check
/// test {
///   let read : async (@zotctl.ReadingResources) -> @zotctl.Item = resources => {
///     resources.parent(@zotctl.ItemKey::parse("PPPP2345"))
///   }
///   ignore(read)
/// }
/// ```
pub async fn ReadingResources::parent(
  self : ReadingResources,
  key : ItemKey,
) -> Item {
  let operation = READING_PARENT
  let item = self.library.items().read_record(key, operation)
  guard item.data is Bibliography(_) else {
    raise diagnostic(InputError, operation~, status=200, item_key=key)
  }
  ignore(item.parent_key(operation~))
  let raw_id = item.record_library_id()
  if self.raw_library_id is Some(id) && id != raw_id {
    raise diagnostic(InvalidResponse, operation~, status=200, item_key=key)
  }
  self.raw_library_id = Some(raw_id)
  self.verified_parents[key.0] = item
  item
}

///|
const READING_CHILDREN = "reading.children"

///|
/// Read every direct child of a verified bibliographic item in service order.
/// A complete scan replaces the previously verified attachments of this parent.
/// A malformed or incomplete scan publishes no entries.
///
/// ```mbt check
/// test {
///   let read : async (@zotctl.ReadingResources, @zotctl.Item) -> Array[
///     @zotctl.Item,
///   ] = (resources, parent) => resources.children(parent)
///   ignore(read)
/// }
/// ```
pub async fn ReadingResources::children(
  self : ReadingResources,
  parent : Item,
) -> Array[Item] {
  let operation = READING_CHILDREN
  guard self.library_id.same_library(parent.library) else {
    raise diagnostic(LibraryMismatch, operation~, item_key=parent.key)
  }
  guard self.server_id.0 == parent.server_id.0 else {
    raise diagnostic(InstanceChanged, operation~, item_key=parent.key)
  }
  guard self.verified_parents.get(parent.key.0) is Some(verified) &&
    parent.version.0 == verified.version.0 &&
    self.raw_library_id == Some(verified.record_library_id()) else {
    raise diagnostic(InputError, operation~, item_key=parent.key)
  }
  let scan = self.library
    .items()
    .scan_records(DirectChildren(parent.key), Some(verified), operation)
  let attachments : Map[String, Item] = Map([])
  for item in scan.entries {
    match self.child_owners.get(item.key.0) {
      Some(owner) =>
        if owner != parent.key.0 {
          self.disputed_children.insert(item.key.0)
        }
      None => self.child_owners[item.key.0] = parent.key.0
    }
    if item.data is Attachment {
      attachments[item.key.0] = item
    }
  }
  self.verified_attachments[parent.key.0] = attachments
  scan.entries
}

///|
/// Decode the original note HTML and its parent key from an item already read.
/// This does not contact Zotero or resolve links in the note.
///
/// ```mbt check
/// test {
///   let decode : (@zotctl.Item) -> @zotctl.NoteRecord raise @zotctl.ClientError = item => {
///     item.to_note_record()
///   }
///   ignore(decode)
/// }
/// ```
pub fn Item::to_note_record(self : Item) -> NoteRecord raise ClientError {
  guard self.data is Note else {
    raise diagnostic(InputError, operation=GET_NOTE, item_key=self.key)
  }
  self.note_record(GET_NOTE)
}

///|
const READING_ANNOTATIONS = "reading.annotations"

///|
fn ReadingResources::verified_attachment(
  self : ReadingResources,
  attachment : Item,
  operation : String,
) -> Item raise ClientError {
  guard self.library_id.same_library(attachment.library) else {
    raise diagnostic(LibraryMismatch, operation~, item_key=attachment.key)
  }
  guard self.server_id.0 == attachment.server_id.0 else {
    raise diagnostic(InstanceChanged, operation~, item_key=attachment.key)
  }
  guard attachment.data is Attachment &&
    self.raw_library_id == Some(attachment.record_library_id()) &&
    attachment.parent_key(operation~) is Some(parent) &&
    self.verified_attachments.get(parent.0) is Some(attachments) &&
    attachments.get(attachment.key.0) is Some(verified) &&
    attachment.version.0 == verified.version.0 else {
    raise diagnostic(InputError, operation~, item_key=attachment.key)
  }
  if self.disputed_children.contains(attachment.key.0) ||
    self.verified_parents.contains(attachment.key.0) {
    raise diagnostic(InvalidResponse, operation~, item_key=attachment.key)
  }
  verified
}

///|
/// Scan this library's annotations once, retaining only records for the
/// specified attachments previously found by this handle's children scan.
/// The complete scan must succeed before any records are returned. A record
/// without a parent is invalid even when its attachment cannot be identified.
///
/// ```mbt check
/// test {
///   let read : async (@zotctl.ReadingResources, Array[@zotctl.Item]) -> Array[
///     @zotctl.AnnotationRecord,
///   ] = (resources, attachments) => resources.annotation_records(attachments)
///   ignore(read)
/// }
/// ```
pub async fn ReadingResources::annotation_records(
  self : ReadingResources,
  attachments : Array[Item],
) -> Array[AnnotationRecord] {
  let operation = READING_ANNOTATIONS
  guard attachments.get(0) is Some(first) else { return [] }
  let keys : Set[String] = Set([])
  for attachment in attachments {
    keys.insert(self.verified_attachment(attachment, operation).key.0)
  }
  let scan = self.library
    .items()
    .scan_records(ItemsByType("annotation"), Some(first), operation)
  scan.entries.filter_map(item => {
    guard item.parent_key(operation~) is Some(key) else {
      raise diagnostic(
        InvalidResponse,
        operation~,
        status=200,
        item_key=item.key,
      )
    }
    if keys.contains(key.0) {
      guard !self.verified_parents.contains(item.key.0) &&
        !self.child_owners.contains(item.key.0) else {
        raise diagnostic(
          InvalidResponse,
          operation~,
          status=200,
          item_key=item.key,
        )
      }
      Some(item.annotation_record(operation))
    } else {
      None
    }
  })
}

///|
/// Read complete cached text for an attachment verified by this handle's
/// children scan. The result refers to that observed object version; the
/// cache and item are not read in a snapshot. No file is accessed.
///
/// ```mbt check
/// test {
///   let read : async (@zotctl.ReadingResources, @zotctl.Item) -> @zotctl.FulltextResult = (
///     resources,
///     item,
///   ) => resources.attachment_fulltext(item)
///   ignore(read)
/// }
/// ```
pub async fn ReadingResources::attachment_fulltext(
  self : ReadingResources,
  attachment : Item,
) -> FulltextResult {
  let item = self.verified_attachment(attachment, FULLTEXT_GET)
  item.check_attachment_metadata(FULLTEXT_GET)
  self.library.read_attachment_fulltext(item, 0, None)
}
