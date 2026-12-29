///|
const COLLECTION_MEMBERSHIP = "collections.membership"

///|
/// Preview of changes to the direct members of one collection.
///
/// ```mbt check
/// test {
///   let key = (preview : @zotctl.CollectionMembershipPreview) => {
///     preview.collection_key
///   }
///   ignore(key)
/// }
/// ```
pub struct CollectionMembershipPreview {
  collection_key : CollectionKey
  collection_name : String
  server_id : ServerId
  library : LibraryId
  entries : ReadOnlyArray[ItemUpdateEntry]
  priv update : ItemUpdatePreview
}

///|
priv struct MembershipBinding {
  collections : Collections
  selector : CollectionSelector
  proof : Array[Collection]
  actual_library : Int64
}

///|
async fn MembershipBinding::confirm(self : MembershipBinding) -> Unit {
  if !(self.selector is Key(_)) {
    let (current, ancestors) = self.collections.select_membership_collection(
      self.selector,
      Some(self.actual_library),
    ) catch {
      AmbiguousCollections(_) =>
        raise diagnostic(VersionConflict, operation=COLLECTION_MEMBERSHIP)
      ClientError(f) if f.reason is NotFound =>
        raise diagnostic(
          VersionConflict,
          operation=COLLECTION_MEMBERSHIP,
          status?=f.http_status,
        )
      e => raise e
    }
    let rows = ancestors.copy()
    rows.push(current)
    guard rows.length() == self.proof.length() &&
      rows
      .iter()
      .zip(self.proof.iter())
      .all(pair => same_collection_snapshot(pair.0, pair.1)) else {
      raise diagnostic(VersionConflict, operation=COLLECTION_MEMBERSHIP)
    }
  }
  self.collections.confirm_collection_write(
    self.proof,
    Some(self.actual_library),
  )
}

///|
/// Prepare a one-shot attempt. No authorization or network request occurs here.
///
/// ```mbt check
/// test {
///   let bind = (preview : @zotctl.CollectionMembershipPreview) => {
///     preview.operation().report()
///   }
///   ignore(bind)
/// }
/// ```
pub fn CollectionMembershipPreview::operation(
  self : CollectionMembershipPreview,
) -> ItemUpdateOperation {
  self.update.operation()
}

///|
/// Preview adding items to a collection, without authorizing a write.
/// Other direct memberships retain their order. When supplied, an observed
/// personal user ID binds the selection to that account (zero is anonymous).
///
/// ```mbt check
/// test {
///   let collections = @zotctl.Client::new().personal_library().collections()
///   let item = @zotctl.ItemKey::parse("NATE2345")
///   let preview = async fn() {
///     collections.add_items(Name("Reading"), [item], personal_user_id=7L)
///   }
///   ignore(preview)
/// }
/// ```
pub async fn Collections::add_items(
  self : Collections,
  selector : CollectionSelector,
  keys : Array[ItemKey],
  personal_user_id? : Int64,
) -> CollectionMembershipPreview {
  self.preview_membership(selector, keys, true, personal_user_id)
}

///|
/// Preview removing only the selected direct collection membership. The
/// items, their other memberships, and the collection itself are not removed.
/// Use the observed personal user ID to bind a personal selection.
///
/// ```mbt check
/// test {
///   let group = @zotctl.GroupId::parse("7")
///   let collections = @zotctl.Client::new().group_library(group).collections()
///   let item = @zotctl.ItemKey::parse("NATE2345")
///   let preview = async fn() {
///     collections.remove_items(Path(["Research", "Reading"]), [item])
///   }
///   ignore(preview)
/// }
/// ```
pub async fn Collections::remove_items(
  self : Collections,
  selector : CollectionSelector,
  keys : Array[ItemKey],
  personal_user_id? : Int64,
) -> CollectionMembershipPreview {
  self.preview_membership(selector, keys, false, personal_user_id)
}

