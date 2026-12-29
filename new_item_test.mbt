///|
test "note draft escapes text once and preserves line breaks" {
  let draft = @zotctl.NewItem::note(
    Text(" &<>\"'&amp;绘画\r\n\r\n\n尾\r行 "),
  )
  let expected : Json = {
    "itemType": "note",
    "note": "<p> &amp;&lt;&gt;&quot;&#39;&amp;amp;绘画<br><br><br>尾<br>行 </p>",
  }
  assert_eq(draft.to_json(), expected)
  assert_eq(draft.to_json(), expected)
}

///|
test "note draft preserves trusted HTML and isolates parent and snapshots" {
  let parent = @zotctl.ItemKey::parse("ABCD2345")
  let html = " <p title=\"sample\">A &amp; B</p>\r\n"
  let draft = @zotctl.NewItem::note(Html(html), parent~)
  let expected : Json = {
    "itemType": "note",
    "note": html,
    "parentItem": "ABCD2345",
  }
  let mutated = draft.to_json()
  let untouched = draft.to_json()
  guard mutated is Object(fields) else { fail("expected object") }
  fields["note"] = "modified"
  fields["parentItem"] = "EFGH2345"
  fields["key"] = "ABCD2345"
  fields["version"] = 8
  assert_eq(untouched, expected)
  assert_eq(draft.to_json(), expected)
  assert_true(
    mutated
    is {
      "note": "modified",
      "parentItem": "EFGH2345",
      "key": "ABCD2345",
      "version": 8,
      ..
    },
  )
  assert_eq(@zotctl.NewItem::note(Html("<p> </p>")).to_json(), {
    "itemType": "note",
    "note": "<p> </p>",
  })
  assert_eq(@zotctl.NewItem::note(Text("X"), parent~).to_json(), {
    "itemType": "note",
    "parentItem": "ABCD2345",
    "note": "<p>X</p>",
  })
}

///|
test "note draft rejects Unicode whitespace and embedded NUL without disclosure" {
  for
    input in [
      "", " ", "\r\t\n", "\u3000", "\u00a0", "\u000b", "\u0085", "\u2028", "SensitiveMarker\u0000",
    ] {
    for body in [@zotctl.Text(input), @zotctl.Html(input)] {
      try @zotctl.NewItem::note(body) catch {
        @zotctl.ClientError(f) => {
          assert_true(f.reason is InputError)
          assert_eq(f.operation, "new_note")
          assert_true(
            f.http_status is None &&
            f.item_key is None &&
            f.retry_after_seconds is None,
          )
        }
      } noraise {
        _ => fail("invalid draft accepted")
      }
    }
  }
}
