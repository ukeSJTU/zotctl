///|
fn matches_bibliography(item : Item, submitted : Json) -> Bool {
  guard item.data is Bibliography(_) &&
    item.version.0 > 0L &&
    item.raw is { "data": Object(fields), .. } &&
    !fields.contains("parentItem") &&
    fields.get("deleted") is (None | Some(False)) &&
    submitted is Object(explicit) else {
    return false
  }
  for field, expected in explicit {
    guard fields.get(field) is Some(actual) &&
      equivalent_bibliography_value(field, expected, actual) else {
      return false
    }
  }
  true
}

///|
fn equivalent_bibliography_value(
  field : String,
  expected : Json,
  actual : Json,
) -> Bool {
  if field == "tags" {
    return match (expected, actual) {
      (Array(a), Array(b)) =>
        unordered_bibliography_rows(a, b, equivalent_bibliography_tag)
      _ => false
    }
  }
  if expected == actual {
    return true
  }
  match (field, expected, actual) {
    ("accessDate", String(a), String(b)) =>
      a + "T00:00:00Z" == b || b + "T00:00:00Z" == a
    ("collections", Array(a), Array(b)) =>
      unordered_bibliography_rows(a, b, (x, y) => x == y)
    ("creators", Array(a), Array(b)) => {
      guard a.length() == b.length() else { return false }
      for i, submitted in a {
        let returned = b[i]
        if submitted == returned {
          continue
        }
        guard submitted is Object(fields) &&
          fields.contains("lastName") &&
          !fields.contains("firstName") &&
          returned is Object(other) &&
          other.get("firstName") == Some(Json::string("")) else {
          return false
        }
        let with_default = fields.copy()
        with_default["firstName"] = ""
        guard Json::object(with_default) == returned else { return false }
      }
      true
    }
    _ => false
  }
}

///|
fn unordered_bibliography_rows(
  a : Array[Json],
  b : Array[Json],
  agrees : (Json, Json) -> Bool,
) -> Bool {
  // Input rows are distinct by name/key, so equal cardinality and the
  // presence of every submitted row also reject repeated returned rows.
  a.length() == b.length() &&
  a.iter().all(row => b.iter().any(other => agrees(row, other)))
}

///|
fn equivalent_bibliography_tag(a : Json, b : Json) -> Bool {
  guard a is Object(left) &&
    b is Object(right) &&
    left.get("tag") == right.get("tag") &&
    right.length() == (if right.contains("type") { 2 } else { 1 }) else {
    return false
  }
  let default_type = Json::number(0.0)
  bibliography_tag_type(left.get("type").unwrap_or(default_type))
  is Some(expected) &&
  bibliography_tag_type(right.get("type").unwrap_or(default_type)) ==
  Some(expected)
}