///|
async fn Collections::preview_membership(
  self : Collections,
  selector : CollectionSelector,
  keys : Array[ItemKey],
  add : Bool,
  personal_user_id : Int64?,
) -> CollectionMembershipPreview {
  let keys = keys.copy()
  let selector = match selector {
    Path(parts) => CollectionSelector::Path(parts.copy())
    _ => selector
  }
  let items = self.library.items()
  guard personal_user_id is None ||
    (
      self.library.target_id() is Personal &&
      personal_user_id.unwrap_or(0L) >= 0L
    ) else {
    raise diagnostic(InputError, operation=COLLECTION_MEMBERSHIP)
  }
  if personal_user_id == Some(0L) {
    let page = items.fetch_page(
      ItemQuery::new(),
      LibraryItems,
      0,
      1,
      None,
      COLLECTION_MEMBERSHIP,
    )
    guard page.personal_user_id() == Some(0L) else {
      raise diagnostic(LibraryMismatch, operation=COLLECTION_MEMBERSHIP)
    }
  }
  let (collection, ancestors) = self.select_membership_collection(
    selector, personal_user_id,
  )
  let proof = ancestors.copy()
  proof.push(collection)
  let binding = {
    collections: self,
    selector,
    proof,
    actual_library: collection.library_id,
  }
  self.confirm_collection_write(proof, Some(collection.library_id))
  let entries = []
  let rows = []
  let seen : Set[String] = Set([])
  for index, key in keys {
    if seen.contains(key.0) {
      continue
    }
    seen.insert(key.0)
    try {
      let item = items.read_bibliography_target(
        key,
        actual_library=collection.library_id,
        operation=COLLECTION_MEMBERSHIP,
      )
      let (before, after) = membership_change(item, collection.key, add)
      let rules = if item.data is Bibliography(_) {
        let client = self.library.client
        let schema = client.schema_at(client.attachment_write_server())
        let rules = validate_membership_bibliography(item, schema)
        Some(rules)
      } else {
        None
      }
      let explicit = { "collections": Json::array(after) }
      let changed = if before == after { Map([]) } else { explicit.copy() }
      let changes : Json = {
        "collections": {
          "before": Json::array(before.copy()),
          "after": Json::array(after.copy()),
        },
      }
      entries.push({ index, key, changes, failure: None, })
      rows.push(Some({ item, explicit, changed, rules, }))
    } catch {
      ClientError(failure) if failure.reason is (InputError | NotFound) ||
        malformed_membership_snapshot(failure) => {
        entries.push({
          index,
          key,
          changes: Json::object(Map([])),
          failure: Some(failure),
        })
        rows.push(None)
      }
      e => raise e
    }
  }
  let entries = ReadOnlyArray::from_array(entries)
  let update : ItemUpdatePreview = {
    entries,
    server_id: collection.server_id,
    library: collection.library,
    items,
    actual_library: Some(collection.library_id),
    kind: DirectMembership(binding),
    rows,
  }
  {
    collection_key: collection.key,
    collection_name: collection.name,
    server_id: collection.server_id,
    library: collection.library,
    entries,
    update,
  }
}

///|
async fn Collections::select_membership_collection(
  self : Collections,
  selector : CollectionSelector,
  actual : Int64?,
) -> (Collection, Array[Collection]) {
  validate_collection_selector(selector, COLLECTION_MEMBERSHIP)
  try {
    if selector is Key(key) {
      match
        self.read_collection_detail(
          key,
          None,
          COLLECTION_MEMBERSHIP,
          write_library?=actual,
        ) {
        Modified(row) => (row, [])
        NotModified =>
          raise diagnostic(
            InvalidResponse,
            operation=COLLECTION_MEMBERSHIP,
            status=304,
          )
      }
    } else {
      let tree = self.read_collection_tree(actual)
      let (collection, ancestors) = tree.select_collection(
        selector,
        COLLECTION_MEMBERSHIP,
      )
      guard actual is None || actual == Some(collection.library_id) else {
        raise diagnostic(LibraryMismatch, operation=COLLECTION_MEMBERSHIP)
      }
      (collection, ancestors)
    }
  } catch {
    ClientError(f) if f.http_status == Some(400) &&
      self.library.target_id() is Personal &&
      actual.unwrap_or(0L) > 0L =>
      raise diagnostic(
        LibraryMismatch,
        operation=COLLECTION_MEMBERSHIP,
        status=400,
      )
    e => raise e
  }
}

///|
fn membership_change(
  item : Item,
  collection : CollectionKey,
  add : Bool,
) -> (Array[Json], Array[Json]) raise ClientError {
  fn reject(problem : String) -> ClientError {
    diagnostic(
      InputError,
      operation=COLLECTION_MEMBERSHIP + "." + problem,
      item_key=item.key,
    )
  }
  guard item.version.0 > 0L && item.raw is { "data": Object(fields), .. } else {
    raise reject("invalid_snapshot")
  }
  guard fields.get("parentItem") is (None | Some(False)) else {
    raise reject("not_top_level")
  }
  guard fields.get("deleted") is (None | Some(False)) else {
    raise reject("not_live")
  }
  guard fields.get("collections") is Some(Array(before)) else {
    raise reject("invalid_collections")
  }
  ignore(bibliography_collections(Json::array(before))) catch {
    _ => raise reject("invalid_collections")
  }
  if !(item.data is Bibliography(_)) &&
    !membership_note_or_link_replay(item, fields) {
    let problem = match item.item_type {
      "attachment" => "unsafe_attachment"
      "note" => "unsafe_note"
      _ => "unsupported_type"
    }
    raise reject(problem)
  }
  let collection_value = Json::string(collection.0)
  let after = if add {
    let after = before.copy()
    if !after.contains(collection_value) {
      after.push(collection_value)
    }
    after
  } else {
    before.filter(value => value != collection_value)
  }
  (before, after)
}

///|
fn malformed_membership_snapshot(failure : Failure) -> Bool {
  failure.reason is InvalidResponse && failure.http_status == Some(200)
}

