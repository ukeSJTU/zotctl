///|
/// Immutable selection of bibliography fields to set or clear. Fields not
/// specified are unchanged.
///
/// ```mbt check
/// test {
///   let patch : @zotctl.ItemPatch = @zotctl.ItemPatch::parse("{\"DOI\":null}")
///   ignore(patch)
/// }
/// ```
struct ItemPatch {
  text : String
}

///|
/// Parse one strict JSON field object. Use null to clear a field; omitted
/// fields are unchanged. Field names are resolved against each target's schema.
///
/// ```mbt check
/// test {
///   ignore(@zotctl.ItemPatch::parse("{\"title\":\"Revised\",\"creators\":null}"))
/// }
/// ```
pub fn ItemPatch::parse(text : String) -> ItemPatch raise ClientError {
  let invalid = diagnostic(InputError, operation="item_patch")
  let value = @json.parse(
    text,
    preserve_number_repr=true,
    reject_duplicate_keys=true,
  ) catch {
    _ => raise invalid
  }
  guard value is Object(fields) && !fields.is_empty() else { raise invalid }
  for name, value in fields {
    guard schema_protocol_name(name) &&
      (name == "creators" || !reserved_bibliography_field(name)) else {
      raise invalid
    }
    match (name, value) {
      (_, Null) | ("creators", Array(_)) => ()
      ("creators", _) => raise invalid
      (_, String(text)) if !text.trim().is_empty() && !text.contains("\u0000") =>
        ()
      _ => raise invalid
    }
  }
  { text, }
}
