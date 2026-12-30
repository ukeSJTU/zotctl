///|
async test "Tags::remove_items posts only key, version and complete direct tags in either library" {
  for personal in [true, false] {
    let posts = Ref(0)
    let payload = Ref("")
    let scope = if personal { "/api/users/47" } else { "/api/groups/7" }
    let identity = if personal {
      "\"type\":\"user\",\"id\":47"
    } else {
      "\"type\":\"group\",\"id\":7"
    }
    fn row(version : Int32, tags : String) -> String {
      "{\"key\":\"NATE2345\",\"version\":\{version},\"library\":{\{identity}},\"data\":{\"itemType\":\"note\",\"note\":\"<p>Fixture</p>\",\"tags\":\{tags}}}"
    }
    let after = "[{\"tag\":\"C++\",\"type\":1},{\"tag\":\"topic\",\"type\":0}]"
    let before = "[{\"tag\":\"C++\",\"type\":1},{\"tag\":\"Topic\"},{\"tag\":\"topic\",\"type\":0}]"
    with_tag_write_service(
      (req, conn, headers) => {
        if req.meth is Get &&
          (
            req.path == scope + "/items/NATE2345" ||
            (personal && req.path == "/api/users/0/items/NATE2345")
          ) {
          assert_eq(req.headers.get("Zotero-API-Key"), None)
          let version = if posts.val == 0 { 7 } else { 8 }
          headers["Last-Modified-Version"] = version.to_string()
          tag_test_reply(
            conn,
            headers,
            row(version, if posts.val == 0 { before } else { after }),
          )
        } else if req.meth is Post && req.path == "/api/local/authorize" {
          ignore(conn.read_all())
          tag_test_reply(
            conn, headers, "{\"key\":\"SyntheticGrant\",\"remember\":false}",
          )
        } else if req.meth is Post && req.path == scope + "/items" {
          posts.val += 1
          assert_eq(req.headers.get("Zotero-API-Key"), Some("SyntheticGrant"))
          assert_eq(req.headers.get("Zotero-Write-Token"), None)
          payload.val = tag_test_request_text(conn)
          headers["Last-Modified-Version"] = "8"
          let saved = row(
            8, "[{\"tag\":\"topic\"},{\"tag\":\"C++\",\"type\":1}]",
          )
          tag_test_reply(
            conn,
            headers,
            "{\"successful\":{\"0\":\{saved}},\"success\":{\"0\":\"NATE2345\"},\"unchanged\":{},\"failed\":{}}",
          )
        } else {
          fail("unexpected method or route")
        }
      },
      client => {
        let library = if personal {
          client.personal_library()
        } else {
          client.group_library(@zotctl.GroupId::parse("7"))
        }
        let plan = library.tags().remove_items("Topic", [tag_test_key()])
        let report = plan
          .operation()
          .submit(authorize=() => client.authorize("Synthetic grant")) catch {
            @zotctl.ClientError(f) =>
              fail(
                "submit after \{posts.val} post(s): \{f.operation} \{f.http_status.unwrap_or(0)}",
              )
            e => raise e
          }
        assert_eq(
          payload.val,
          "[{\"tags\":\{after},\"key\":\"NATE2345\",\"version\":7}]",
        )
        assert_true(
          report.entries[0].outcome is Updated(version) && version.0 == 8L,
        )
        let reloaded = library
          .tags()
          .remove_items("Topic", [tag_test_key()])
          .operation()
          .submit()
        assert_true(reloaded.entries[0].outcome is Unchanged)
        assert_eq(posts.val, 1)
      },
    )
  }
}

