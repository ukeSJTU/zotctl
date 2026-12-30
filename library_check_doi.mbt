///|
fn apply_scan_doi_evidence(
  schema : Schema,
  items : Array[Item],
  invalid : ClientError,
) -> Set[String] raise ClientError {
  guard schema.raw is { "itemTypes": Array(types), .. } else { raise invalid }
  let fields_by_type : Map[String, String] = Map([])
  let missing : Set[String] = Set([])
  for index, item in items {
    let field = match fields_by_type.get(item.item_type) {
      Some(field) => field
      None => {
        let mut declared = None
        for row in types {
          if row
            is {
              "itemType": String(name),
              "fields": Array(fields),
              "creatorTypes": Array(roles),
              ..
            } &&
            name == item.item_type {
            guard !fields
              .iter()
              .any(field => field is { "field": "DOI", "baseField": _, .. }) else {
              raise invalid
            }
            let rules = decode_bibliography_rules(fields, roles) catch {
              _ => raise invalid
            }
            declared = rules.fields.get("DOI")
            break
          }
        }
        guard declared is Some(field) else { raise invalid }
        fields_by_type[item.item_type] = field
        field
      }
    }
    guard item.raw is { "data": Object(fields), .. } else { raise invalid }
    let canonical = fields.get("DOI")
    let value = match fields.get(field) {
      None =>
        match canonical {
          Some(String(value)) => value
          None => ""
          _ => raise invalid
        }
      Some(String(value)) if canonical is None ||
        (canonical is Some(String(base)) && base == value) => value
      _ => raise invalid
    }
    guard item.data is Bibliography(data) else { raise invalid }
    let doi = if value.iter().all(Char::is_whitespace) {
      missing.insert(item.key.0)
      None
    } else {
      Some(value)
    }
    items[index] = { ..item, data: Bibliography({ ..data, doi, }), }
  }
  missing
}
