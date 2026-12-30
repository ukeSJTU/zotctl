///|
fn scan_row(
  key : String,
  data : Json,
  group~ : Bool = false,
  user_id~ : Int64 = 17,
) -> Json {
  let library : Json = if group {
    { "type": "group", "id": 7 }
  } else {
    {
      "type": "user",
      "id": Json::number(user_id.to_double(), repr=user_id.to_string()),
    }
  }
  { "key": Json::string(key), "library": library, "version": 1, "data": data }
}

///|
async fn with_bibliography_pages(
  pages : Array[
    (String, String, Array[Json], Map[@http.CaseInsensitiveString, String]),
  ],
  check : async (@zotctl.Client, Array[String]) -> Unit,
  server? : @http.Server,
) -> Unit {
  let paths = []
  with_groups(
    (req, conn) => {
      assert_true(req.meth is Get)
      assert_eq(conn.read_all(), b"")
      for
        header in [
          "Authorization", "Zotero-API-Key", "Zotero-Write-Token", "Cookie",
        ] {
        assert_true(req.headers.get(header) is None)
      }
      assert_eq(req.headers.get("Zotero-Server-ID"), Some("groups-fixture"))
      guard pages.get(paths.length()) is Some((version, total, rows, extras)) else {
        fail("unplanned resource request")
      }
      paths.push(req.path)
      let headers : Map[@http.CaseInsensitiveString, String] = {
        "Zotero-Server-ID": "groups-fixture",
        "Last-Modified-Version": version,
        "Total-Results": total,
      }
      for name, value in extras {
        headers[name] = value
      }
      conn.send_response(200, "Fixture", extra_headers=headers)
      conn.text.write(Json::array(rows).stringify())
    },
    (client, _) => check(client, paths),
    server?,
  )
}

///|
async test "scan_active_bibliography reads every page of the selected group with provenance" {
  let first = scan_row("BBBB2345", { "itemType": "book" }, group=true)
  let last = scan_row("AAAA2345", { "itemType": "journalArticle" }, group=true)
  with_bibliography_pages(
    [
      (
        "9",
        "2",
        [first],
        { "Link": "</api/groups/7/items?start=1&limit=100>; rel=next" },
      ),
      ("9", "2", [last], Map([])),
    ],
    (client, paths) => {
      let group = @zotctl.GroupId::parse("7")
      let snapshot = client
        .group_library(group)
        .items()
        .scan_active_bibliography()
      assert_true(snapshot.library is Group(id) && id.0 == 7L)
      assert_eq(snapshot.version.0, 9L)
      assert_eq(snapshot.server_id.0, "groups-fixture")
      assert_true(snapshot.user_id is None)
      assert_eq(snapshot.entries.map(item => item.key.0), [
        "BBBB2345", "AAAA2345",
      ])
      assert_eq(paths, [
        "/api/groups/7/items?start=0&limit=100&sort=dateModified&direction=desc",
        "/api/groups/7/items?start=1&limit=1&sort=dateModified&direction=desc",
      ])
    },
  )
}

///|
async test "scan_active_bibliography excludes recycled and non-bibliographic records" {
  let rows = [
    scan_row("AAAA2345", { "itemType": "book", "deleted": true }),
    scan_row("BBBB2345", { "itemType": "book", "deleted": false }),
    scan_row("CCCC2345", { "itemType": "note" }),
    scan_row("DDDD2345", { "itemType": "attachment" }),
    scan_row("EEEE2345", { "itemType": "annotation" }),
    scan_row("FFFF2345", { "itemType": "futureType" }),
  ]
  with_bibliography_pages([("9", "6", rows, Map([]))], (client, _) => {
    let scan = client.personal_library().items().scan_active_bibliography()
    assert_true(scan.library is Personal)
    assert_eq(scan.user_id, Some(17L))
    assert_eq(scan.entries.map(item => item.key.0), ["BBBB2345"])
  })
}

///|
async test "scan_active_bibliography rejects non-boolean deleted even on excluded types" {
  for kind in ["book", "futureType"] {
    let row = scan_row("AAAA2345", {
      "itemType": Json::string(kind),
      "deleted": 0,
    })
    with_bibliography_pages([("9", "1", [row], Map([]))], (client, _) => {
      let failure = expect_failure(() => {
        ignore(client.personal_library().items().scan_active_bibliography())
      })
      assert_true(failure.reason is InvalidResponse)
    })
  }
}