///|
async test "Tag batching advances a child’s parent proof only from this operation’s confirmed parent receipt" {
  let posts = Ref(0)
  let grants = Ref(0)
  let a = ["2", "3", "4", "5", "6", "7", "8", "9"]
  let fillers = Array::makei(49, i => "FILL23" + a[i / 8] + a[i % 8])
  let tags = "[{\"tag\":\"reading\"}]"
  fn row(key : String, version : Int32, fields : String) -> String {
    "{\"key\":\"\{key}\",\"version\":\{version},\"library\":{\"type\":\"group\",\"id\":7},\"data\":{\{fields}}}"
  }
  fn parent(version : Int32, tags : String) -> String {
    row(
      "PRNT2345",
      version,
      "\"itemType\":\"book\",\"title\":\"Fixture\",\"tags\":\{tags}",
    )
  }
  fn child(version : Int32, tags : String) -> String {
    row(
      "NATE2345",
      version,
      "\"itemType\":\"note\",\"parentItem\":\"PRNT2345\",\"note\":\"Fixture\",\"tags\":\{tags}",
    )
  }
  with_tag_write_service(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/schema") => {
          headers["Zotero-Schema-Version"] = "44"
          tag_test_reply(
            conn, headers, "{\"version\":44,\"itemTypes\":[{\"itemType\":\"book\",\"fields\":[{\"field\":\"title\"}],\"creatorTypes\":[{\"creatorType\":\"author\"}]}]}",
          )
        }
        (Get, "/api/groups/7/items/PRNT2345") => {
          let version = if posts.val == 0 { 7 } else { 8 }
          headers["Last-Modified-Version"] = version.to_string()
          tag_test_reply(
            conn,
            headers,
            parent(version, if version == 7 { "[]" } else { tags }),
          )
        }
        (Get, "/api/groups/7/items/NATE2345") => {
          headers["Last-Modified-Version"] = "7"
          tag_test_reply(conn, headers, child(7, "[]"))
        }
        (Post, "/api/local/authorize") => {
          ignore(conn.read_all())
          grants.val += 1
          tag_test_reply(
            conn, headers, "{\"key\":\"SyntheticGrant\",\"remember\":true}",
          )
        }
        (Post, "/api/groups/7/items") => {
          let n = posts.val
          posts.val += 1
          let first = n == 0
          let expected = if first {
            ["PRNT2345", ..fillers]
          } else {
            ["NATE2345"]
          }
          let expected = expected
            .map(key => "{\"tags\":\{tags},\"key\":\"\{key}\",\"version\":7}")
            .join(",")
          assert_eq(tag_test_request_text(conn), "[\{expected}]")
          let failures = if first {
            Array::makei(49, i => {
              "\"\{i+1}\":{\"key\":\"\{fillers[i]}\",\"code\":404,\"message\":\"private sentinel\"}"
            }).join(",")
          } else {
            ""
          }
          let (key, saved) = if first {
            ("PRNT2345", parent(8, tags))
          } else {
            ("NATE2345", child(9, tags))
          }
          headers["Last-Modified-Version"] = if first { "8" } else { "9" }
          tag_test_reply(
            conn,
            headers,
            "{\"successful\":{\"0\":\{saved}},\"success\":{\"0\":\"\{key}\"},\"unchanged\":{},\"failed\":{\{failures}}}",
          )
        }
        (Get, path) if path.has_prefix("/api/groups/7/items/FILL23") => {
          let key = path[20:].to_owned()
          assert_true(fillers.contains(key))
          headers["Last-Modified-Version"] = "7"
          tag_test_reply(
            conn,
            headers,
            row(
              key, 7, "\"itemType\":\"note\",\"note\":\"Fixture\",\"tags\":[]",
            ),
          )
        }
        _ => fail("unexpected route")
      }
    },
    client => {
      let names = ["PRNT2345", ..fillers, tag_test_key().0]
      let plan = client
        .group_library(@zotctl.GroupId::parse("7"))
        .tags()
        .add_items("reading", names.map(@zotctl.ItemKey::parse))
      assert_true(plan.entries.iter().all(entry => entry.failure is None))
      let report = plan
        .operation()
        .submit(authorize=() => client.authorize("Synthetic grant"))
      assert_true(
        report.entries[0].outcome is Updated(version) && version.0 == 8L,
      )
      assert_true(
        report.entries[50].outcome is Updated(version) && version.0 == 9L,
      )
      assert_eq(posts.val, 2)
      assert_eq(grants.val, 1)
    },
  )
}

