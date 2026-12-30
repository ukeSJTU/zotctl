///|
test "ImportInput infers CSL JSON without discarding malformed rows" {
  let input = @import.ImportInput::parse(b"[null,{\"type\":\"book\"}]")
  assert_true(input.format() is CslJson)
  assert_true(input.rows() is [Null, { "type": String("book"), .. }])
}

///|
test "ImportInput preserves DOI list positions, CRLF and final terminators" {
  let input = @import.ImportInput::parse(
    b"10.42/First\r\n\r\n doi:10.42/Second \n",
    format=DoiList,
  )
  assert_true(
    input.rows()
    is [String("10.42/First"), String(""), String(" doi:10.42/Second ")],
  )
  assert_true(@import.ImportInput::parse(b"", format=DoiList).rows().is_empty())
}

///|
test "ImportInput only infers DOI when every row is a recognized DOI" {
  let input = @import.ImportInput::parse(
    b"10.42/First\nhttps://doi.org/10.42/Second%3F\n",
  )
  assert_true(input.format() is DoiList)
  for
    bytes in [
      b"10.42/First\n\n10.42/Second", b"10.42/First\n{\"DOI\":\"10.42/Second\"}",
      b"{\"DOI\":\"10.42/First\"",
    ] {
    let parsed = Ok(@import.ImportInput::parse(bytes)) catch { e => Err(e) }
    assert_true(parsed is Err(@import.AmbiguousImportFormat))
  }
}

///|
test "ImportInput explicit CSL rejects duplicate keys, trailing content and malformed UTF-8" {
  for
    bytes in [
      b"{\"type\":\"book\",\"type\":\"chapter\"}", b"{\"type\":\"book\"} true", b"{\"type\":\"book\",\"title\":\"\xff\"}",
    ] {
    let parsed = Ok(@import.ImportInput::parse(bytes, format=CslJson)) catch {
      e => Err(e)
    }
    assert_true(parsed is Err(@import.InvalidCslJson))
  }
}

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
