///|
/// A target bibliography and whether it is in the trash.
///
/// ```mbt check
/// test {
///   let key = (row : @zotctl.ImportLibraryItem) => row.item.key
///   ignore(key)
/// }
/// ```
pub struct ImportLibraryItem {
  item : Item
  recycled : Bool
}

///|
/// Complete bibliography evidence from one target library version.
/// `user_id` distinguishes anonymous `Some(0)` from an unobserved account.
///
/// ```mbt check
/// test {
///   let observed = (snapshot : @zotctl.ImportSnapshot) => snapshot.user_id
///   ignore(observed)
/// }
/// ```
pub struct ImportSnapshot {
  entries : Array[ImportLibraryItem]
  server_id : ServerId
  library : LibraryId
  user_id : Int64?
  version : LibraryVersion
  schema : Schema?
  priv items : Items
  priv versions : Map[String, Int64]
  priv metadata : Map[String, ImportMetadataEvidence]
  priv records : Map[String, Json]?
  priv collections : Map[String, (Int64, String, String?)]?
}

///|
#derive(Eq)
priv struct ImportMetadataEvidence {
  item_type : String
  recycled : Bool
  title : String
  date : String
  doi : String?
  creators : String
}

///|
/// Scan the entire library, including the trash, without authorization.
/// Two independent versions tables must agree with the item pages. With
/// `with_schema`, the reads are bound to the discovered schema version and
/// bibliography metadata uses its runtime aliases. `track_records` also
/// witnesses retained item data when planning strict import updates.
///
/// ```mbt check
/// test {
///   let items = @zotctl.Client::new().personal_library().items()
///   let scan : async () -> @zotctl.ImportSnapshot = () => {
///     items.scan_import(with_schema=true, track_records=true)
///   }
///   ignore(scan)
/// }
/// ```
pub async fn Items::scan_import(
  self : Items,
  with_schema~ : Bool = false,
  track_records~ : Bool = false,
) -> ImportSnapshot {
  if self.library.target_id() is Group(group) && group.0 > MAX_IMPORT_INTEGER {
    raise diagnostic(InputError, operation=SCAN_IMPORT)
  }
  let schema = if with_schema {
    Some(self.library.client.schema())
  } else {
    None
  }
  self.scan_import_rechecked(None, schema, track_records~)
}

///|
async fn Items::scan_import_rechecked(
  self : Items,
  user : Int64?,
  schema : Schema?,
  track_records~ : Bool = false,
) -> ImportSnapshot {
  let account = Ref(user)
  self.scan_import_round(account, schema, track_records~) catch {
    ClientError(failure) if failure.reason is VersionConflict =>
      self.scan_import_round(account, schema, track_records~)
    e => raise e
  }
}

