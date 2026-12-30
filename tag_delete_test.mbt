///|
async test "Tags::delete rejects unsafe names before discovery" {
  with_tag_delete_fixture(
    (_, _, _) => fail("invalid names must not reach the service"),
    (client, requests, _) => {
      let tags = client.personal_library().tags()
      for
        names in [
          [],
          [""],
          ["\u{FEFF}tag"],
          ["tag\u{00A0}"],
          ["x\tY"],
          ["one||two"],
          ["end|", "next"],
          [" leading"],
          ["trailing "],
          Array::make(51, "same"),
        ] {
        let failure = expect_failure(() => ignore(tags.delete(names)))
        assert_true(failure.reason is InputError)
      }
      assert_true(requests.is_empty())
    },
  )
}

///|
async test "Tags::delete rejects group IDs that Zotero could round before any request" {
  with_tag_delete_fixture(
    (_, _, _) => fail("unsafe group reached the service"),
    (client, requests, _) => {
      let group = @zotctl.GroupId::parse("9007199254740993")
      let failure = expect_failure(() => {
        ignore(client.group_library(group).tags().delete(["Shared"]))
      })
      assert_true(failure.reason is InputError)
      assert_true(requests.is_empty())
    },
  )
}

///|
async test "Tags::delete refuses a personal witness outside Zotero's safe ID range" {
  with_tag_delete_fixture(
    (req, conn, id) => {
      let headers : @http.Headers = { "Zotero-Server-ID": id }
      assert_true(req.meth is Get)
      match req.path {
        "/api/users/0/items?includeTrashed=1&format=versions" =>
          keyed_versions(conn, headers, 10, { "ABCD2345": 8 })
        "/api/users/0/items/ABCD2345" => {
          headers["Last-Modified-Version"] = "8"
          conn.send_response(200, "Witness", extra_headers=headers)
          let body =
            #|{"key":"ABCD2345","version":8,"library":{"type":"user","id":9007199254740993},"data":{"itemType":"book"}}
          conn.text.write(body)
        }
        _ => fail("unsafe personal ID reached the directory")
      }
    },
    (client, requests, _) => {
      let failure = expect_failure(() => {
        ignore(client.personal_library().tags().delete(["Shared"]))
      })
      assert_true(failure.reason is InvalidResponse)
      assert_eq(failure.http_status, Some(200))
      assert_eq(requests.last().unwrap().path, "/api/users/0/items/ABCD2345")
    },
  )
}

///|
async test "Tags::delete refuses a catalogue with a next Link despite a matching count" {
  with_tag_delete_fixture(
    (req, conn, id) => {
      assert_true(req.meth is Get)
      assert_eq(req.path, "/api/groups/7/tags")
      conn.send_response(200, "Catalogue", extra_headers={
        "Zotero-Server-ID": id,
        "Last-Modified-Version": "10",
        "Total-Results": "1",
        "Link": "</api/groups/7/tags?start=1>; rel=\"next\"",
      })
      conn.text.write(Json::array([tag_delete_row("Shared")]).stringify())
    },
    (client, requests, _) => {
      let tags = client.group_library(@zotctl.GroupId::parse("7")).tags()
      let failure = expect_failure(() => ignore(tags.delete(["Shared"])))
      assert_true(failure.reason is InvalidResponse)
      assert_eq(requests.length(), 2)
    },
  )
}

///|
async test "Tags::delete refuses an account version table with a next Link despite a matching count" {
  with_tag_delete_fixture(
    (req, conn, id) => {
      assert_true(req.meth is Get)
      assert_eq(req.path, "/api/users/0/items?includeTrashed=1&format=versions")
      keyed_versions(
        conn,
        {
          "Zotero-Server-ID": id,
          "Link": "</prev>; rel=prev, </next>; REL = \"alternate NEXT\"",
        },
        10,
        { "ABCD2345": 8 },
      )
    },
    (client, requests, _) => {
      let failure = expect_failure(() => {
        ignore(client.personal_library().tags().delete(["Shared"]))
      })
      assert_true(failure.reason is InvalidResponse)
      assert_eq(failure.http_status, Some(200))
      assert_eq(requests.length(), 2)
    },
  )
}

