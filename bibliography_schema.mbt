///|
/// Create a bibliography draft from one strict JSON data object using the
/// captured schema. Preview and submission check the current schema again.
///
/// ```mbt check
/// async test {
///   // The test helper avoids reusing a loopback port in this test process.
///   // When running this example on its own, use @http.Server(@socket.Addr::parse("127.0.0.1:0")).
///   let service = listen_loopback_http()
///   @async.with_task_group(group => {
///     group.spawn_bg(no_wait=true, () => {
///       service.run_forever((request, conn) => {
///         conn.send_response(200, "Fixture", extra_headers={
///           "X-Zotero-Version": "10.0.11",
///           "Zotero-API-Version": "3",
///           "Zotero-Schema-Version": "44",
///           "Zotero-Server-ID": "schema-doc",
///         })
///         if request.path == "/api/schema" {
///           conn.write(
///             b"{\"version\":44,\"itemTypes\":[{\"itemType\":\"book\",\"fields\":[{\"field\":\"title\"}],\"creatorTypes\":[]}]}",
///           )
///         }
///         conn.end_response()
///       })
///     })
///     let client = @zotctl.Client::new(
///       base_url="http://\{service.local_addr()}/api/",
///     )
///     let draft = client
///       .schema()
///       .new_item("{\"itemType\":\"book\",\"title\":\"Example\"}")
///     assert_true(
///       draft.to_json() is { "itemType": "book", "title": "Example", .. },
///     )
///   })
/// }
/// ```
pub fn Schema::new_item(
  self : Schema,
  text : String,
) -> NewItem raise ClientError {
  let input = @json.parse(
    text,
    preserve_number_repr=true,
    reject_duplicate_keys=true,
  ) catch {
    _ => raise diagnostic(InputError, operation="new_bibliography.json")
  }
  self.validate_bibliography(input)
}

///|
priv struct BibliographyRules {
  fields : Map[String, String]
  roles : Set[String]
}

///|
fn Schema::validate_bibliography(
  self : Schema,
  input : Json,
) -> NewItem raise ClientError {
  let invalid = diagnostic(InputError, operation="new_bibliography.itemType")
  guard input is Object(fields) &&
    fields.get("itemType") is Some(String(item_type)) else {
    raise invalid
  }
  guard (classify(item_type, Map([])) catch { _ => Unknown }) is Bibliography(_) else {
    raise invalid
  }
  let rules = self.bibliography_rules(item_type)
  let content = fields.copy()
  content.remove("itemType")
  bibliography_draft(item_type, content, rules.fields, rules.roles)
}

///|
fn Schema::bibliography_rules(
  self : Schema,
  item_type : String,
) -> BibliographyRules raise ClientError {
  let schema = @json.parse(self.text, preserve_number_repr=true) catch {
    _ => panic()
  }
  let malformed = diagnostic(
    InvalidResponse,
    operation="new_bibliography.schema",
  )
  guard schema is { "itemTypes": Array(types), .. } else { raise malformed }
  let mut rules = None
  for row in types {
    guard row
      is {
        "itemType": String(name),
        "fields": Array(fields),
        "creatorTypes": Array(roles),
        ..
      } else {
      raise malformed
    }
    let candidate = decode_bibliography_rules(fields, roles)
    if name == item_type {
      rules = Some(candidate)
    }
  }
  guard rules is Some(rules) else {
    raise diagnostic(InputError, operation="new_bibliography.itemType")
  }
  rules
}

///|
fn decode_bibliography_rules(
  fields : Array[Json],
  roles : Array[Json],
) -> BibliographyRules raise ClientError {
  let invalid = diagnostic(InvalidResponse, operation="new_bibliography.schema")
  let names : Map[String, String] = Map([])
  for field in fields {
    guard field is Object(row) &&
      row.get("field") is Some(String(name)) &&
      schema_protocol_name(name) &&
      !names.contains(name) else {
      raise invalid
    }
    names[name] = name
    if row.get("baseField") is Some(base) {
      guard base is String(base_name) &&
        schema_protocol_name(base_name) &&
        !names.contains(base_name) else {
        raise invalid
      }
      names[base_name] = name
    }
  }
  let allowed : Set[String] = Set([])
  for role in roles {
    guard role is { "creatorType": String(name), .. } &&
      schema_protocol_name(name) &&
      !allowed.contains(name) else {
      raise invalid
    }
    allowed.insert(name)
  }
  { fields: names, roles: allowed, }
}

///|
fn schema_protocol_name(value : String) -> Bool {
  !value.is_empty() &&
  value.iter().all(c => c is ('a'..<='z' | 'A'..<='Z' | '0'..<='9' | '_'))
}
