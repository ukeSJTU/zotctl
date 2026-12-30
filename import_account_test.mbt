///|
async test "Items::scan_import fixes later personal pages to the observed user and rejects a same-instance account switch" {
  check_import_account_switch(drift=false)
}

///|
async test "A drifting page cannot hide a contradictory personal account" {
  check_import_account_switch(drift=true)
}

///|
async fn check_import_account_switch(drift~ : Bool) -> Unit {
  let paths = []
  with_import_read_fixture(
    (req, conn) => {
      paths.push(req.path)
      let headers : @http.Headers = {
        "Total-Results": "2",
        "Last-Modified-Version": "5",
        "Zotero-Server-ID": "groups-fixture",
      }
      let doc : Json = if req.path ==
        "/api/users/0/items?includeTrashed=1&format=versions" {
        { "AAAA2345": 1, "BBBB2345": 1 }
      } else if req.path.has_prefix("/api/users/0/items?start=0&") {
        headers["Link"] = "</api/users/0/items?start=1&limit=100&includeTrashed=1>; rel=next"
        [scan_row("AAAA2345", { "itemType": "book" }, user_id=17L)]
      } else {
        assert_true(req.path.has_prefix("/api/users/17/items?start=1&"))
        if drift {
          headers["Last-Modified-Version"] = "6"
        }
        [scan_row("BBBB2345", { "itemType": "book" }, user_id=18L)]
      }
      conn.send_response(200, "Synthetic", extra_headers=headers)
      conn.text.write(doc.stringify())
    },
    (client, _) => {
      let error = expect_failure(() => {
        ignore(client.personal_library().items().scan_import())
      })
      assert_true(error.reason is LibraryMismatch)
      assert_eq(paths.length(), 3)
    },
  )
}

///|
async test "Import collection pagination rejects an unsafe learned account before routing" {
  let paths : Array[String] = []
  with_import_read_fixture(
    (req, conn) => {
      paths.push(req.path)
      let collection = req.path.contains("/collections?")
      conn.send_response(200, "Synthetic", extra_headers={
        "Zotero-Server-ID": "groups-fixture",
        "Last-Modified-Version": "5",
        "Total-Results": if collection {
          "2"
        } else {
          "0"
        },
      })
      if collection {
        conn.write(
          b"[{\"key\":\"AAAA2345\",\"version\":1,\"library\":{\"type\":\"user\",\"id\":9007199254740992},\"data\":{\"name\":\"First\",\"parentCollection\":false}}]",
        )
      } else if req.path.has_suffix("&format=versions") {
        conn.write(b"{}")
      } else {
        conn.write(b"[]")
      }
    },
    (client, _) => {
      let snapshot = client.personal_library().items().scan_import()
      let error = expect_failure(() => ignore(snapshot.bind_collections()))
      assert_true(error.reason is InvalidResponse)
      assert_eq(
        paths.iter().filter(path => path.contains("/collections?")).count(),
        1,
      )
      assert_false(
        paths.iter().any(path => path.contains("/9007199254740992/")),
      )
    },
  )
}