///|
async test "Tags::delete accepts non-next Link metadata on both account evidence reads" {
  with_tag_delete_fixture(
    (req, conn, id) => {
      assert_true(req.meth is Get)
      let headers : @http.Headers = {
        "Zotero-Server-ID": id,
        "Link": "</alternate;rel=next?q=next>; rel=\"alternate\"; title=\"example, rel=\\\"next\\\"; ignore\", </next>; rel=prev",
      }
      match req.path {
        "/api/users/0/items?includeTrashed=1&format=versions"
        | "/api/users/47/items?includeTrashed=1&format=versions" =>
          keyed_versions(conn, headers, 10, { "ABCD2345": 8 })
        "/api/users/0/items/ABCD2345" | "/api/users/47/items/ABCD2345" =>
          keyed_record(conn, headers, 47, 8, { "itemType": "book" })
        "/api/users/47/tags" => {
          headers["Last-Modified-Version"] = "10"
          headers["Total-Results"] = "1"
          conn.send_response(200, "Catalogue", extra_headers=headers)
          conn.text.write(Json::array([tag_delete_row("Shared")]).stringify())
        }
        _ => fail("must not follow these links")
      }
    },
    (client, _, _) => {
      let plan = client.personal_library().tags().delete(["Shared"])
      assert_eq(plan.personal_user_id, Some(47L))
      assert_eq(plan.entries[0].name, "Shared")
    },
  )
}

///|
async fn with_tag_delete_fixture(
  respond : async (@http.RequestHeader, @http.ServerConnection, String) -> Unit,
  run : async (@zotctl.Client, Array[@http.RequestHeader], String) -> Unit,
) -> Unit {
  let server = listen_loopback_http()
  let authority = server.local_addr().to_string()
  let fixture_id = "tag-delete-\{authority}"
  let requests = []
  @async.with_task_group(tasks => {
    tasks.spawn_bg(no_wait=true, () => {
      server.run_forever((req, conn) => {
        requests.push(req)
        if req.path == "/api/" {
          conn.send_response(200, "OK", extra_headers={
            "X-Zotero-Version": "10.0.11",
            "Zotero-API-Version": "3",
            "Zotero-Schema-Version": "44",
            "Zotero-Server-ID": fixture_id,
          })
        } else {
          respond(req, conn, fixture_id)
        }
      })
    })
    run(
      @zotctl.Client::new(base_url="http://\{authority}/api/"),
      requests,
      fixture_id,
    )
  })
}

///|
async test "Tags::delete previews fifty original group inputs and preserves service statistics by type" {
  with_tag_delete_fixture(
    (req, conn, id) => {
      assert_true(req.meth is Get)
      assert_eq(req.path, "/api/groups/7/tags")
      send_delete_page(conn, id, [
        { "tag": "Only trash", "meta": { "type": 1, "numItems": 2 } },
        { "tag": "Only trash", "meta": { "type": 0, "numItems": 9 } },
      ])
    },
    (client, _, id) => {
      let plan = client
        .group_library(@zotctl.GroupId::parse("7"))
        .tags()
        .delete(Array::make(50, "Only trash"))
      assert_true(plan.library is Group(_))
      assert_eq(plan.server_id.0, id)
      assert_eq(plan.library_version.0, 10L)
      assert_eq(plan.entries.length(), 50)
      assert_eq(plan.entries[0].duplicate_of, None)
      assert_eq(plan.entries[49].duplicate_of, Some(0))
      assert_eq(
        plan.entries[0].statistics
        .iter()
        .map(row => (row.tag_type, row.num_items))
        .to_array(),
        [(0L, 9L), (1L, 2L)],
      )
    },
  )
}

///|
async test "Tags::delete rejects entire mixed and absent batches at the first missing original index" {
  with_tag_delete_fixture(
    (req, conn, id) => {
      assert_true(req.meth is Get)
      assert_eq(req.path, "/api/groups/7/tags")
      send_delete_page(conn, id, [
        { "tag": "Known", "meta": { "type": 0, "numItems": 1 } },
      ])
    },
    (client, requests, _) => {
      let tags = client.group_library(@zotctl.GroupId::parse("7")).tags()
      for
        (names, position) in [
          (["Known", "Known", "known", "Missing"], 2),
          (["Missing", "Gone"], 0),
        ] {
        let failure = expect_failure(() => ignore(tags.delete(names)))
        assert_true(failure.reason is NotFound)
        assert_eq(failure.operation, "tags.delete")
        assert_eq(failure.input_index, Some(position))
      }
      let invalid = expect_failure(() => ignore(tags.delete([])))
      assert_eq(invalid.input_index, None)
      assert_eq(requests.length(), 3)
    },
  )
}

///|
async test "Tags::delete does not substitute an NFC-equivalent spelling from the catalogue" {
  with_tag_delete_fixture(
    (req, conn, id) => {
      assert_true(req.meth is Get)
      assert_eq(req.path, "/api/groups/7/tags")
      send_delete_page(conn, id, [tag_delete_row("Café")])
    },
    (client, _, _) => {
      let tags = client.group_library(@zotctl.GroupId::parse("7")).tags()
      let failure = expect_failure(() => ignore(tags.delete(["Cafe\u0301"])))
      assert_true(failure.reason is NotFound)
      assert_eq(failure.input_index, Some(0))
      let preview = tags.delete(["Café"])
      assert_eq(preview.entries[0].name, "Café")
    },
  )
}