///|
async test "Tag update rechecks changed creator roles after the grant before sending tags" {
  let version = Ref(44)
  let posts = Ref(0)
  let schemas = []
  with_tag_write_service(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/schema") => {
          schemas.push(version.val)
          headers["Zotero-Schema-Version"] = version.val.to_string()
          let role = if version.val == 44 { "author" } else { "editor" }
          tag_test_reply(
            conn,
            headers,
            "{\"version\":\{version.val},\"itemTypes\":[{\"itemType\":\"book\",\"fields\":[{\"field\":\"title\"}],\"creatorTypes\":[{\"creatorType\":\"\{role}\"}]}]}",
          )
        }
        (Get, "/api/groups/7/items/NATE2345") => {
          headers["Last-Modified-Version"] = "7"
          tag_test_reply(
            conn, headers, "{\"key\":\"NATE2345\",\"version\":7,\"library\":{\"type\":\"group\",\"id\":7},\"data\":{\"itemType\":\"book\",\"title\":\"Fixture\",\"creators\":[{\"creatorType\":\"author\",\"lastName\":\"Writer\"}],\"tags\":[]}}",
          )
        }
        (Post, "/api/local/authorize") => {
          ignore(conn.read_all())
          tag_test_reply(
            conn, headers, "{\"key\":\"SyntheticGrant\",\"remember\":false}",
          )
        }
        (Post, "/api/groups/7/items") => {
          posts.val += 1
          ignore(conn.read_all())
          tag_test_reply(conn, headers, "{}")
        }
        _ => fail("unexpected route")
      }
    },
    client => {
      let tags = client.group_library(@zotctl.GroupId::parse("7")).tags()
      let op = tags.add_items("reading", [tag_test_key()]).operation()
      let result = Ok(
        op.submit(authorize=() => {
          let grant = client.authorize("Synthetic grant")
          version.val = 45
          grant
        }),
      ) catch {
        e => Err(e)
      }
      assert_eq(posts.val, 0)
      assert_true(
        result is Ok({ entries, .. }) &&
        entries[0].outcome is Rejected({ reason: InputError, .. }),
      )
      assert_eq(schemas, [44, 45])
    },
    schema_version=() => version.val,
  )
}

///|
async test "Tag update refuses a credential that collides with a retained outgoing tag" {
  let posts = Ref(0)
  with_tag_write_service(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/items/NATE2345") => {
          headers["Last-Modified-Version"] = "7"
          tag_test_reply(
            conn, headers, "{\"key\":\"NATE2345\",\"version\":7,\"library\":{\"type\":\"group\",\"id\":7},\"data\":{\"itemType\":\"note\",\"note\":\"Fixture\",\"tags\":[{\"tag\":\"prefix SyntheticGrant suffix\"}]}}",
          )
        }
        (Post, "/api/local/authorize") => {
          ignore(conn.read_all())
          tag_test_reply(
            conn, headers, "{\"key\":\"SyntheticGrant\",\"remember\":false}",
          )
        }
        (Post, "/api/groups/7/items") => {
          posts.val += 1
          ignore(conn.read_all())
          tag_test_reply(conn, headers, "{}")
        }
        _ => fail("unexpected route")
      }
    },
    client => {
      let op = client
        .group_library(@zotctl.GroupId::parse("7"))
        .tags()
        .add_items("reading", [tag_test_key()])
        .operation()
      let result = Ok(
        op.submit(authorize=() => client.authorize("Synthetic grant")),
      ) catch {
        e => Err(e)
      }
      assert_eq(posts.val, 0)
      assert_false(op.report().dispatched)
      assert_true(
        result is Err(@zotctl.ClientError({ reason: InputError, .. })),
      )
    },
  )
}

