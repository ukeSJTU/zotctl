///|
fn bibtex_conversion_path(items_path : String, keys : String) -> String {
  "\{items_path}/top?itemKey=\{keys}&format=bibtex"
}

///|
fn group_export_record(key : String, data : Json) -> String {
  search_record(key, data, version="1")
}

///|
async fn check_export_request(
  req : @http.RequestHeader,
  conn : @http.ServerConnection,
) -> Unit {
  check_item_request(req, None)
  assert_eq(conn.read_all(), b"")
}

///|
async test "Z018 Z024 Items::export_items and export_keys convert in the selected library" {
  let keys = "ABCD2345,EFGH5678"
  let personal = keyed_page_path(PERSONAL_ITEMS, 0, 100, "ABCD2345")
  let first = keyed_page_path(GROUP_A_ITEMS, 0, 100, keys)
  let next = keyed_page_path(GROUP_A_ITEMS, 2, 1, keys)
  let other = keyed_page_path(GROUP_B_ITEMS, 0, 100, "ABCD2345")
  let personal_bib = bibtex_conversion_path(PERSONAL_ITEMS, "ABCD2345")
  let group_bib = bibtex_conversion_path(GROUP_A_ITEMS, keys)
  let other_bib = bibtex_conversion_path(GROUP_B_ITEMS, "ABCD2345")
  let personal_text = "@book{smith2024,title={Personal}}\n"
  let group_text = "@book{smith2024-1,title={Zürich}}\n\n@book{smith2024,title={Alpha}}\n"
  let other_text = "@book{smith2024,title={Group B}}\n"
  let alpha = group_export_record("ABCD2345", {
    "itemType": "book",
    "title": "Alpha",
    "date": "2024",
    "creators": [{ "creatorType": "author", "lastName": "Smith" }],
    "DOI": "10.1/alpha",
  })
  let zurich = group_export_record("EFGH5678", {
    "itemType": "book",
    "title": "Zürich",
    "date": "2024",
    "creators": [{ "creatorType": "author", "lastName": "Smith" }],
  })
  let child = group_export_record("NATE2345", {
    "itemType": "note",
    "parentItem": "ABCD2345",
    "note": "Do not export",
  })
  with_groups(
    (req, conn) => {
      check_export_request(req, conn)
      match req.path {
        path if path == personal =>
          group_list_page(
            conn,
            body="[\{item_detail_body("user", "0", "1", "Personal")}]",
            total="1",
          )
        path if path == first =>
          group_list_page(
            conn,
            body="[\{zurich},\{child}]",
            total="3",
            version="10",
          )
        path if path == next =>
          group_list_page(conn, body="[\{alpha}]", total="3", version="11")
        path if path == other =>
          group_list_page(
            conn,
            body="[\{group_page_book("ABCD2345", "Group B", id="7")}]",
            total="1",
          )
        path if path == personal_bib => bib(conn, personal_text)
        path if path == group_bib => bib(conn, group_text)
        path if path == other_bib => bib(conn, other_text)
        _ => fail("unexpected export request")
      }
    },
    (client, requests) => {
      let a = @zotctl.ItemKey::parse("ABCD2345")
      let b = @zotctl.ItemKey::parse("EFGH5678")
      let personal_items = client.personal_library().items()
      assert_eq(personal_items.export_keys(["ABCD2345"], BibTeX), personal_text)
      assert_eq(
        @utf8.encode(group_a_items(client).export_items([a, b, a], BibTeX)),
        @utf8.encode(group_text),
      )
      assert_eq(
        group_b_items(client).export_keys(["ABCD2345", "ABCD2345"], BibTeX),
        other_text,
      )
      assert_eq(personal_items.export_items([a], BibTeX), personal_text)
      assert_eq(requests.map(req => req.path), [
        "/api/", personal, personal_bib, first, next, group_bib, other, other_bib,
        personal, personal_bib,
      ])
    },
  )
}

