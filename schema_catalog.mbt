///|
/// An ordered directory row. Use `name` in protocol requests and `localized`
/// for display; the two are not interchangeable.
///
/// ```mbt check
/// test {
///   let label = (entry : @zotctl.SchemaCatalogEntry) => entry.localized
///   ignore(label)
/// }
/// ```
pub struct SchemaCatalogEntry {
  name : String
  localized : String
}

///|
/// A read-only directory with the service instance and schema version that
/// supplied it.
///
/// ```mbt check
/// test {
///   let names = (result : @zotctl.SchemaCatalogResult) => {
///     result.entries.map(entry => entry.name)
///   }
///   ignore(names)
/// }
/// ```
pub struct SchemaCatalogResult {
  server_id : ServerId
  zotero_schema_version : Int32
  entries : ArrayView[SchemaCatalogEntry]
}

///|
/// Read global directories without selecting a library.
///
/// ```mbt check
/// test {
///   let catalog : @zotctl.SchemaCatalog = @zotctl.Client::new().schema_catalog()
///   ignore(catalog)
/// }
/// ```
struct SchemaCatalog {
  client : Client
}

///|
/// Prepare a global directory handle without network I/O.
///
/// ```mbt check
/// test {
///   ignore(@zotctl.Client::new().schema_catalog())
/// }
/// ```
pub fn Client::schema_catalog(self : Client) -> SchemaCatalog {
  { client: self, }
}

///|
/// List supported item types in the service's order.
///
/// ```mbt check
/// test {
///   let catalog = @zotctl.Client::new().schema_catalog()
///   let read : async () -> @zotctl.SchemaCatalogResult = () => {
///     catalog.item_types()
///   }
///   ignore(read)
/// }
/// ```
pub async fn SchemaCatalog::item_types(
  self : SchemaCatalog,
) -> SchemaCatalogResult {
  self.read_directory("itemTypes", "itemType", "schema.item_types")
}

///|
async fn SchemaCatalog::read_directory(
  self : SchemaCatalog,
  path : String,
  name_key : String,
  operation : String,
  item_type? : String,
) -> SchemaCatalogResult {
  let query = match item_type {
    Some(value) => item_type_query(value, operation)
    None => ""
  }
  let client = self.client
  let info = client.discover_server(strict_instance=true)
  let reply = client.read(
    {
      url: client.url + path + query,
      headers: {
        "Zotero-Server-ID": info.server_id.0,
        "Zotero-API-Version": "3",
      },
      operation,
      require_instance_on_success: true,
    },
    catalog_version=info.zotero_schema_version,
  )
  guard reply.status == 200 else {
    let reason = if reply.status == 400 && item_type is Some(_) {
      InputError
    } else {
      schema_http_failure(reply.status)
    }
    raise diagnostic(reason, status=reply.status, operation~)
  }
  let invalid = diagnostic(InvalidResponse, status=200, operation~)
  let text = @utf8.decode(reply.body) catch { _ => raise invalid }
  let raw = @json.parse(text, reject_duplicate_keys=true) catch {
    _ => raise invalid
  }
  guard raw is Array(rows) else { raise invalid }
  let seen : Set[String] = Set([])
  let entries = rows.map(row => {
    guard row is Object(fields) &&
      fields.get(name_key) is Some(String(name)) &&
      fields.get("localized") is Some(String(localized)) &&
      valid_catalog_text(name) &&
      valid_catalog_text(localized) &&
      !seen.contains(name) else {
      raise invalid
    }
    seen.insert(name)
    { name, localized, }
  })
  {
    server_id: info.server_id,
    zotero_schema_version: info.zotero_schema_version,
    entries: entries[:],
  }
}

///|
/// List all item fields, regardless of the item type they apply to.
///
/// ```mbt check
/// test {
///   let catalog = @zotctl.Client::new().schema_catalog()
///   let read : async () -> @zotctl.SchemaCatalogResult = () => {
///     catalog.item_fields()
///   }
///   ignore(read)
/// }
/// ```
pub async fn SchemaCatalog::item_fields(
  self : SchemaCatalog,
) -> SchemaCatalogResult {
  self.read_directory("itemFields", "field", "schema.item_fields")
}

///|
/// List the fields applicable to an item type's protocol name.
///
/// ```mbt check
/// test {
///   let catalog = @zotctl.Client::new().schema_catalog()
///   let read : async () -> @zotctl.SchemaCatalogResult = () => {
///     catalog.fields_for_type("book")
///   }
///   ignore(read)
/// }
/// ```
pub async fn SchemaCatalog::fields_for_type(
  self : SchemaCatalog,
  item_type : String,
) -> SchemaCatalogResult {
  self.read_directory(
    "itemTypeFields",
    "field",
    "schema.fields_for_type",
    item_type~,
  )
}

///|
/// List the creator roles applicable to an item type's protocol name.
///
/// ```mbt check
/// test {
///   let catalog = @zotctl.Client::new().schema_catalog()
///   let read : async () -> @zotctl.SchemaCatalogResult = () => {
///     catalog.creator_types_for_type("book")
///   }
///   ignore(read)
/// }
/// ```
pub async fn SchemaCatalog::creator_types_for_type(
  self : SchemaCatalog,
  item_type : String,
) -> SchemaCatalogResult {
  self.read_directory(
    "itemTypeCreatorTypes",
    "creatorType",
    "schema.creator_types_for_type",
    item_type~,
  )
}

///|
fn catalog_control(c : Char) -> Bool {
  c
  is ('\u{0000}'..<='\u{001F}'
  | '\u{007F}'..<='\u{009F}'
  | '\u{2028}'..<='\u{2029}'
  | '\u{061C}'
  | '\u{200E}'..<='\u{200F}'
  | '\u{202A}'..<='\u{202E}'
  | '\u{2066}'..<='\u{2069}')
}

///|
fn valid_catalog_text(value : String) -> Bool {
  value.iter().any(c => !c.is_whitespace()) &&
  !value.iter().any(catalog_control)
}

///|
fn item_type_query(
  value : String,
  operation : String,
) -> String raise ClientError {
  guard !value.is_empty() &&
    !value.iter().any(c => c.is_whitespace() || catalog_control(c)) else {
    raise diagnostic(InputError, operation~)
  }
  "?itemType=" + percent_encode(value)
}

///|
/// List creator name fields. Zotero supplies their labels in English.
///
/// ```mbt check
/// test {
///   let catalog = @zotctl.Client::new().schema_catalog()
///   let read : async () -> @zotctl.SchemaCatalogResult = () => {
///     catalog.creator_fields()
///   }
///   ignore(read)
/// }
/// ```
pub async fn SchemaCatalog::creator_fields(
  self : SchemaCatalog,
) -> SchemaCatalogResult {
  self.read_directory("creatorFields", "field", "schema.creator_fields")
}