///|
async test "Tags::delete refuses incomplete, conflicting or wrong-library directory evidence" {
  for
    (rows, total, wrong_library) in [
      ([tag_delete_row("Research")], 2, false),
      (
        [tag_delete_row("Research"), tag_delete_row("Research", count=2)],
        2,
        false,
      ),
      (
        [
          (
            {
              "tag": "Research",
              "meta": { "type": 0, "numItems": 1 },
              "library": { "type": "group", "id": 8 },
            } : Json),
        ],
        1,
        true,
      ),
    ] {
    with_tag_delete_fixture(
      (req, conn, id) => {
        assert_true(req.meth is Get)
        assert_eq(req.path, "/api/groups/7/tags")
        send_delete_page(conn, id, rows, total~)
      },
      (client, _, _) => {
        let tags = client.group_library(@zotctl.GroupId::parse("7")).tags()
        let failure = expect_failure(() => ignore(tags.delete(["Research"])))
        assert_true(
          if wrong_library {
            failure.reason is LibraryMismatch
          } else {
            failure.reason is InvalidResponse
          },
        )
        assert_eq(failure.input_index, None)
      },
    )
  }
}

///|
async test "Tags::delete never constructs an executable preview from a zero-version populated group directory" {
  with_tag_delete_fixture(
    (req, conn, id) => {
      assert_true(req.meth is Get)
      assert_eq(req.path, "/api/groups/7/tags")
      send_delete_page(conn, id, [tag_delete_row("Research")], version="0")
    },
    (client, _, _) => {
      let tags = client.group_library(@zotctl.GroupId::parse("7")).tags()
      let failure = expect_failure(() => ignore(tags.delete(["Research"])))
      assert_true(failure.reason is InvalidResponse)
      assert_eq(failure.input_index, None)
    },
  )
}

///|
async test "Tags::delete snapshots names before asynchronous reads" {
  let input = ["Original", "Original"]
  with_tag_delete_fixture(
    (req, conn, id) => {
      assert_eq(req.path, "/api/groups/7/tags")
      input[0] = "Changed"
      input.push("Changed")
      send_delete_page(conn, id, [
        { "tag": "Original", "meta": { "type": 0, "numItems": 3 } },
        { "tag": "Changed", "meta": { "type": 0, "numItems": 7 } },
      ])
    },
    (client, _, _) => {
      let plan = client
        .group_library(@zotctl.GroupId::parse("7"))
        .tags()
        .delete(input)
      assert_eq(plan.entries.iter().map(row => row.name).to_array(), [
        "Original", "Original",
      ])
      assert_eq(plan.entries[1].duplicate_of, Some(0))
    },
  )
}

///|
async test "Tags::delete anchors the personal account before accepting only its numeric directory" {
  with_tag_delete_fixture(
    (req, conn, id) => {
      let headers : @http.Headers = { "Zotero-Server-ID": id }
      assert_true(req.meth is Get)
      match req.path {
        "/api/users/0/items?includeTrashed=1&format=versions"
        | "/api/users/47/items?includeTrashed=1&format=versions" =>
          keyed_versions(conn, headers, 10, { "ABCD2345": 8 })
        "/api/users/0/items/ABCD2345" | "/api/users/47/items/ABCD2345" =>
          keyed_record(conn, headers, 47, 8, {
            "itemType": "book",
            "deleted": true,
          })
        "/api/users/47/tags" =>
          send_delete_page(conn, id, [
            { "tag": "Account 47", "meta": { "type": 0, "numItems": 1 } },
          ])
        _ => fail("unexpected evidence route: \{req.path}")
      }
    },
    (client, requests, _) => {
      let plan = client.personal_library().tags().delete(["Account 47"])
      assert_eq(plan.personal_user_id, Some(47L))
      assert_eq(plan.library_version.0, 10L)
      assert_eq(plan.entries[0].name, "Account 47")
      assert_eq(requests[2].path, "/api/users/0/items/ABCD2345")
      assert_false(requests.iter().any(req => req.path == "/api/users/0/tags"))
    },
  )
}

///|
async test "Tags::delete detects same-instance same-version account drift without a users-zero catalogue fallback" {
  with_tag_delete_fixture(
    (req, conn, id) => {
      assert_true(req.meth is Get)
      let headers : @http.Headers = { "Zotero-Server-ID": id }
      match req.path {
        "/api/users/0/items?includeTrashed=1&format=versions" =>
          keyed_versions(conn, headers, 10, { "ABCD2345": 8 })
        "/api/users/0/items/ABCD2345" =>
          keyed_record(conn, headers, 47, 8, { "itemType": "book" })
        "/api/users/47/tags" => {
          conn.send_response(400, "Different account", extra_headers=headers)
          conn.text.write("Private account sentinel")
        }
        _ => fail("fell back after account changed: \{req.path}")
      }
    },
    (client, requests, _) => {
      let failure = expect_failure(() => {
        ignore(client.personal_library().tags().delete(["Shared"]))
      })
      assert_true(failure.reason is LibraryMismatch)
      assert_eq(failure.http_status, Some(400))
      assert_eq(requests.last().unwrap().path, "/api/users/47/tags")
    },
  )
}

