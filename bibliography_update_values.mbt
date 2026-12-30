///|
fn Schema::knows_bibliography_field(self : Schema, field : String) -> Bool {
  guard self.raw is { "itemTypes": Array(types), .. } else { return false }
  types
  .iter()
  .any(row => {
    row is { "fields": Array(fields), .. } &&
    fields
    .iter()
    .any(definition => {
      (definition is { "field": String(name), .. } && name == field) ||
      (definition is { "baseField": String(name), .. } && name == field)
    })
  })
}

///|
fn safe_retained_bibliography_field(field : String, value : Json) -> Bool {
  guard value is String(text) else { return false }
  if text.is_empty() {
    return true
  }
  let normalized = bibliography_text(text, field) catch { _ => return false }
  normalized == text
}

///|
fn update_value_matches(field : String, expected : Json, actual : Json) -> Bool {
  if actual is Null && expected is (String("") | Array([])) {
    return true
  }
  match (field, expected, actual) {
    ("creators", Array(wanted), Array(received)) => {
      let roles : Set[String] = Set([])
      for row in wanted {
        guard row is { "creatorType": String(role), .. } else { return false }
        roles.insert(role)
      }
      let normalized = normalize_update_creators(received, roles) catch {
        _ => return false
      }
      equivalent_bibliography_value(field, expected, Json::array(normalized))
    }
    (_, String(_), String(value)) if !value.is_empty() => {
      let normalized = bibliography_text(value, field) catch {
        _ => return false
      }
      equivalent_bibliography_value(field, expected, Json::string(normalized))
    }
    _ => expected == actual
  }
}

///|
fn normalize_update_creators(
  received : Array[Json],
  roles : Set[String],
) -> Array[Json] raise ClientError {
  let input = received.map(row => {
    if row is Object(fields) &&
      fields.contains("lastName") &&
      !fields.contains("name") &&
      fields.get("firstName") is Some(String("")) {
      let copy = fields.copy()
      copy.remove("firstName")
      Json::object(copy)
    } else {
      row
    }
  })
  bibliography_creators(Json::array(input), roles)
}

///|
fn ItemUpdateKind::matches_intent(
  self : ItemUpdateKind,
  row : ItemUpdateRow,
  item : Item,
) -> Bool {
  match self {
    BibliographyFields(_) => row.explicit_matches(item)
    DirectTags(binding) => {
      guard item.version.0 > 0L &&
        item.item_type == row.item.item_type &&
        item.raw is { "data": { "tags": actual, .. }, .. } &&
        row.explicit.get("tags") is Some(expected) else {
        return false
      }
      guard direct_tag_types(actual) is Some(received) else { return false }
      binding.add == received.contains(binding.name) &&
      same_direct_tags(expected, actual)
    }
    ImportMembership(_) => {
      guard item.raw is { "data": Object(fields), .. } else { return false }
      row.changed
      .iter()
      .all(pair => {
        let (name, expected) = pair
        fields.get(name) is Some(actual) &&
        import_membership_equal(name, expected, actual)
      })
    }
    DirectMembership(_) => {
      guard item.version.0 > 0L &&
        item.item_type == row.item.item_type &&
        item.raw is { "data": { "collections": actual, .. }, .. } &&
        row.explicit.get("collections") is Some(expected) else {
        return false
      }
      same_membership_keys(expected, actual)
    }
  }
}

///|
fn ItemUpdateRow::explicit_matches(self : ItemUpdateRow, item : Item) -> Bool {
  guard item.data is Bibliography(_) &&
    item.version.0 > 0L &&
    item.item_type == self.item.item_type &&
    item.raw is { "data": Object(fields), .. } &&
    !fields.contains("parentItem") &&
    fields.get("deleted") is (None | Some(False)) else {
    return false
  }
  self.explicit
  .iter()
  .all(pair => {
    let (field, expected) = pair
    update_value_matches(
      field,
      expected,
      fields.get(field).unwrap_or(Json::null()),
    )
  })
}

