///|
test "prepare a child note offline" {
  let parent = @sdk.ItemKey::parse("ABCD2345")
  let draft = @sdk.NewItem::note(Text("A & B"), parent~)
  assert_eq(draft.to_json(), {
    "itemType": "note",
    "parentItem": "ABCD2345",
    "note": "<p>A &amp; B</p>",
  })
  try @sdk.NewItem::note(Text(" ")) catch {
    @sdk.ClientError(f) => assert_true(f.reason is InputError)
  } noraise {
    _ => fail("expected an input error")
  }
}