///|
async test "scan_active_bibliography maps fixed schema title and date aliases" {
  let rows = [
    scan_row("AAAA2345", {
      "itemType": "case",
      "caseName": "Decided case",
      "dateDecided": "2022",
    }),
    scan_row("BBBB2345", { "itemType": "email", "subject": "Subject" }),
    scan_row("CCCC2345", {
      "itemType": "statute",
      "nameOfAct": "An act",
      "dateEnacted": "2023",
    }),
    scan_row("DDDD2345", {
      "itemType": "patent",
      "title": "Patent",
      "issueDate": "2024",
    }),
  ]
  with_bibliography_pages([("9", "4", rows, Map([]))], (client, _) => {
    let scan = client.personal_library().items().scan_active_bibliography()
    let fields = scan.entries.map(item => {
      guard item.data is Bibliography(data) else {
        fail("expected bibliography")
      }
      (data.title, data.year())
    })
    assert_eq(fields, [
      ("Decided case", Some("2022")),
      ("Subject", None),
      ("An act", Some("2023")),
      ("Patent", Some("2024")),
    ])
  })
}

///|
async test "scan_active_bibliography rejects conflicting title or date aliases" {
  let invalid : Array[Json] = [
    { "itemType": "case", "caseName": "Aliased", "title": "Contradiction" },
    { "itemType": "case", "dateDecided": "2024", "date": "2023" },
  ]
  for data in invalid {
    with_bibliography_pages(
      [("9", "1", [scan_row("AAAA2345", data)], Map([]))],
      (client, _) => {
        let failure = expect_failure(() => {
          ignore(client.personal_library().items().scan_active_bibliography())
        })
        assert_true(failure.reason is InvalidResponse)
      },
    )
  }
}

///|
async test "scan_active_bibliography rejects same-version total drift" {
  with_bibliography_pages(
    [
      ("9", "2", [scan_row("AAAA2345", { "itemType": "book" })], Map([])),
      ("9", "1", [], Map([])),
    ],
    (client, paths) => {
      let failure = expect_failure(() => {
        ignore(client.personal_library().items().scan_active_bibliography())
      })
      assert_true(failure.reason is InvalidResponse)
      assert_eq(paths.length(), 2)
    },
  )
}

///|
async test "scan_active_bibliography rejects repeated raw keys before filtering" {
  let excluded = scan_row("AAAA2345", { "itemType": "note" })
  with_bibliography_pages(
    [("9", "2", [excluded], Map([])), ("9", "2", [excluded], Map([]))],
    (client, _) => {
      let failure = expect_failure(() => {
        ignore(client.personal_library().items().scan_active_bibliography())
      })
      assert_true(failure.reason is InvalidResponse)
    },
  )
}

///|
async test "scan_active_bibliography rejects same-version personal account drift before filtering" {
  with_bibliography_pages(
    [
      ("9", "2", [scan_row("AAAA2345", { "itemType": "book" })], Map([])),
      (
        "9",
        "2",
        [scan_row("BBBB2345", { "itemType": "note" }, user_id=18L)],
        Map([]),
      ),
    ],
    (client, paths) => {
      let failure = expect_failure(() => {
        ignore(client.personal_library().items().scan_active_bibliography())
      })
      assert_true(failure.reason is InvalidResponse)
      assert_eq(paths.length(), 2)
    },
  )
}

///|
async test "scan_active_bibliography rejects any terminal next relation without following it" {
  let row = scan_row("AAAA2345", { "itemType": "book" })
  with_bibliography_pages(
    [
      (
        "9",
        "1",
        [row],
        { "Link": "</api/never-fetch>; REL = \"alternate NEXT\"" },
      ),
    ],
    (client, paths) => {
      let failure = expect_failure(() => {
        ignore(client.personal_library().items().scan_active_bibliography())
      })
      assert_true(failure.reason is InvalidResponse)
      assert_eq(paths.length(), 1)
    },
  )
}

///|
async test "scan_active_bibliography rejects a next link with contradictory path or offset" {
  for
    target in [
      "/api/groups/7/items?start=1&limit=100", "/api/users/0/items?start=9&limit=100",
      "/api/users/0/items?start=1&start=9&limit=100", "/api/users/0/items?start=1&itemType=note&limit=100",
    ] {
    with_bibliography_pages(
      [
        (
          "9",
          "2",
          [scan_row("AAAA2345", { "itemType": "book" })],
          { "Link": "<\{target}>; rel=next" },
        ),
        ("9", "2", [scan_row("BBBB2345", { "itemType": "book" })], Map([])),
      ],
      (client, paths) => {
        let failure = expect_failure(() => {
          ignore(client.personal_library().items().scan_active_bibliography())
        })
        assert_true(failure.reason is InvalidResponse)
        assert_eq(paths.length(), 1)
      },
    )
  }
}

