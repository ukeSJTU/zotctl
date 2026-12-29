///|
const CREATE_COLLECTION = "items.create.collection"

///|
fn NewItem::collection_identifiers_allowed(
  self : NewItem,
  allowed : (String) -> Bool,
) -> Bool {
  match self.to_json() {
    { "collections": Array(keys), .. } =>
      keys.iter().all(key => key is String(value) && allowed(value))
    _ => true
  }
}

///|
async fn Items::create_collections(
  self : Items,
  id : ServerId,
  rows : Array[Json],
  expected? : Map[String, (Int64, Int64)],
) -> Map[String, (Int64, Int64)] {
  let observations = Map([])
  for row in rows {
    if row is { "collections": Array(keys), .. } {
      for key in keys {
        guard key is String(key) else { panic() }
        if !observations.contains(key) {
          observations[key] = self.create_collection(id, key) catch {
            ClientError(f) if expected is Some(_) &&
              f.reason is (NotFound | InputError) =>
              raise create_collection_conflict()
            e => raise e
          }
        }
      }
    }
  }
  if expected is Some(previous) && previous != observations {
    raise create_collection_conflict()
  }
  observations
}

///|
fn create_collection_library_id(
  library : LibraryId,
  collections : Map[String, (Int64, Int64)],
  parent_ids : Array[Int64],
  operation : String,
) -> Int64? raise ClientError {
  guard library is Personal else { return None }
  let mut id = None
  for _, observed in collections {
    id = merge_create_library_id(id, observed.0, operation)
  }
  for observed in parent_ids {
    id = merge_create_library_id(id, observed, operation)
  }
  id
}

///|
fn merge_create_library_id(
  id : Int64?,
  observed : Int64,
  operation : String,
) -> Int64? raise ClientError {
  // `users/0` selects personal storage, but does not identify its account.
  guard observed > 0L else { return id }
  guard id is None || id == Some(observed) else {
    raise diagnostic(LibraryMismatch, operation~)
  }
  Some(observed)
}

///|
fn Item::matches_create_source(self : Item, library_id : Int64?) -> Bool {
  library_id is None ||
  self.record_library_id() == library_id.unwrap().to_string()
}

///|
fn create_collection_conflict() -> ClientError {
  diagnostic(HttpError, operation=CREATE_COLLECTION, status=412)
}

///|
async fn Items::create_collection(
  self : Items,
  id : ServerId,
  key : String,
) -> (Int64, Int64) {
  let library = self.library.target_id()
  let client = self.library.client
  let reply = client.read({
    url: client.url + library.api_path() + "/collections/" + key,
    headers: { "Zotero-API-Version": "3", "Zotero-Server-ID": id.0 },
    operation: CREATE_COLLECTION,
    require_instance_on_success: true,
  })
  guard reply.status == 200 else {
    let reason = match reply.status {
      404 => Reason::NotFound
      401 => AuthRequired
      412 => InstanceChanged
      501 => UnsupportedVersion
      _ => HttpError
    }
    raise diagnostic(reason, operation=CREATE_COLLECTION, status=reply.status)
  }
  let invalid = diagnostic(
    InvalidResponse,
    operation=CREATE_COLLECTION,
    status=200,
  )
  let raw = @json.parse(
    @utf8.decode(reply.body),
    preserve_number_repr=true,
    reject_duplicate_keys=true,
  ) catch {
    _ => raise invalid
  }
  guard reply.headers.get("Zotero-Server-ID") == Some(id.0) &&
    raw
    is {
      "key": String(actual),
      "version": ver,
      "library": { "type": String(kind), "id": lib, .. },
      "data": Object(data),
      ..
    } &&
    actual == key else {
    raise invalid
  }
  let version = nonnegative(ver) catch { _ => raise invalid }
  let library_id = nonnegative(lib) catch { _ => raise invalid }
  let belongs = match library {
    Personal => kind == "user"
    Group(group) => kind == "group" && library_id == group.0
  }
  guard belongs else {
    raise diagnostic(LibraryMismatch, operation=CREATE_COLLECTION, status=200)
  }
  guard version > 0L &&
    reply.headers.get("Last-Modified-Version") == Some(version.to_string()) &&
    data.get("key") is (None | Some(String(_))) &&
    (data.get("key") is None || data.get("key") == Some(Json::string(key))) &&
    (
      data.get("version") is None ||
      data.get("version").unwrap().stringify() == version.to_string()
    ) else {
    raise invalid
  }
  match data.get("deleted") {
    None | Some(False) => (library_id, version)
    Some(True) =>
      raise diagnostic(InputError, operation=CREATE_COLLECTION, status=200)
    _ => raise invalid
  }
}
