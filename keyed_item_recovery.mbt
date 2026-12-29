///|
async fn KeyedItemPreview::check_keyed_item(
  self : KeyedItemPreview,
  highest_library_version : Int64,
  grant : Authorization,
) -> ItemUpdateCheck {
  let client = self.items.library.client
  try {
    let info = client.attachment_write_server()
    let schema = client.schema_at(info)
    match self.items.read_keyed_item(self.key, self.actual_library) {
      None => {
        let (observed, actual) = self.items.prove_keyed_absence(
          self.key,
          self.actual_library,
          grant~,
        )
        guard actual == self.actual_library &&
          (
            !self.is_keyed_library_anchored() ||
            observed >= highest_library_version
          ) else {
          raise self.keyed_item_error(InvalidResponse)
        }
        Absent
      }
      Some(current) => {
        let (intent, retained) = self.check_keyed_content(schema, current)
        let newer = current.version.0 >
          self.original_version.map(v => v.0).unwrap_or(0L)
        Current(current.version, newer && intent, retained)
      }
    }
  } catch {
    ClientError(f) => CheckFailed(f)
    e => raise e
  }
}

///|
fn KeyedItemPreview::check_keyed_content(
  self : KeyedItemPreview,
  schema : Schema,
  current : Item,
) -> (Bool, Bool) raise ClientError {
  guard current.data is Bibliography(_) &&
    current.raw is { "data": Object(fields), .. } &&
    !fields.contains("parentItem") &&
    fields.get("deleted") is (None | Some(False)) else {
    return (false, false)
  }
  match (self.input, self.original) {
    (KeyedPatch(patch, _), Some(before)) => {
      let (_, row) = preview_bibliography_row(before, patch, schema)
      (row.explicit_matches(current), row.retained_matches(current))
    }
    (KeyedPatch(_, _), None) =>
      (matches_bibliography(current, Json::object(self.payload)), true)
    (KeyedPut(draft), _) => {
      let intent = self.payload
        .iter()
        .all(pair => {
          let (field, expected) = pair
          let actual = fields.get(field).unwrap_or(Json::null())
          keyed_put_value_matches(field, expected, actual)
        })
      let (changes, _) = plan_keyed_put(schema, self.key, Some(current), draft) catch {
        _ => return (intent, false)
      }
      guard changes is Object(changes) else { panic() }
      (intent, changes.keys().all(field => self.payload.contains(field)))
    }
  }
}