///|
async test "Tags::delete distinguishes a zero-version empty personal library from anonymous preview-only" {
  for empty in [true, false] {
    with_tag_delete_fixture(
      (req, conn, id) => {
        assert_true(req.meth is Get)
        let headers : @http.Headers = { "Zotero-Server-ID": id }
        match req.path {
          "/api/users/0/items?includeTrashed=1&format=versions" =>
            if empty {
              keyed_versions(conn, headers, 0, Map([]))
            } else {
              keyed_versions(conn, headers, 10, { "ABCD2345": 8 })
            }
          "/api/users/0/items/ABCD2345" if !empty =>
            keyed_record(conn, headers, 0, 8, { "itemType": "book" })
          "/api/users/0/tags" =>
            if empty {
              send_delete_page(conn, id, [], version="0")
            } else {
              send_delete_page(conn, id, [tag_delete_row("Local")])
            }
          _ => fail("unexpected request: \{req.path}")
        }
      },
      (client, requests, _) => {
        let tags = client.personal_library().tags()
        if empty {
          let failure = expect_failure(() => ignore(tags.delete(["Local"])))
          assert_true(failure.reason is NotFound)
          assert_eq(failure.input_index, Some(0))
        } else {
          let plan = tags.delete(["Local"])
          assert_eq(plan.personal_user_id, Some(0L))
          let count = requests.length()
          let failure = expect_failure(() => {
            ignore(
              plan
              .operation()
              .submit(authorize=() => fail("anonymous authorization")),
            )
          })
          assert_true(failure.reason is LibraryMismatch)
          assert_eq(requests.length(), count)
        }
      },
    )
  }
}

///|
async test "TagDeleteOperation sends one conditional empty DELETE with the exact once-encoded literal names" {
  let stored = Ref(true)
  let auth_calls = Ref(0)
  let names = ["-", "a|b", "C++ space", "中文", "%2B", "-"]
  with_tag_delete_fixture(
    (req, conn, id) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/tags") => {
          let rows = if stored.val {
            ["-", "a|b", "C++ space", "中文", "%2B", "Keep"]
          } else {
            ["Keep"]
          }
          send_delete_page(
            conn,
            id,
            rows.map(name => {
              ({ "tag": name, "meta": { "type": 0, "numItems": 1 } } : Json)
            }),
            version=if stored.val { "10" } else { "11" },
          )
        }
        (Post, "/api/local/authorize") => send_delete_grant(conn, id)
        (
          Delete,
          "/api/groups/7/tags?tag=-%7C%7Ca%7Cb%7C%7CC%2B%2B%20space%7C%7C%E4%B8%AD%E6%96%87%7C%7C%252B",
        ) => {
          assert_true(stored.val)
          assert_eq(
            req.headers.get("Zotero-API-Key"),
            Some("FixtureCollectionGrant123"),
          )
          assert_eq(req.headers.get("Zotero-Server-ID"), Some(id))
          assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
          assert_eq(req.headers.get("If-Unmodified-Since-Version"), Some("10"))
          assert_eq(req.headers.get("Zotero-Write-Token"), None)
          assert_eq(conn.read_all(), b"")
          stored.val = false
          conn.send_response(204, "No Content", extra_headers={
            "Zotero-Server-ID": id,
            "Last-Modified-Version": "11",
          })
        }
        _ => fail("unexpected deletion request: \{req.path}")
      }
    },
    (client, requests, _) => {
      let tags = client.group_library(@zotctl.GroupId::parse("7")).tags()
      let operation = tags.delete(names).operation()
      assert_true(operation.report() is None)
      let authorize = async fn() {
        auth_calls.val += 1
        client.authorize("Synthetic")
      }
      let result = operation.submit(authorize~)
      assert_true(result.outcome is TagDeleteCompleted)
      assert_eq(result.before_library_version.0, 10L)
      assert_eq(result.library_version.map(version => version.0), Some(11L))
      assert_eq(result.unknown_entries.length(), 0)
      assert_true(operation.report().unwrap().outcome is TagDeleteCompleted)
      let failure = expect_failure(() => ignore(operation.submit(authorize~)))
      assert_true(failure.reason is InputError)
      assert_eq(auth_calls.val, 1)
      let readback = tags.list(all=true)
      assert_eq(readback.entries.map(row => row.tag), ["Keep"])
      assert_eq(requests.iter().filter(req => req.meth is Delete).count(), 1)
    },
  )
}
