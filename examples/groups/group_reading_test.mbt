///|
async test "independent Native SDK consumer follows typed notes and attachment annotations" {
  let collection = "/api/groups/7/items"
  let query = "?start=0&limit=100&sort=dateModified&direction=desc&itemType="
  let note =
    #|{"key":"NATE2345","version":7,"library":{"type":"group","id":7},"data":{"itemType":"note","parentItem":"BAAK2345","note":"<p>Reading notes &amp; ideas</p>"}}
  let attachment =
    #|{"key":"FILE2345","version":7,"library":{"type":"group","id":7},"data":{"itemType":"attachment","parentItem":"BAAK2345"}}
  let mark =
    #|{"key":"MARK2345","version":7,"library":{"type":"group","id":7},"data":{"itemType":"annotation","parentItem":"FILE2345","annotationType":"highlight","annotationText":"Example quote","annotationPosition":"{opaque}"}}
  with_group_example(
    "group-reading-example",
    (req, conn) => {
      assert_eq(conn.read_all(), b"")
      for
        header in [
          "Authorization", "Zotero-API-Key", "Zotero-Write-Token", "Cookie",
        ] {
        assert_true(req.headers.get(header) is None)
      }
      let body = match req.path {
        path if path == collection + query + "note" => "[" + note + "]"
        path if path == collection + query + "annotation" => "[" + mark + "]"
        path if path == collection + "/NATE2345" => note
        path if path == collection + "/FILE2345" => attachment
        path if path == collection + "/MARK2345" => mark
        _ => fail("unexpected reading example route")
      }
      conn.send_response(200, "OK", extra_headers={
        "Zotero-Server-ID": "group-reading-example",
        "Last-Modified-Version": "7",
        "Total-Results": "1",
      })
      conn.text.write(body)
    },
    (client, paths) => {
      let library = client.group_library(@sdk.GroupId::parse("7"))
      let notes : @sdk.Notes = library.notes()
      let annotations : @sdk.Annotations = library.annotations()
      guard notes.list(all=true).entries is [note] else {
        fail("expected one note")
      }
      let detail : @sdk.NoteRecord = notes.get(note.item.key)
      assert_true(detail.item.library is Group(id) && id.0 == 7L)
      assert_eq(detail.parent.map(key => key.0), Some("BAAK2345"))
      assert_eq(detail.note, "<p>Reading notes &amp; ideas</p>")
      let attachment = @sdk.ItemKey::parse("FILE2345")
      let page : @sdk.Page[@sdk.AnnotationRecord] = annotations.list(
        attachment,
        annotation_type="highlight",
      )
      guard page.entries is [mark] else { fail("expected one annotation") }
      let mark_detail = annotations.get(mark.item.key)
      assert_eq(mark_detail.item.server_id.0, "group-reading-example")
      assert_eq(mark_detail.parent.0, attachment.0)
      assert_eq(mark_detail.annotation_text, Some("Example quote"))
      assert_eq(mark_detail.annotation_position, Some("{opaque}"))
      assert_eq(mark_detail.annotation_page_label, None)
      assert_eq(paths, [
        "/api/",
        collection + query + "note",
        collection + "/NATE2345",
        collection + "/FILE2345",
        collection + query + "annotation",
        collection + "/MARK2345",
      ])
    },
  )
}