///|
async test "Tag update rechecks all 51 original automatic-tag skips without promoting a drifted skip" {
  let digits = ["2", "3", "4", "5", "6", "7", "8", "9"]
  let skipped = Array::makei(51, i => "SKIP23" + digits[i / 8] + digits[i % 8])
  let reads : Map[String, Int32] = Map([])
  let granted = Ref(false)
  let posts = Ref(0)
  fn row(key : String, v : Int32, tags : String) -> String {
    "{\"key\":\"\{key}\",\"version\":\{v},\"library\":{\"type\":\"group\",\"id\":7},\"data\":{\"itemType\":\"note\",\"note\":\"Fixture\",\"tags\":\{tags}}}"
  }
  with_tag_write_service(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/items/NATE2345") => {
          headers["Last-Modified-Version"] = "7"
          tag_test_reply(conn, headers, row("NATE2345", 7, "[]"))
        }
        (Get, path) if path.has_prefix("/api/groups/7/items/SKIP23") => {
          let key = path[20:].to_owned()
          assert_true(skipped.contains(key))
          reads[key] = reads.get(key).unwrap_or(0) + 1
          let changed = granted.val && key == skipped[50]
          let version = if changed { 8 } else { 7 }
          headers["Last-Modified-Version"] = version.to_string()
          tag_test_reply(
            conn,
            headers,
            row(
              key,
              version,
              if changed {
                "[]"
              } else {
                "[{\"tag\":\"reading\",\"type\":1}]"
              },
            ),
          )
        }
        (Post, "/api/local/authorize") => {
          ignore(conn.read_all())
          granted.val = true
          tag_test_reply(
            conn, headers, "{\"key\":\"SyntheticGrant\",\"remember\":false}",
          )
        }
        (Post, "/api/groups/7/items") => {
          assert_eq(
            tag_test_request_text(conn),
            "[{\"tags\":[{\"tag\":\"reading\"}],\"key\":\"NATE2345\",\"version\":7}]",
          )
          posts.val += 1
          headers["Last-Modified-Version"] = "9"
          let saved = row("NATE2345", 9, "[{\"tag\":\"reading\"}]")
          tag_test_reply(
            conn,
            headers,
            "{\"success\":{\"0\":\"NATE2345\"},\"successful\":{\"0\":\{saved}},\"failed\":{},\"unchanged\":{}}",
          )
        }
        _ => fail("unexpected route")
      }
    },
    client => {
      let tags = client.group_library(@zotctl.GroupId::parse("7")).tags()
      let only_skips = tags.add_items("reading", [
        @zotctl.ItemKey::parse(skipped[0]),
      ])
      let unchanged = only_skips
        .operation()
        .submit(authorize=() => fail("a skip must not authorize"))
      assert_true(unchanged.entries[0].outcome is Unchanged)
      reads.clear()
      let keys = skipped.map(@zotctl.ItemKey::parse)
      keys.push(tag_test_key())
      let plan = tags.add_items("reading", keys)
      keys.clear()
      guard plan.entries[51].changes
        is { "tags": { "after": Array(exposed), .. }, .. } else {
        fail("missing diff")
      }
      exposed.clear()
      let report = plan
        .operation()
        .submit(authorize=() => {
          assert_true(reads.values().all(count => count == 2))
          client.authorize("Synthetic grant")
        })
      assert_true(reads.values().all(count => count == 3))
      for i in 0..<50 {
        assert_true(report.entries[i].outcome is Unchanged)
      }
      assert_true(report.entries[50].outcome is Conflict(_))
      assert_true(report.entries[51].outcome is Updated(_))
      assert_eq(posts.val, 1)
    },
  )
}

///|
async test "Tag preflight stops when pending and skipped reads span different Schema versions" {
  let version = Ref(44)
  let granted = Ref(false)
  let posts = Ref(0)
  with_tag_write_service(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/schema") => {
          headers["Zotero-Schema-Version"] = version.val.to_string()
          let role = if version.val == 44 { "author" } else { "editor" }
          tag_test_reply(
            conn,
            headers,
            "{\"version\":\{version.val},\"itemTypes\":[{\"itemType\":\"book\",\"fields\":[{\"field\":\"title\"}],\"creatorTypes\":[{\"creatorType\":\"\{role}\"}]}]}",
          )
        }
        (Get, "/api/groups/7/items/NATE2345") => {
          headers["Last-Modified-Version"] = "7"
          tag_test_reply(
            conn, headers, "{\"key\":\"NATE2345\",\"version\":7,\"library\":{\"type\":\"group\",\"id\":7},\"data\":{\"itemType\":\"book\",\"title\":\"Fixture\",\"creators\":[{\"creatorType\":\"author\",\"lastName\":\"Writer\"}],\"tags\":[]}}",
          )
          if granted.val {
            version.val = 45
          }
        }
        (Get, "/api/groups/7/items/NATE2346") => {
          headers["Last-Modified-Version"] = "7"
          tag_test_reply(
            conn, headers, "{\"key\":\"NATE2346\",\"version\":7,\"library\":{\"type\":\"group\",\"id\":7},\"data\":{\"itemType\":\"note\",\"note\":\"Fixture\",\"tags\":[{\"tag\":\"reading\"}]}}",
          )
        }
        (Post, "/api/local/authorize") => {
          ignore(conn.read_all())
          tag_test_reply(
            conn, headers, "{\"key\":\"SyntheticGrant\",\"remember\":false}",
          )
        }
        (Post, "/api/groups/7/items") => {
          posts.val += 1
          ignore(conn.read_all())
          tag_test_reply(conn, headers, "{}")
        }
        _ => fail("unexpected route")
      }
    },
    client => {
      let tags = client.group_library(@zotctl.GroupId::parse("7")).tags()
      let plan = tags.add_items("reading", [
        tag_test_key(),
        @zotctl.ItemKey::parse("NATE2346"),
      ])
      let op = plan.operation()
      let result = Ok(
        op.submit(authorize=() => {
          let grant = client.authorize("Synthetic grant")
          granted.val = true
          grant
        }),
      ) catch {
        e => Err(e)
      }
      assert_eq(posts.val, 0)
      assert_true(
        result is Err(@zotctl.ClientError({ reason: VersionConflict, .. })),
      )
      assert_false(op.report().dispatched)
    },
    schema_version=() => version.val,
  )
}