///|
async test "scan_active_bibliography restarts once on a changed version and discards previous rows" {
  let a = scan_row("AAAA2345", { "itemType": "book" })
  let b = scan_row("BBBB2345", { "itemType": "book" })
  let c = scan_row("CCCC2345", { "itemType": "book" })
  with_bibliography_pages(
    [
      ("9", "2", [a], Map([])),
      ("10", "2", [b], Map([])),
      ("10", "1", [c], Map([])),
    ],
    (client, paths) => {
      let scan = client.personal_library().items().scan_active_bibliography()
      assert_eq(scan.version.0, 10L)
      assert_eq(scan.user_id, Some(17L))
      assert_eq(scan.entries.map(item => item.key.0), ["CCCC2345"])
      assert_eq(paths.length(), 3)
      assert_eq(paths[0], paths[2])
    },
  )
}

///|
async test "scan_active_bibliography fails with VersionConflict on a second drift" {
  let a = scan_row("AAAA2345", { "itemType": "book" })
  let b = scan_row("BBBB2345", { "itemType": "book" })
  with_bibliography_pages(
    [
      ("9", "2", [a], Map([])),
      ("10", "2", [b], Map([])),
      ("10", "2", [a], Map([])),
      ("11", "2", [b], Map([])),
    ],
    (client, paths) => {
      let failure = expect_failure(() => {
        ignore(client.personal_library().items().scan_active_bibliography())
      })
      assert_true(failure.reason is VersionConflict)
      assert_eq(paths.length(), 4)
    },
  )
}

///|
async test "scan_active_bibliography reports no observed account when a rescan is empty" {
  let a = scan_row("AAAA2345", { "itemType": "book" })
  with_bibliography_pages(
    [
      ("9", "2", [a], Map([])),
      ("10", "0", [], Map([])),
      ("10", "0", [], Map([])),
    ],
    (client, paths) => {
      let scan = client.personal_library().items().scan_active_bibliography()
      assert_eq(scan.version.0, 10L)
      assert_true(scan.entries.is_empty())
      assert_true(scan.user_id is None)
      assert_eq(paths.length(), 3)
    },
  )
}

///|
async test "scan_active_bibliography retains its account anchor across a rescan" {
  let a = scan_row("AAAA2345", { "itemType": "book" })
  let b = scan_row("BBBB2345", { "itemType": "book" })
  let other = scan_row("CCCC2345", { "itemType": "book" }, user_id=18L)
  with_bibliography_pages(
    [
      ("9", "2", [a], Map([])),
      ("10", "2", [b], Map([])),
      ("10", "1", [other], Map([])),
    ],
    (client, _) => {
      let failure = expect_failure(() => {
        ignore(client.personal_library().items().scan_active_bibliography())
      })
      assert_true(failure.reason is InvalidResponse)
    },
  )
}

///|
async test "scan_active_bibliography preserves anonymous account evidence" {
  let row = scan_row("AAAA2345", { "itemType": "book" }, user_id=0L)
  with_bibliography_pages([("9", "1", [row], Map([]))], (client, _) => {
    let scan = client.personal_library().items().scan_active_bibliography()
    assert_eq(scan.user_id, Some(0L))
  })
}

///|
async test "scan_active_bibliography does not retry instance drift as version drift" {
  let a = scan_row("AAAA2345", { "itemType": "book" })
  let b = scan_row("BBBB2345", { "itemType": "book" })
  with_bibliography_pages(
    [
      ("9", "2", [a], Map([])),
      ("10", "2", [b], { "Zotero-Server-ID": "other-instance" }),
    ],
    (client, paths) => {
      let failure = expect_failure(() => {
        ignore(client.personal_library().items().scan_active_bibliography())
      })
      assert_true(failure.reason is InstanceChanged)
      assert_eq(paths.length(), 2)
    },
  )
}