///|
async test "Z024 Items::export_keys retries the entire 51-key conversion without preflight replay" {
  let (keys, _, first, second) = group_many_batch_paths()
  let conversion = bibtex_conversion_path(GROUP_A_ITEMS, keys.join(","))
  let output = keys.map(key => "@book{\{key},title={Fixture}}\n").join("")
  let mut attempts = 0
  with_groups(
    (req, conn) => {
      check_export_request(req, conn)
      match req.path {
        path if path == first => {
          let books = keys[:50]
            .to_owned()
            .map(key => group_page_book(key, "Fixture"))
          group_list_page(conn, body="[\{books.join(",")}]", total="50")
        }
        path if path == second => {
          let book = group_page_book(keys[50], "Fixture")
          group_list_page(conn, body="[\{book}]", total="1")
        }
        path if path == conversion => {
          attempts += 1
          if attempts == 1 {
            conn.send_response(503, "Retry", extra_headers={
              "Zotero-Server-ID": "groups-fixture",
              "Retry-After": "0",
            })
          } else {
            bib(conn, output)
          }
        }
        _ => fail("unexpected export request")
      }
    },
    (client, requests) => {
      assert_eq(group_a_items(client).export_keys(keys, BibTeX), output)
      assert_eq(requests.map(req => req.path), [
        "/api/", first, second, conversion, conversion,
      ])
    },
  )
}

///|
async fn expect_group_export_input(
  operation : async () -> String,
) -> Array[@zotctl.ExportIssue] {
  try operation() catch {
    @zotctl.ExportInputError(name, issues) => {
      assert_eq(name, "items.export_items")
      issues
    }
    e => raise e
  } noraise {
    _ => fail("unexpected export success")
  }
}

///|
async test "Items::export_items and export_keys reject empty or all-invalid group selections offline" {
  with_groups((_, _) => fail("unexpected group request"), (client, requests) => {
    let items = group_a_items(client)
    assert_true(
      expect_group_export_input(() => items.export_items([], BibTeX)).is_empty(),
    )
    assert_true(
      expect_group_export_input(() => items.export_keys([], BibTeX)).is_empty(),
    )
    let issues = expect_group_export_input(() => {
      items.export_keys(["bad", "bad", "abcd2345", " bad"], BibTeX)
    })
    assert_eq(issues.map(issue => issue.index), [0, 2, 3])
    assert_eq(issues.map(issue => issue.key), ["bad", "abcd2345", " bad"])
    assert_true(
      issues.map(issue => issue.reason) is [InvalidKey, InvalidKey, InvalidKey],
    )
    assert_true(requests.is_empty())
  })
}

///|
async test "Z018 group export reports each invalid selection at its first input index" {
  let mixed_path = keyed_page_path(
    GROUP_A_ITEMS,
    0,
    100,
    "ABCD2345,ZZZZ2222,FILE2222,NATE2222,ANNT2222,UNKN2222,CHLD2222",
  )
  let typed_path = keyed_page_path(GROUP_A_ITEMS, 0, 100, "ZZZZ2222,FILE2222")
  let attachment = group_export_record("FILE2222", { "itemType": "attachment" })
  with_groups(
    (req, conn) => {
      check_export_request(req, conn)
      if req.path == mixed_path {
        let records = [
          group_page_book("ABCD2345", "Selected"),
          attachment,
          group_export_record("NATE2222", { "itemType": "note" }),
          group_export_record("ANNT2222", { "itemType": "annotation" }),
          group_export_record("UNKN2222", { "itemType": "future" }),
          group_export_record("CHLD2222", {
            "itemType": "book",
            "title": "Child",
            "parentItem": "ABCD2345",
          }),
        ]
        group_list_page(conn, body="[\{records.join(",")}]", total="6")
      } else {
        assert_eq(req.path, typed_path)
        group_list_page(conn, body="[\{attachment}]", total="1")
      }
    },
    (client, requests) => {
      let items = group_a_items(client)
      let mixed = expect_group_export_input(() => {
        items.export_keys(
          [
            "ABCD2345", "bad", "ZZZZ2222", "FILE2222", "ABCD2345", "NATE2222", "ANNT2222",
            "UNKN2222", "CHLD2222", "bad", "ZZZZ2222",
          ],
          BibTeX,
        )
      })
      assert_eq(mixed.map(issue => issue.index), [1, 2, 3, 5, 6, 7, 8])
      assert_eq(mixed.map(issue => issue.key), [
        "bad", "ZZZZ2222", "FILE2222", "NATE2222", "ANNT2222", "UNKN2222", "CHLD2222",
      ])
      assert_true(
        mixed.map(issue => issue.reason)
        is [
          InvalidKey,
          Missing,
          NotBibliography,
          NotBibliography,
          NotBibliography,
          NotBibliography,
          NotBibliography,
        ],
      )
      let keys = ["ZZZZ2222", "FILE2222"].map(@zotctl.ItemKey::parse)
      let typed = expect_group_export_input(() => {
        items.export_items(keys, BibTeX)
      })
      assert_eq(typed.map(issue => issue.index), [0, 1])
      assert_eq(typed.map(issue => issue.key), ["ZZZZ2222", "FILE2222"])
      assert_true(
        typed.map(issue => issue.reason) is [Missing, NotBibliography],
      )
      assert_eq(requests.map(req => req.path), ["/api/", mixed_path, typed_path])
    },
  )
}