///|
async test "Tags::add_items confirms a personal write and a fresh read skips without authorization" {
  let reads = []
  let grants = Ref(0)
  let posts = Ref(0)
  let before = "[{\"tag\":\"C++\",\"type\":1}]"
  let after = "[{\"tag\":\"C++\",\"type\":1},{\"tag\":\"组会\"}]"
  fn row(version : Int32, tags : String) -> String {
    "{\"key\":\"NATE2345\",\"version\":\{version},\"library\":{\"type\":\"user\",\"id\":47},\"data\":{\"itemType\":\"note\",\"note\":\"Fixture\",\"tags\":\{tags}}}"
  }
  with_tag_write_service(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/items/NATE2345" | "/api/users/47/items/NATE2345") => {
          assert_eq(req.headers.get("Zotero-API-Key"), None)
          reads.push(req.path)
          let version = if posts.val == 0 { 7 } else { 8 }
          headers["Last-Modified-Version"] = version.to_string()
          tag_test_reply(
            conn,
            headers,
            row(version, if version == 7 { before } else { after }),
          )
        }
        (Post, "/api/local/authorize") => {
          grants.val += 1
          ignore(conn.read_all())
          tag_test_reply(
            conn, headers, "{\"key\":\"SyntheticGrant\",\"remember\":false}",
          )
        }
        (Post, "/api/users/47/items") => {
          posts.val += 1
          assert_eq(req.headers.get("Zotero-API-Key"), Some("SyntheticGrant"))
          assert_eq(
            tag_test_request_text(conn),
            "[{\"tags\":\{after},\"key\":\"NATE2345\",\"version\":7}]",
          )
          headers["Last-Modified-Version"] = "8"
          let saved = row(8, after)
          tag_test_reply(
            conn,
            headers,
            "{\"success\":{\"0\":\"NATE2345\"},\"successful\":{\"0\":\{saved}},\"failed\":{},\"unchanged\":{}}",
          )
        }
        _ => fail("unexpected method or route")
      }
    },
    client => {
      let tags = client.personal_library().tags()
      let report = tags
        .add_items("组会", [tag_test_key()])
        .operation()
        .submit(authorize=() => client.authorize("Synthetic grant"))
      assert_true(report.entries[0].outcome is Updated(v) && v.0 == 8L)
      reads.clear()
      let plan = tags.add_items("组会", [tag_test_key()])
      assert_eq(reads, ["/api/users/0/items/NATE2345"])
      let report = plan
        .operation()
        .submit(authorize=() => {
          fail("an already present tag must not authorize")
        })
      assert_true(report.entries[0].outcome is Unchanged)
      assert_false(report.dispatched)
      assert_eq(reads, [
        "/api/users/0/items/NATE2345", "/api/users/47/items/NATE2345",
      ])
      assert_eq(grants.val, 1)
      assert_eq(posts.val, 1)
    },
  )
}
