///|
test "ImportInput::parse_zotero rejects duplicate keys in nested fields without echoing the input" {
  let parsed = Ok(
    @import.ImportInput::parse_zotero(
      b"{\"itemType\":\"book\",\"tags\":[{\"tag\":\"secret-marker\",\"tag\":\"other\"}]}",
    ),
  ) catch {
    e => Err(e)
  }
  assert_true(parsed is Err(@import.InvalidZoteroJson))
}

///|
test "ImportInput::parse_zotero rejects a complete object followed by truncated JSON" {
  let parsed = Ok(
    @import.ImportInput::parse_zotero(b"{\"itemType\":\"book\"}["),
  ) catch {
    e => Err(e)
  }
  assert_true(parsed is Err(@import.InvalidZoteroJson))
}

///|
test "ImportInput::parse_zotero rejects malformed UTF-8 rather than replacing it" {
  let parsed = Ok(
    @import.ImportInput::parse_zotero(
      b"{\"itemType\":\"book\",\"title\":\"\xff\"}",
    ),
  ) catch {
    e => Err(e)
  }
  assert_true(parsed is Err(@import.InvalidZoteroJson))
}

///|
test "ImportInput::parse_zotero rejects a scalar even with explicit Zotero format" {
  let parsed = Ok(@import.ImportInput::parse_zotero(b"42")) catch {
    e => Err(e)
  }
  assert_true(parsed is Err(@import.InvalidZoteroJson))
}

///|
test "ImportInput::parse_zotero requires explicit format for ambiguous mixed object formats" {
  let input = b"[{\"itemType\":\"book\"},{\"type\":\"article\"}]"
  let parsed = Ok(@import.ImportInput::parse_zotero(input)) catch {
    e => Err(e)
  }
  assert_true(parsed is Err(@import.AmbiguousImportFormat))
  ignore(@import.ImportInput::parse_zotero(input, explicit_format=true))
}

///|
test "ImportInput::parse_zotero accepts explicitly formatted empty arrays, but does not infer them" {
  let parsed = Ok(@import.ImportInput::parse_zotero(b"[]")) catch {
    e => Err(e)
  }
  assert_true(parsed is Err(@import.AmbiguousImportFormat))
  ignore(@import.ImportInput::parse_zotero(b"[]", explicit_format=true))
}

///|
test "ImportInput::parse_zotero retains non-objects for per-row validation on a mixed array" {
  ignore(
    @import.ImportInput::parse_zotero(b"[null,{\"itemType\":\"book\"},17]"),
  )
}

///|
test "ImportInput::rows returns independent copies with original zero-based positions" {
  let input = @import.ImportInput::parse_zotero(
    b"[null,{\"itemType\":\"book\",\"tags\":[{\"tag\":\"original\"}]}]",
  )
  let exposed = input.rows()
  guard exposed is [Null, Object(fields)] && fields["tags"] is Array(tags) else {
    fail("expected original rows in order")
  }
  tags.clear()
  exposed[0] = Json::string("replacement")
  assert_true(
    input.rows() is [Null, { "tags": [{ "tag": String("original"), .. }], .. }],
  )
}