///|
fn assert_group_export_failure(
  f : @zotctl.Failure,
  matches : (@zotctl.Reason) -> Bool,
  status : Int32,
  key~ : String = "ABCD2345",
) -> Unit raise {
  assert_list_failure(f, matches, "items.export_items", Some(status))
  let detail = "\{Repr(f)}"
  for
    marker in [
      key, "bad-input", "body-marker", "status-marker", "fixture-private-text",
    ] {
    assert_false(detail.contains(marker))
  }
}

///|
async test "Z018 group export preflight failures take priority over malformed input" {
  let (keys, _, first, second) = group_many_batch_paths()
  let attached = group_export_record("EXTR2345", {
    "itemType": "note",
    "parentItem": keys[50],
  })
  let wrong_library = attached.replace(
    old="9007199254740993",
    new="9007199254740992",
  )
  for (status, foreign) in [(404, false), (200, false), (200, true)] {
    with_groups(
      (req, conn) => {
        check_export_request(req, conn)
        if req.path == first {
          let book = group_page_book(keys[0], "Found before error")
          group_list_page(conn, body="[\{book}]", total="1")
        } else {
          assert_eq(req.path, second)
          if foreign {
            conn.send_response(200, "status-marker", extra_headers={
              "Zotero-Server-ID": "foreign",
            })
            conn.text.write("body-marker")
          } else if status == 404 {
            conn.send_response(404, "status-marker")
            conn.text.write("body-marker")
          } else {
            group_list_page(conn, body="[\{wrong_library}]", total="1")
          }
        }
      },
      (client, requests) => {
        let f = expect_failure(() => {
          ignore(
            group_a_items(client).export_keys(["bad-input"] + keys, BibTeX),
          )
        })
        assert_group_export_failure(
          f,
          reason => {
            if foreign {
              reason is InstanceChanged
            } else if status == 404 {
              reason is HttpError
            } else {
              reason is InvalidResponse
            }
          },
          status,
          key=keys[50],
        )
        assert_false("\{Repr(f)}".contains(keys[0]))
        assert_eq(requests.map(req => req.path), ["/api/", first, second])
      },
    )
  }
}

///|
async test "Items::export_keys relabels a failed group discovery without requesting items" {
  with_groups(
    (_, _) => fail("unexpected request after discovery failure"),
    (client, requests) => {
      let f = expect_failure(() => {
        ignore(group_a_items(client).export_keys(["ABCD2345"], BibTeX))
      })
      assert_group_export_failure(f, reason => reason is ApiDisabled, 403)
      assert_eq(requests.map(req => req.path), ["/api/"])
    },
    root=403,
  )
}

