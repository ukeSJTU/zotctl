///|
const NATIVE_BIB = "@book{smith2024,\n title = {Alpha}\n}\n\n@book{smith2024-1,\n title = {Beta}\n}\n"

///|
async fn bib(conn : @http.ServerConnection, text : String) -> Unit {
  conn.send_response(200, "OK", extra_headers={
    "Content-Type": "text/plain; charset=UTF-8",
  })
  conn.text.write(text)
}

///|
async test "Z017 Z023 cross-page selection converts the complete ordered set once" {
  with_items(
    (req, conn) => {
      assert_true(
        req.meth is Get &&
        req.headers.get("Authorization") is None &&
        req.headers.get("Zotero-API-Key") is None,
      )
      assert_eq(req.headers.get("Zotero-Server-ID"), Some("fixture-01"))
      assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
      assert_true(req.path.contains("itemKey=ABCD2345,EFGH5678"))
      if req.path.contains("format=bibtex") {
        assert_true(
          req.path.has_prefix("/api/users/0/items/top?") &&
          !req.path.contains("limit="),
        )
        bib(conn, NATIVE_BIB)
      } else if req.path.contains("start=0") {
        page(
          conn,
          [
            volume("EFGH5678", "Smith", "2024"),
            record("NATE2222", { "itemType": "note", "parentItem": "EFGH5678" }),
          ],
          4,
        )
      } else {
        page(
          conn,
          [
            record("FILE2222", {
              "itemType": "attachment",
              "parentItem": "ABCD2345",
            }),
            volume("ABCD2345", "Smith", "2024", doi="10.1/a"),
          ],
          4,
        )
      }
    },
    (items, requests) => {
      let a = @zotctl.ItemKey::parse("ABCD2345")
      let b = @zotctl.ItemKey::parse("EFGH5678")
      assert_eq(items.export_items([a, b, a], BibTeX), NATIVE_BIB)
      assert_eq(requests.length(), 4)
    },
  )
}