///|
async test "scan_active_bibliography rejects malformed bibliographic records, even if recycled" {
  let row = scan_row("AAAA2345", {
    "itemType": "case",
    "deleted": true,
    "dateDecided": 2024,
  })
  with_bibliography_pages([("9", "1", [row], Map([]))], (client, _) => {
    let failure = expect_failure(() => {
      ignore(client.personal_library().items().scan_active_bibliography())
    })
    assert_true(failure.reason is InvalidResponse)
  })
}

///|
async test "scan_active_bibliography rejects a page that omits remaining rows" {
  let a = scan_row("AAAA2345", { "itemType": "book" })
  with_bibliography_pages([("9", "2", [a], Map([])), ("9", "2", [], Map([]))], (
    client,
    _,
  ) => {
    let failure = expect_failure(() => {
      ignore(client.personal_library().items().scan_active_bibliography())
    })
    assert_true(failure.reason is InvalidResponse)
  })
}

///|
async test "scan_active_bibliography rejects a foreign library even on an excluded row" {
  let row = scan_row("AAAA2345", { "itemType": "note" }, group=true)
  with_bibliography_pages([("9", "1", [row], Map([]))], (client, _) => {
    let failure = expect_failure(() => {
      ignore(client.personal_library().items().scan_active_bibliography())
    })
    assert_true(failure.reason is InvalidResponse)
  })
}

///|
async test "scan_active_bibliography rejects malformed instance identity on a resource page" {
  let a = scan_row("AAAA2345", { "itemType": "book" })
  with_bibliography_pages(
    [("9", "1", [a], { "Zotero-Server-ID": "groups-fixture, other" })],
    (client, paths) => {
      let failure = expect_failure(() => {
        ignore(client.personal_library().items().scan_active_bibliography())
      })
      assert_true(failure.reason is InvalidResponse)
      assert_eq(paths.length(), 1)
    },
  )
}

///|
async test "scan_active_bibliography does not miss next inside an escaped quoted Link relation" {
  let a = scan_row("AAAA2345", { "itemType": "book" })
  with_bibliography_pages(
    [("9", "1", [a], { "Link": "</api/unused>; rel=\"alternate ne\\xt\"" })],
    (client, _) => {
      let failure = expect_failure(() => {
        ignore(client.personal_library().items().scan_active_bibliography())
      })
      assert_true(failure.reason is InvalidResponse)
    },
  )
}

///|
async test "scan_active_bibliography rejects contradictory first prev and last Link evidence" {
  let a = scan_row("AAAA2345", { "itemType": "book" })
  let b = scan_row("BBBB2345", { "itemType": "book" })
  for
    link in [
      "</api/groups/7/items?start=1&limit=1>; rel=last", "</api/users/0/items?start=1&limit=1>; rel=first",
      "</api/users/0/items?start=1&limit=1>; rel=prev", "</api/users/0/items?limit=1>; rel=last",
      "</api/users/0/items?start=1&limit=2>; rel=last",
    ] {
    with_bibliography_pages(
      [("9", "2", [a], Map([])), ("9", "2", [b], { "Link": link })],
      (client, paths) => {
        let failure = expect_failure(() => {
          ignore(client.personal_library().items().scan_active_bibliography())
        })
        assert_true(failure.reason is InvalidResponse, msg=link)
        assert_eq(paths.length(), 2)
      },
    )
  }
}

///|
async test "scan_active_bibliography accepts Zotero last preserving the raw offset on an empty drift page" {
  let a = scan_row("AAAA2345", { "itemType": "book" })
  with_bibliography_pages(
    [
      ("9", "2", [a], Map([])),
      (
        "10",
        "0",
        [],
        {
          "Link": "</api/users/0/items?start=1&limit=1&sort=dateModified&direction=desc>; rel=last",
        },
      ),
      (
        "10",
        "0",
        [],
        {
          "Link": "</api/users/0/items?start=0&limit=100&sort=dateModified&direction=desc>; rel=last",
        },
      ),
    ],
    (client, paths) => {
      let snapshot = client
        .personal_library()
        .items()
        .scan_active_bibliography()
      assert_true(snapshot.entries.is_empty() && snapshot.user_id is None)
      assert_eq(snapshot.version.0, 10L)
      assert_eq(paths.length(), 3)
    },
  )
}