///|
async fn with_group_conversion(
  convert : async (@http.ServerConnection) -> Unit,
  run : async (@zotctl.Items) -> Unit,
  read_after~ : Bool = false,
  keys~ : Array[String] = ["ABCD2345"],
) -> Unit {
  let filter = keys.join(",")
  let preflight = keyed_page_path(GROUP_A_ITEMS, 0, 100, filter)
  let conversion = bibtex_conversion_path(GROUP_A_ITEMS, filter)
  with_groups(
    (req, conn) => {
      check_export_request(req, conn)
      if req.path == preflight {
        let books = keys.map(key => group_page_book(key, "Fixture"))
        group_list_page(
          conn,
          body="[\{books.join(",")}]",
          total=keys.length().to_string(),
        )
      } else {
        assert_eq(req.path, conversion)
        convert(conn)
      }
    },
    (client, requests) => {
      let items = group_a_items(client)
      let expected = ["/api/", preflight, conversion]
      @async.with_timeout(3000, () => {
        run(items)
        assert_eq(requests.map(req => req.path), expected)
        if read_after {
          let report = items.get_many(keys)
          assert_true(report.server_id is Some(id) && id.0 == "groups-fixture")
          assert_true(report.entries is [{ result: Found(_), .. }])
          expected.push(preflight)
          assert_eq(requests.map(req => req.path), expected)
        }
      })
    },
  )
}

///|
async test "Z024 group conversion classifies HTTP errors and does not follow redirects" {
  for status in [404, 304, 412, 302] {
    with_group_conversion(
      conn => {
        conn.send_response(status, "status-marker", extra_headers={
          "Location": "/api/users/0/items/top?format=bibtex",
        })
        if status != 304 {
          conn.text.write("body-marker")
        }
      },
      items => {
        let f = expect_failure(() => {
          ignore(items.export_keys(["ABCD2345"], BibTeX))
        })
        assert_group_export_failure(
          f,
          reason => {
            match status {
              304 => reason is InvalidResponse
              412 => reason is InstanceChanged
              _ => reason is HttpError
            }
          },
          status,
        )
      },
    )
  }
}

///|
async test "Z024 explicit foreign conversion responses take priority and keep the original binding readable" {
  for (status, stalled) in [(200, false), (200, true), (503, false)] {
    with_group_conversion(
      conn => {
        let headers : Map[@http.CaseInsensitiveString, String] = {
          "Content-Type": "application/json",
          "Zotero-Server-ID": "foreign",
          "Retry-After": "3600",
        }
        if stalled {
          headers["Content-Length"] = "500"
        }
        conn.send_response(status, "status-marker", extra_headers=headers)
        if stalled {
          conn.flush_partial_data()
          @async.sleep(6000)
        } else {
          conn.text.write("body-marker")
        }
      },
      items => {
        let f = expect_failure(() => {
          ignore(items.export_keys(["ABCD2345"], BibTeX))
        })
        assert_group_export_failure(
          f,
          reason => reason is InstanceChanged,
          status,
        )
        assert_true(f.retry_after_seconds is None)
      },
      read_after=true,
    )
  }
}

///|
async test "Z024 group conversion rejects bad media, encoding, syntax, count, and case-only collisions" {
  let keys = ["ABCD2345", "EFGH5678"]
  let book = "@book{smith2024,title={body-marker}}\n"
  let second = "@book{smith2024-1,title={Another}}\n"
  let valid = book + second
  let cases : Array[(String, Bytes, (@zotctl.ExportValidationReason) -> Bool)] = [
    ("application/json", @utf8.encode(valid), reason => reason is MediaType),
    ("text/plain", b"\xffbody-marker", reason => reason is Encoding),
    (
      "text/plain",
      @utf8.encode(book + "@book{truncated,title={Partial}"),
      reason => reason is Syntax,
    ),
    ("text/plain", @utf8.encode(book), reason => reason is CountMismatch),
    (
      "text/plain",
      @utf8.encode(book + "@article{Smith2024,title={Another}}\n"),
      reason => reason is DuplicateKey,
    ),
  ]
  for (media, body, matches) in cases {
    with_group_conversion(
      conn => {
        conn.send_response(200, "status-marker", extra_headers={
          "Content-Type": media,
        })
        conn.write(body)
      },
      items => {
        try items.export_keys(keys, BibTeX) catch {
          e => {
            guard e is @zotctl.ExportValidationError(operation, status, reason) else {
              raise e
            }
            assert_eq(operation, "items.export_items")
            assert_eq(status, 200)
            assert_true(matches(reason))
            let diagnostic = "\{Repr(e)}"
            for
              marker in ["body-marker", "status-marker", "ABCD2345", "EFGH5678"] {
              assert_false(diagnostic.contains(marker))
            }
          }
        } noraise {
          _ => fail("invalid native text returned")
        }
      },
      keys~,
    )
  }
}
