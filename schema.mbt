///|
priv struct SchemaSnapshot {
  id : ServerId
  version : Int32
  text : String
}

///|
/// A complete global schema snapshot, not a library version.
pub struct Schema {
  server_id : ServerId
  zotero_schema_version : Int32
  raw : Json
  priv text : String
}

///|
fn schema_http_failure(status : Int32) -> Reason {
  match status {
    401 => AuthRequired
    501 => UnsupportedVersion
    412 => InstanceChanged
    200..<300 | 304 => InvalidResponse
    _ => HttpError
  }
}

///|
/// Discover the current instance and read its global schema.
///
/// ```mbt check
/// test {
///   let client = @zotctl.Client::new()
///   let read : async () -> @zotctl.Schema = () => client.schema()
///   ignore(read)
/// }
/// ```
pub async fn Client::schema(self : Client) -> Schema {
  self.schema_at(self.server_info())
}

///|
async fn Client::schema_at(self : Client, info : ServerInfo) -> Schema {
  let id = info.server_id
  guard valid_record_instance(id.0) && !id.0.iter().any(catalog_control) else {
    raise diagnostic(InvalidResponse, operation="schema", status=200)
  }
  let version = info.zotero_schema_version
  if self.schema_snapshot.val is Some(cached) &&
    cached.id.0 == id.0 &&
    cached.version == version {
    return {
      server_id: id,
      zotero_schema_version: version,
      raw: @json.parse(cached.text, preserve_number_repr=true),
      text: cached.text,
    }
  }
  let (_, headers) = self.bound_headers()
  let reply = self.read({
    url: self.url + "schema",
    headers,
    operation: "schema",
    require_instance_on_success: false,
  })
  guard reply.status == 200 else {
    raise diagnostic(
      schema_http_failure(reply.status),
      operation="schema",
      status=reply.status,
    )
  }
  let invalid = diagnostic(
    InvalidResponse,
    operation="schema",
    status=reply.status,
  )
  guard reply.headers.get("Zotero-Server-ID") == Some(id.0) &&
    reply.headers.get("Zotero-Schema-Version") is Some(h) &&
    decimal(h) == Some(version) else {
    raise invalid
  }
  let text = @utf8.decode(reply.body) catch { _ => raise invalid }
  let raw = @json.parse(
    text,
    preserve_number_repr=true,
    reject_duplicate_keys=true,
  ) catch {
    _ => raise invalid
  }
  guard raw is { "version": v, "itemTypes": Array(types), .. } &&
    v.stringify() == version.to_string() &&
    !types.is_empty() else {
    raise invalid
  }
  let seen : Set[String] = Set([])
  for entry in types {
    guard entry
      is {
        "itemType": String(name),
        "fields": Array(_),
        "creatorTypes": Array(_),
        ..
      } &&
      !name.trim().is_empty() &&
      !seen.contains(name) else {
      raise invalid
    }
    seen.insert(name)
  }
  self.schema_snapshot.val = Some({ id, version, text, })
  {
    server_id: info.server_id,
    zotero_schema_version: info.zotero_schema_version,
    raw,
    text,
  }
}