///|
async test "scan_active_bibliography accepts Zotero first prev last and next at full and short page boundaries" {
  let rows = Array::makei(305, i => {
    let digits = "23456789"
    let a = i / 64
    let b = i / 8 % 8
    let c = i % 8
    let key = "AAAAA" +
      digits[a:a + 1].to_owned() +
      digits[b:b + 1].to_owned() +
      digits[c:c + 1].to_owned()
    scan_row(key, { "itemType": "book" }, group=true)
  })
  let server = listen_loopback_http()
  let base = "http://\{server.local_addr()}/api/groups/7/items?"
  let p100 = base + "limit=100&sort=dateModified&direction=desc"
  let p5 = base + "limit=5&sort=dateModified&direction=desc"
  let first = "<\{p100}>; rel=\"first\""
  let last = "<\{p100}&start=300>; rel=\"last\""
  with_bibliography_pages(
    [
      (
        "9",
        "305",
        rows[:100].to_owned(),
        { "Link": "\{last}, <\{p100}&start=100>; rel=\"next\"" },
      ),
      (
        "9",
        "305",
        rows[100:200].to_owned(),
        {
          "Link": "\{first}, <\{p100}>; rel=\"prev\", \{last}, <\{p100}&start=200>; rel=\"next\"",
        },
      ),
      (
        "9",
        "305",
        rows[200:300].to_owned(),
        {
          "Link": "\{first}, <\{p100}&start=100>; rel=\"prev\", \{last}, <\{p100}&start=300>; rel=\"next\"",
        },
      ),
      (
        "9",
        "305",
        rows[300:].to_owned(),
        {
          "Link": "<\{p5}>; rel=\"first\", <\{p5}&start=295>; rel=\"prev\", <\{p5}&start=300>; rel=\"last\"",
        },
      ),
    ],
    (client, paths) => {
      let library = client.group_library(@zotctl.GroupId::parse("7"))
      let snapshot = library.items().scan_active_bibliography()
      assert_eq(snapshot.entries.length(), 305)
      assert_eq(paths.length(), 4)
      assert_true(paths[3].contains("start=300&limit=5"))
    },
    server~,
  )
}

///|
async test "scan_active_bibliography checks object versions before excluding rows" {
  let row : Json = {
    "key": "AAAA2345",
    "library": { "type": "user", "id": 17 },
    "version": 10,
    "data": { "itemType": "note" },
  }
  with_bibliography_pages([("9", "1", [row], Map([]))], (client, paths) => {
    let failure = expect_failure(() => {
      ignore(client.personal_library().items().scan_active_bibliography())
    })
    assert_true(failure.reason is InvalidResponse)
    assert_eq(paths.length(), 1)
  })
}

///|
async test "scan_active_bibliography accepts Zotero prev and last based on clamped nonempty total after drift" {
  let prior = Array::makei(8, i => {
    scan_row("AAAAAAA" + "23456789"[i:i + 1].to_owned(), { "itemType": "book" })
  })
  let path = "/api/users/0/items?limit=3&sort=dateModified&direction=desc"
  with_bibliography_pages(
    [
      ("9", "11", prior, Map([])),
      (
        "10",
        "5",
        [],
        {
          "Link": "<\{path}>; rel=first, <\{path}&start=2>; rel=prev, <\{path}&start=2>; rel=last",
        },
      ),
      ("10", "1", [prior[0]], Map([])),
    ],
    (client, paths) => {
      let snapshot = client
        .personal_library()
        .items()
        .scan_active_bibliography()
      assert_eq(snapshot.version.0, 10L)
      assert_eq(snapshot.entries.length(), 1)
      assert_true(paths is [_, drift, _] && drift.contains("start=8&limit=3"))
    },
  )
}

///|
async test "scan_active_bibliography rejects a prev Link that omits the requested limit" {
  let a = scan_row("AAAA2345", { "itemType": "book" })
  let b = scan_row("BBBB2345", { "itemType": "book" })
  with_bibliography_pages(
    [
      ("9", "2", [a], Map([])),
      (
        "9",
        "2",
        [b],
        {
          "Link": "</api/users/0/items?sort=dateModified&direction=desc>; rel=prev",
        },
      ),
    ],
    (client, paths) => {
      let failure = expect_failure(() => {
        ignore(client.personal_library().items().scan_active_bibliography())
      })
      assert_true(failure.reason is InvalidResponse)
      assert_eq(paths, [
        "/api/users/0/items?start=0&limit=100&sort=dateModified&direction=desc",
        "/api/users/0/items?start=1&limit=1&sort=dateModified&direction=desc",
      ])
    },
  )
}