///|
fn same_membership_keys(expected : Json, actual : Json) -> Bool {
  let keys = bibliography_collections(actual) catch { _ => return false }
  guard expected is Array(wanted) && keys.length() == wanted.length() else {
    return false
  }
  keys.iter().all(key => wanted.contains(Json::string(key.0)))
}

///|
fn validate_membership_bibliography(
  item : Item,
  schema : Schema,
) -> BibliographyRules raise ClientError {
  let rules = schema.bibliography_rules(item.item_type)
  guard item.raw is { "data": Object(fields), .. } else { panic() }
  validate_bibliography_replay(fields, Map([]), schema, rules, item.key)
  for field, value in fields {
    guard rules.fields.contains(field) ||
      bibliography_membership_metadata(field, value) else {
      raise diagnostic(
        InputError,
        operation=COLLECTION_MEMBERSHIP,
        item_key=item.key,
      )
    }
  }
  rules
}

///|
fn bibliography_membership_metadata(field : String, value : Json) -> Bool {
  match (field, value) {
    ("key" | "version" | "itemType" | "deleted" | "collections", _) => true
    ("creators", Array(_)) => true // checked by the A5 replay validator
    ("dateAdded" | "dateModified", String(date)) =>
      valid_bibliography_date(date[:])
    ("inPublications", True | False) => true
    ("tags", _) => membership_tags_replay(value)
    ("relations", Object(relations)) => relations.values().all(replay_relation)
    _ => false
  }
}

///|
fn membership_tags_replay(value : Json) -> Bool {
  let normalized = bibliography_tags(value) catch { _ => return false }
  retained_bibliography_tags_match(value, Json::array(normalized))
}

///|
fn membership_note_or_link_replay(
  item : Item,
  fields : Map[String, Json],
) -> Bool {
  let link = item.item_type == "attachment"
  if link {
    guard fields.get("linkMode") == Some(Json::string("linked_url")) &&
      fields.get("url") is Some(String(url)) else {
      return false
    }
    ignore(attachment_url(url)) catch {
      _ => return false
    }
  } else {
    guard item.item_type == "note" && fields.get("note") is Some(String(_)) else {
      return false
    }
  }
  for field, value in fields {
    let safe = match (field, value) {
      (
        "key"
        | "version"
        | "itemType"
        | "parentItem"
        | "deleted"
        | "collections",
        _,
      ) => true
      ("note", String(body)) => membership_note_stable(body)
      ("dateAdded" | "dateModified" | "accessDate", String(date)) =>
        valid_bibliography_date(date[:])
      ("inPublications", True | False) => true
      ("extra", String("")) => true
      ("tags", _) => membership_tags_replay(value)
      ("relations", Object(relations)) =>
        relations.values().all(replay_relation)
      ("linkMode", _) => link // checked above
      ("url" | "title", String(text)) =>
        link &&
        attachment_field_nfc_stable(text) &&
        safe_retained_bibliography_field(field, value)
      ("contentType", String(text)) => link && membership_note_stable(text)
      ("charset", String("")) => link
      ("lastRead", _) =>
        link &&
        item.library is Personal &&
        (nonnegative(value) catch { _ => -1L }) > 0L &&
        (nonnegative(value) catch { _ => -1L }) <= 9007199254740991L
      _ => false
    }
    if !safe {
      return false
    }
  }
  true
}

///|
fn attachment_field_nfc_stable(text : String) -> Bool {
  // Zotero normalizes setField values. ASCII and the unified Han blocks below
  // have NFC_Quick_Check=Yes and combining class zero; these scalars cannot
  // compose with one another. Exclude compatibility ideographs and marks.
  text
  .iter()
  .all(c => {
    c is ('\u0000'..<='\u007f' | '\u3400'..<='\u4dbf' | '\u4e00'..<='\u9fff')
  })
}

///|
fn replay_relation(relation : Json) -> Bool {
  fn uri(text : String) -> Bool {
    !text.is_empty() &&
    !text.iter().any(c => c.is_whitespace() || attachment_control(c))
  }
  match relation {
    String(text) => uri(text)
    Array(values) => {
      let seen : Set[String] = Set([])
      !values.is_empty() &&
      values
      .iter()
      .all(value => {
        guard value is String(text) && uri(text) && !seen.contains(text) else {
          return false
        }
        seen.insert(text)
        true
      })
    }
    _ => false
  }
}

///|
fn membership_note_stable(body : String) -> Bool {
  body.trim(
    chars=" \t\n\r\u000b\u000c\u00a0\u1680\u2000\u2001\u2002\u2003\u2004\u2005\u2006\u2007\u2008\u2009\u200a\u2028\u2029\u202f\u205f\u3000\ufeff",
  ) ==
  body &&
  !body
  .iter()
  .any(c => {
    c
    is ('\u0000'..<='\u0008'
    | '\u000b'
    | '\u000c'
    | '\u000e'..<='\u001f'
    | '\u007f')
  })
}