///|
async test "Z017 export rejects mixed input before conversion with original indices" {
  with_items(
    (_, conn) => {
      page(
        conn,
        [
          volume("ABCD2345", "Smith", "2024"),
          record("FILE2222", { "itemType": "attachment" }),
          record("NATE2222", { "itemType": "note" }),
          record("ANNT2222", { "itemType": "annotation" }),
          record("UNKN2222", { "itemType": "future" }),
          record("CHLD2222", { "itemType": "book", "parentItem": "ABCD2345" }),
        ],
        6,
      )
    },
    (items, requests) => {
      try
        ignore(
          items.export_keys(
            [
              "ABCD2345", "bad", "ZZZZ2222", "FILE2222", "ABCD2345", "NATE2222",
              "ANNT2222", "UNKN2222", "CHLD2222",
            ],
            BibTeX,
          ),
        )
      catch {
        @zotctl.ExportInputError(operation, errors) => {
          assert_eq(operation, "items.export_items")
          assert_eq(errors.map(e => e.index), [1, 2, 3, 5, 6, 7, 8])
          assert_eq(errors.map(e => e.key), [
            "bad", "ZZZZ2222", "FILE2222", "NATE2222", "ANNT2222", "UNKN2222", "CHLD2222",
          ])
          assert_true(
            errors.map(e => e.reason)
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
        }
        e => raise e
      } noraise {
        _ => fail("unexpected success")
      }
      assert_eq(requests.length(), 2)
    },
  )
}

///|
async test "empty and malformed selections fail locally" {
  with_items((_, conn) => page(conn, [], 0), (items, requests) => {
    for empty in [true, false] {
      try {
        if empty {
          ignore(items.export_items([], BibTeX))
        } else {
          ignore(items.export_keys(["bad"], BibTeX))
        }
      } catch {
        @zotctl.ExportInputError(_, issues) =>
          assert_eq(issues.length(), if empty { 0 } else { 1 })
        e => raise e
      } noraise {
        _ => fail("expected input error")
      }
    }
    assert_true(requests.is_empty())
  })
}

///|
async test "Z023 conversion classifies HTTP errors and trusts instance before data" {
  for
    (status, conflict) in [
      (404, false),
      (304, false),
      (412, false),
      (503, true),
      (200, true),
    ] {
    with_items(
      (req, conn) => {
        if req.path.contains("format=") {
          conn.send_response(status, "Fixture", extra_headers={
            "Zotero-Server-ID": if conflict {
              "foreign"
            } else {
              "fixture-01"
            },
          })
        } else {
          page(conn, [volume("ABCD2345", "Smith", "2024")], 1)
        }
      },
      (items, requests) => {
        let f = expect_failure(() => {
          ignore(items.export_keys(["ABCD2345"], BibTeX))
        })
        assert_eq(f.operation, "items.export_items")
        assert_eq(f.http_status, Some(status))
        match status {
          404 => assert_true(f.reason is HttpError)
          304 => assert_true(f.reason is InvalidResponse)
          _ => assert_true(f.reason is InstanceChanged)
        }
        assert_eq(requests.length(), 3)
      },
    )
  }
}

///|
async test "failed selection reports export operation and never converts" {
  with_items((_, conn) => conn.send_response(404, "Test"), (items, requests) => {
    let f = expect_failure(() => {
      ignore(items.export_keys(["bad", "ABCD2345"], BibTeX))
    })
    assert_eq(f.operation, "items.export_items")
    assert_eq(requests.length(), 2)
  })
}

///|
async fn with_two_books(
  text : String,
  run : async (@zotctl.Items, Array[@http.RequestHeader]) -> Unit,
) -> Unit {
  with_items(
    (req, conn) => {
      if req.path.contains("format=") {
        bib(conn, text)
      } else {
        page(
          conn,
          [
            volume("ABCD2345", "Smith", "2024"),
            volume("EFGH5678", "Smith", "2024"),
          ],
          2,
        )
      }
    },
    run,
  )
}

///|
async test "Z023 reject citation collisions including case-only variants" {
  with_two_books("@book{Smith,title={A}}\n@article{smith,title={B}}", (items, _) => {
    try ignore(items.export_keys(["ABCD2345", "EFGH5678"], BibTeX)) catch {
      @zotctl.ExportValidationError(op, status, reason) => {
        assert_eq(op, "items.export_items")
        assert_eq(status, 200)
        assert_true(reason is DuplicateKey)
      }
      e => raise e
    } noraise {
      _ => fail("expected validation")
    }
  })
}

///|
async test "Z023 reject malformed records, non-entry directives and incomplete counts" {
  for
    text in [
      "", "@book{only,title={A}}", "@book{a,title={A}} @book{b,title={B}", "@book{a,title={A}} garbage @book{b,title={B}}",
      "@book{a,title={A}} @book{,title={B}}", "@book{a,title={A}} @comment{fake, ignored}",
      "@book{a,title={A}} @String{fake,ignored}", "@book{a,title={A}} @preamble{fake,ignored}",
      "@book{a,title={A}} @book{a,title={B}}",
    ] {
    with_two_books(text, (items, _) => {
      try ignore(items.export_keys(["ABCD2345", "EFGH5678"], BibTeX)) catch {
        @zotctl.ExportValidationError(_, _, _) => ()
        e => raise e
      } noraise {
        _ => fail("accepted invalid export")
      }
    })
  }
}

///|
async test "Z023 native fields keep nested braces, escapes and record-like text" {
  let text = "@book{smith,title={A {nested} \\} here\n@book{not,real}}}\n"
  with_items(
    (req, conn) => {
      if req.path.contains("format=") {
        bib(conn, text)
      } else {
        page(conn, [volume("ABCD2345", "Smith", "2024")], 1)
      }
    },
    (items, _) => assert_eq(items.export_keys(["ABCD2345"], BibTeX), text),
  )
}

///|
async test "Z023 reject wrong media type and invalid UTF-8" {
  for wrong in [true, false] {
    with_items(
      (req, conn) => {
        if req.path.contains("format=") {
          conn.send_response(200, "OK", extra_headers={
            "Content-Type": if wrong {
              "application/json"
            } else {
              "text/plain"
            },
          })
          if wrong {
            conn.text.write("@book{a,title={Title}}")
          } else {
            conn.write(b"\xff")
          }
        } else {
          page(conn, [volume("ABCD2345", "Smith", "2024")], 1)
        }
      },
      (items, _) => {
        try ignore(items.export_keys(["ABCD2345"], BibTeX)) catch {
          @zotctl.ExportValidationError(_, 200, _) => ()
          e => raise e
        } noraise {
          _ => fail("invalid response accepted")
        }
      },
    )
  }
}

///|
async test "Z023 51 keys retry as a single native conversion" {
  let keys = two_batches()
  let output = keys.map(k => "@book{" + k + ",title={A}}").join("\n")
  let mut attempts = 0
  with_items(
    (req, conn) => {
      if req.path.contains("format=") {
        assert_true(req.path.contains("itemKey=" + keys.join(",")))
        attempts += 1
        if attempts == 1 {
          conn.send_response(503, "Retry")
        } else {
          bib(conn, output)
        }
      } else {
        let batch = if req.path.contains(keys[50]) {
          keys[50:]
        } else {
          keys[:50]
        }
        page(
          conn,
          batch.to_owned().map(k => volume(k, "Smith", "2024")),
          batch.length(),
        )
      }
    },
    (items, requests) => {
      assert_eq(items.export_keys(keys, BibTeX), output)
      assert_eq(requests.length(), 5)
    },
  )
}