///|
async fn Items::scan_import_round(
  self : Items,
  account : Ref[Int64?],
  schema : Schema?,
  track_records~ : Bool,
) -> ImportSnapshot {
  let operation = SCAN_IMPORT
  let library = self.library.target_id()
  let client = self.library.client
  let (server_id, headers) = client.bound_headers(strict_instance=true)
  let invalid = diagnostic(InvalidResponse, operation~, status=200)
  guard server_id.safe_for_report() else { raise invalid }
  if schema is Some(schema) && schema.server_id.0 != server_id.0 {
    raise diagnostic(InstanceChanged, operation~)
  }
  let catalog_version = schema.map(value => value.zotero_schema_version)
  let before = read_import_versions(
    client,
    library,
    account.val,
    headers,
    catalog_version,
  )
  let query = ItemQuery::new()
  let entries = []
  let metadata = Map([])
  let records = if track_records { Some(Map([])) } else { None }
  let rules_by_type : Map[String, BibliographyRules] = Map([])
  let versions : Map[String, Int64] = Map([])
  let version = for start = 0, limit = 100, expected = None {
    let path = query.page_path(LibraryItems, start, limit, None) +
      "&includeTrashed=1"
    let route = library.collection_api_path(account.val)
    let url = client.url + route + "/" + path
    let reply = client.read(
      { url, headers, operation, require_instance_on_success: true, },
      catalog_version?,
      strict_instance=true,
    )
    let page = decode_page(
      path, library, reply, server_id, start, limit, operation,
    )
    let drift = expected is Some((total, version)) &&
      (page.version.0 != version || page.total != total)
    // A drifting page must still prove its account, links and row format.
    // Keys repeated across different snapshots do not by themselves prove corruption.
    if drift {
      versions.clear()
    }
    if reply.headers.get("Link") is Some(link) {
      check_bibliography_link(
        link,
        url,
        page,
        limit,
        query.sort,
        include_trashed=true,
        operation~,
      )
    }
    if page.personal_user_id() is Some(actual) {
      guard account.val.unwrap_or(actual) == actual &&
        actual <= MAX_IMPORT_INTEGER else {
        raise diagnostic(LibraryMismatch, operation~)
      }
      account.val = Some(actual)
    }
    for item in page.entries {
      guard !versions.contains(item.key.0) && item.version.0 <= page.version.0 else {
        raise invalid
      }
      versions[item.key.0] = item.version.0
      guard item.raw is { "data": Object(fields) as data, .. } else {
        raise invalid
      }
      if records is Some(records) {
        records[item.key.0] = @json.parse(
          data.stringify(),
          preserve_number_repr=true,
        ) catch {
          _ => raise invalid
        }
      }
      let recycled = match fields.get("deleted") {
        Some(True) => true
        Some(False) | None => false
        _ => raise invalid
      }
      match item.data {
        Bibliography(data) => {
          let fixed = scan_bibliography_aliases(item.item_type, fields, data)
          let normalized = match schema {
            Some(schema) => {
              let rules = match rules_by_type.get(item.item_type) {
                Some(rules) => rules
                None => {
                  let rules = schema.bibliography_rules(item.item_type) catch {
                    _ => raise invalid
                  }
                  rules_by_type[item.item_type] = rules
                  rules
                }
              }
              import_metadata_aliases(fields, fixed, rules, invalid)
            }
            None => fixed
          }
          metadata[item.key.0] = {
            item_type: item.item_type,
            recycled,
            title: normalized.title,
            date: normalized.date,
            doi: normalized.doi,
            creators: fields
            .get("creators")
            .map(value => value.stringify())
            .unwrap_or("[]"),
          }
          entries.push({
            item: { ..item, data: Bibliography(normalized), },
            recycled,
          })
        }
        Unknown => raise invalid
        _ => ()
      }
    }
    if drift {
      raise diagnostic(VersionConflict, operation~)
    }
    guard page.next_start is Some(next) else { break page.version }
    continue next,
      (page.total - next).min(100),
      Some((page.total, page.version.0))
  }
  let after = read_import_versions(
    client,
    library,
    account.val,
    headers,
    catalog_version,
  )
  guard before.0 == version.0 &&
    after.0 == version.0 &&
    import_versions_equal(before.1, versions) &&
    import_versions_equal(after.1, versions) else {
    raise diagnostic(VersionConflict, operation~)
  }
  {
    entries,
    server_id,
    library,
    user_id: account.val,
    version,
    schema,
    items: self,
    versions,
    metadata,
    records,
    collections: None,
  }
}

///|
fn import_metadata_aliases(
  fields : Map[String, Json],
  data : BibliographicData,
  rules : BibliographyRules,
  invalid : ClientError,
) -> BibliographicData raise ClientError {
  fn mapped(base : String, fallback : String) -> String raise ClientError {
    guard rules.fields.get(base) is Some(name) && name != base else {
      return fallback
    }
    match fields.get(name) {
      None => fallback
      Some(String(text)) if (!fields.contains(base) && fallback.is_empty()) ||
        fallback == text => text
      _ => raise invalid
    }
  }
  let doi = mapped("DOI", data.doi.unwrap_or(""))
  {
    ..data,
    title: mapped("title", data.title),
    date: mapped("date", data.date),
    doi: if doi.is_empty() {
      None
    } else {
      Some(doi)
    },
  }
}

///|
const SCAN_IMPORT = "items.scan_import"

///|
const MAX_IMPORT_INTEGER = 9007199254740991L

///|
async fn read_import_versions(
  client : Client,
  library : LibraryId,
  user_id : Int64?,
  headers : Map[@http.CaseInsensitiveString, String],
  catalog_version : Int32?,
) -> (Int64, Map[String, Int64]) {
  let operation = SCAN_IMPORT
  let route = library.collection_api_path(user_id)
  let reply = client.read(
    {
      url: client.url + route + "/items?includeTrashed=1&format=versions",
      headers,
      operation,
      require_instance_on_success: true,
    },
    catalog_version?,
    strict_instance=true,
  )
  reply.require_collection_success(operation)
  let invalid = diagnostic(InvalidResponse, operation~, status=200)
  let version = collection_version(reply, operation)
  guard version <= MAX_IMPORT_INTEGER else { raise invalid }
  let body = parse_creation_report(reply.body) catch { _ => raise invalid }
  guard body is Object(rows) &&
    reply.headers.get("Total-Results") is Some(total) &&
    decimal(total) == Some(rows.length()) else {
    raise invalid
  }
  let versions = Map([])
  for name, value in rows {
    let (key, number) = (ItemKey::parse(name), nonnegative(value)) catch {
      _ => raise invalid
    }
    guard number <= version else { raise invalid }
    versions[key.0] = number
  }
  (version, versions)
}

///|
fn import_versions_equal(
  left : Map[String, Int64],
  right : Map[String, Int64],
) -> Bool {
  left.length() == right.length() &&
  left
  .iter()
  .all(row => {
    let (key, version) = row
    right.get(key) == Some(version)
  })
}