///|
fn ItemUpdateRow::retained_matches(
  self : ItemUpdateRow,
  item : Item,
  include_explicit~ : Bool = false,
  direct_tags~ : Bool = false,
) -> Bool {
  guard self.item.raw is { "data": Object(original), .. } &&
    item.raw is { "data": Object(current), .. } else {
    return false
  }
  fn retained(field : String) -> Bool {
    (include_explicit || !self.explicit.contains(field)) &&
    !(field is ("version" | "key" | "dateModified"))
  }
  for field, value in original {
    if !retained(field) {
      continue
    }
    guard current.get(field) is Some(actual) else { return false }
    if same_update_json(value, actual) {
      continue
    }
    if direct_tags {
      if field == "tags" && same_direct_tags(value, actual) {
        continue
      }
      return false
    }
    guard self.rules is Some(rules) else { return false }
    if field == "creators" && value is Array(before) && actual is Array(after) {
      let left = normalize_update_creators(before, rules.roles) catch {
        _ => return false
      }
      let right = normalize_update_creators(after, rules.roles) catch {
        _ => return false
      }
      if same_update_json(Json::array(left), Json::array(right)) {
        continue
      }
    }
    if field == "tags" && retained_bibliography_tags_match(value, actual) {
      continue
    }
    if field == "collections" &&
      equivalent_bibliography_value(field, value, actual) &&
      equivalent_bibliography_value(field, actual, value) {
      continue
    }
    if !reserved_bibliography_field(field) &&
      rules.fields.get(field) == Some(field) &&
      value is String(text) &&
      actual is String(_) {
      let expected = bibliography_text(text, field) catch { _ => return false }
      if update_value_matches(field, Json::string(expected), actual) {
        continue
      }
    }
    return false
  }
  for field in current.keys() {
    if retained(field) && !original.contains(field) {
      return false
    }
  }
  true
}

///|
fn retained_bibliography_tags_match(before : Json, after : Json) -> Bool {
  guard before is Array(left) &&
    after is Array(right) &&
    left.length() == right.length() else {
    return false
  }
  let matched = Array::make(right.length(), false)
  for tag in left {
    let found = for index, candidate in right {
      if !matched[index] &&
        equivalent_bibliography_tag(tag, candidate) &&
        equivalent_bibliography_tag(candidate, tag) {
        matched[index] = true
        break true
      }
    } nobreak {
      false
    }
    if !found {
      return false
    }
  }
  true
}

///|
fn import_membership_equal(field : String, before : Json, after : Json) -> Bool {
  match field {
    "collections" => same_membership_keys(before, after)
    "tags" => same_direct_tags(before, after)
    _ => same_update_json(before, after)
  }
}

///|
fn ItemUpdateRow::retained_import_fields(
  self : ItemUpdateRow,
  now : Item,
) -> Bool {
  guard now.record_library_id() == self.item.record_library_id() &&
    self.item.raw is { "data": Object(before), .. } &&
    now.raw is { "data": Object(after), .. } else {
    return false
  }
  fn retained(field : String) -> Bool {
    !(field is ("dateModified" | "key" | "version")) &&
    !self.changed.contains(field)
  }
  before
  .iter()
  .all(pair => {
    let (field, expected) = pair
    !retained(field) ||
    (
      after.get(field) is Some(actual) &&
      import_membership_equal(field, expected, actual)
    )
  }) &&
  after.keys().all(field => !retained(field) || before.contains(field))
}

///|
fn same_update_json(a : Json, b : Json) -> Bool {
  match (a, b) {
    (Object(x), Object(y)) =>
      x.length() == y.length() &&
      x
      .iter()
      .all(pair => {
        let (key, value) = pair
        y.get(key) is Some(other) && same_update_json(value, other)
      })
    (Array(x), Array(y)) => {
      guard x.length() == y.length() else { return false }
      for i, value in x {
        if !same_update_json(value, y[i]) {
          return false
        }
      }
      true
    }
    (Number(_, ..), Number(_, ..)) => a.stringify() == b.stringify()
    _ => a == b
  }
}
