///|
async fn with_group_content(
  check : async (@zotctl.Client, @zotctl.Library, Array[@http.RequestHeader]) -> Unit,
) -> Unit {
  with_groups(
    (_, conn) => conn.send_response(404, "unexpected personal route"),
    (client, requests) => {
      let library = client.group_library(@zotctl.GroupId::parse("7"))
      check(client, library, requests)
    },
  )
}

///|
async test "group Notes::preview_update rejects blank and NUL bodies before and after binding" {
  with_group_content((client, group, requests) => {
    let notes = group.notes()
    let key = @zotctl.ItemKey::parse("ABCD2345")
    for bound in [false, true] {
      if bound {
        ignore(client.server_info())
        assert_eq(requests.map(req => req.path), ["/api/"])
        requests.clear()
      }
      for text in [" \t\r\n\u3000\u00a0", "DraftMarker\u0000tail"] {
        for body in [@zotctl.NoteBody::Text(text), @zotctl.NoteBody::Html(text)] {
          let failure = expect_failure(() => {
            ignore(notes.preview_update(key, body))
          })
          check_note_failure(
            failure,
            reason => reason is InputError,
            status=None,
            key=None,
          )
          assert_true(requests.is_empty())
        }
      }
    }
  })
}

///|
async test "Z018 group Items::get_many handles empty and invalid input without requests" {
  with_group_content((client, group, requests) => {
    let items = group.items()
    for bound in [false, true] {
      if bound {
        ignore(client.server_info())
      }
      let f = expect_failure(() => ignore(items.get_many([])))
      assert_list_failure(
        f,
        reason => reason is InputError,
        "items.get_many",
        None,
      )
      let report = items.get_many(["abcd2345", " ABCD2345", "bad", "BAD", "bad"])
      assert_eq(report.entries.map(entry => entry.index), [0, 1, 2, 3])
      assert_eq(report.entries.map(entry => entry.key), [
        "abcd2345", " ABCD2345", "bad", "BAD",
      ])
      assert_true(
        report.entries.map(entry => entry.result)
        is [InvalidKey, InvalidKey, InvalidKey, InvalidKey],
      )
      assert_true(
        report.server_id is None &&
        report.version is None &&
        report.warnings.is_empty(),
      )
      assert_eq(
        requests.map(req => req.path),
        if bound {
          ["/api/"]
        } else {
          []
        },
      )
    }
  })
}

///|
async fn with_cached_personal_item(
  check : async (@zotctl.Items, @zotctl.Item, Array[@http.RequestHeader]) -> Unit,
) -> Unit {
  with_groups(
    (req, conn) => {
      let body =
        #|{"key":"ABCD2345","version":2,"library":{"type":"user","id":0},"data":{"key":"ABCD2345","version":2,"itemType":"note","note":"example"}}
      let headers : Map[@http.CaseInsensitiveString, String] = {
        "Last-Modified-Version": "2",
        "Zotero-Server-ID": "groups-fixture",
      }
      assert_eq(req.path, "/api/users/0/items/ABCD2345")
      conn.send_response(200, "OK", extra_headers=headers)
      conn.text.write(body)
    },
    (client, requests) => {
      let personal = client.personal_library().items()
      let group = client.group_library(@zotctl.GroupId::parse("7")).items()
      let cached = personal.get(@zotctl.ItemKey::parse("ABCD2345"))
      assert_true(cached.library is Personal)
      assert_eq(cached.server_id.0, "groups-fixture")
      requests.clear()
      check(group, cached, requests)
    },
  )
}

///|
async test "group Items::get_if_modified rejects a valid same-instance personal cache" {
  with_cached_personal_item((items, cached, requests) => {
    let failure = expect_failure(() => {
      ignore(items.get_if_modified(cached.key, cached))
    })
    assert_true(failure.reason is LibraryMismatch)
    assert_eq(failure.operation, "items.get_if_modified")
    assert_true(failure.http_status is None && failure.item_key is None)
    assert_true(requests.is_empty())
  })
}
