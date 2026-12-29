///|
test "ItemPatch rejects an empty JSON field object" {
  let result = Ok(@zotctl.ItemPatch::parse("{}")) catch { e => Err(e) }
  guard result is Err(@zotctl.ClientError(error)) else {
    fail("expected an input error for an empty patch")
  }
  assert_true(error.reason is InputError)
}

///|
test "ItemPatch rejects duplicate JSON field names" {
  let result = Ok(@zotctl.ItemPatch::parse("{\"DOI\":\"10/x\",\"DOI\":null}")) catch {
    e => Err(e)
  }
  guard result is Err(@zotctl.ClientError(error)) else {
    fail("duplicate DOI set/clear must not choose a winner")
  }
  assert_true(error.reason is InputError)
}

///|
test "ItemPatch rejects non-text scalar setters before any target reads" {
  for
    input in [
      "{\"title\":1}", "{\"title\":false}", "{\"title\":[]}", "{\"creators\":\"a person\"}",
    ] {
    let result = Ok(@zotctl.ItemPatch::parse(input)) catch { e => Err(e) }
    assert_true(result is Err(@zotctl.ClientError({ reason: InputError, .. })))
  }
}

///|
test "ItemPatch rejects fields reserved for separate operations" {
  for
    field in [
      "itemType", "key", "version", "parentItem", "deleted", "relations", "extra",
      "tags", "collections",
    ] {
    let result = Ok(@zotctl.ItemPatch::parse("{\"\{field}\":null}")) catch {
      e => Err(e)
    }
    guard result is Err(@zotctl.ClientError(error)) else {
      fail("accepted a reserved bibliography field: \{field}")
    }
    assert_true(error.reason is InputError)
  }
}
