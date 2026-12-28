///|
const PERSONAL_ITEM_PATH = "/api/users/0/items/ABCD2345"

///|
const GROUP_A_ITEM_PATH = "/api/groups/9007199254740993/items/ABCD2345"

///|
const GROUP_B_ITEM_PATH = "/api/groups/7/items/ABCD2345"

///|
fn item_detail_body(
  kind : String,
  id : String,
  version : String,
  title : String,
) -> String {
  let body =
    $|{"key":"ABCD2345","version":\{version},"library":{"type":"\{kind}","id":\{id}},"links":{"self":{"href":"https://example.invalid/alternative"}},"data":{"key":"ABCD2345","version":\{version},"itemType":"book","title":"\{title}","future":true}}
  body
}

///|
async fn group_item_reply(
  conn : @http.ServerConnection,
  body : String,
  version : String,
) -> Unit {
  let headers : Map[@http.CaseInsensitiveString, String] = Map([])
  if !version.is_empty() {
    headers["Last-Modified-Version"] = version
  }
  conn.send_response(200, "Synthetic", extra_headers=headers)
  conn.text.write(body)
}

///|
fn check_item_request(
  req : @http.RequestHeader,
  version : String?,
) -> Unit raise {
  assert_true(req.meth is Get)
  assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
  assert_eq(req.headers.get("Zotero-Server-ID"), Some("groups-fixture"))
  assert_eq(req.headers.get("If-Modified-Since-Version"), version)
  for name, _ in req.headers {
    let field = name.to_string().to_lower()
    if field.has_prefix("if-") {
      assert_eq(field, "if-modified-since-version")
    }
  }
  for
    name in ["Authorization", "Zotero-API-Key", "Zotero-Write-Token", "Cookie"] {
    assert_true(req.headers.get(name) is None)
  }
}

///|
async test "Z037 Z038 one client alternates same-key detail across three libraries" {
  with_groups(
    (req, conn) => {
      check_item_request(req, None)
      assert_eq(conn.read_all(), b"")
      let (kind, id, version, title) = match req.path {
        PERSONAL_ITEM_PATH => ("user", "0", "7", "Personal book")
        GROUP_A_ITEM_PATH =>
          ("group", "9007199254740993", "9007199254740995", "Group A book")
        GROUP_B_ITEM_PATH => ("group", "7", "0", "Group B book")
        _ => fail("unexpected detail route")
      }
      group_item_reply(
        conn,
        item_detail_body(kind, id, version, title),
        version,
      )
    },
    (client, requests) => {
      let personal = client.personal_library().items()
      let a = client
        .group_library(@zotctl.GroupId::parse("9007199254740993"))
        .items()
      let b = client.group_library(@zotctl.GroupId::parse("7")).items()
      let key = @zotctl.ItemKey::parse("ABCD2345")
      assert_true(requests.is_empty())
      let p = personal.get(key)
      let first = a.get(key)
      let second = b.get(key)
      ignore(personal.get(key))
      assert_true(p.library is Personal)
      assert_true(first.library is Group(id) && id.0 == 9007199254740993L)
      assert_true(second.library is Group(id) && id.0 == 7L)
      assert_eq([p.version.0, first.version.0, second.version.0], [
        7L, 9007199254740995L, 0L,
      ])
      for
        (item, title) in [
          (p, "Personal book"),
          (first, "Group A book"),
          (second, "Group B book"),
        ] {
        assert_eq(item.key.0, key.0)
        assert_eq(item.server_id.0, "groups-fixture")
        assert_eq(item.item_type, "book")
        assert_true(item.data is Bibliography(data) && data.title == title)
        assert_true(
          item.raw
          is {
            "data": { "future": true, .. },
            "links": {
              "self": { "href": "https://example.invalid/alternative", .. },
              ..
            },
            ..
          },
        )
      }
      assert_eq(requests.map(req => req.path), [
        "/api/",
        PERSONAL_ITEM_PATH,
        GROUP_A_ITEM_PATH,
        GROUP_B_ITEM_PATH,
        PERSONAL_ITEM_PATH,
      ])
    },
  )
}

///|
async test "Z038 ordinary and conditional detail strictly validate group objects" {
  let key = @zotctl.ItemKey::parse("ABCD2345")
  let id = @zotctl.GroupId::parse("7")
  let valid = item_detail_body("group", "7", "7", "Group book")
  with_groups((_, conn) => group_item_reply(conn, valid, "7"), (source, _) => {
    let cache = source.group_library(id).items().get(key)
    for
      (body, version) in [
        (valid.replace(old="\"type\":\"group\"", new="\"type\":\"user\""), "7"),
        (item_detail_body("group", "8", "7", "Neighbor"), "7"),
        (item_detail_body("group", "\"7\"", "7", "String ID"), "7"),
        (item_detail_body("group", "7.0", "7", "Float ID"), "7"),
        (item_detail_body("group", "7e0", "7", "Exponent ID"), "7"),
        (
          item_detail_body(
            "group", "9223372036854775808", "7", "Out of range ID",
          ),
          "7",
        ),
        (item_detail_body("group", "-7", "7", "Negative ID"), "7"),
        (item_detail_body("group", "0", "7", "Zero ID"), "7"),
        (valid.replace(old="ABCD2345", new="EFGH5678"), "7"),
        (valid, ""),
        (valid, "+7"),
        (valid, "8"),
        (valid, "9223372036854775808"),
        (item_detail_body("group", "7", "7.0", "Float version"), "7"),
        (
          valid.replace(
            old="\"data\":{\"key\":\"ABCD2345\",\"version\":7",
            new="\"data\":{\"key\":\"ABCD2345\",\"version\":8",
          ),
          "7",
        ),
        (
          valid.replace(
            old="\"itemType\":\"book\"",
            new="\"itemType\":\"book\",\"itemType\":\"book\"",
          ),
          "7",
        ),
        (valid.replace(old="\"title\":\"Group book\"", new="\"title\":42"), "7"),
      ] {
      with_groups((_, conn) => group_item_reply(conn, body, version), (
        client,
        requests,
      ) => {
        let items = client.group_library(id).items()
        let ordinary = expect_failure(() => ignore(items.get(key)))
        let conditional = expect_failure(() => {
          ignore(items.get_if_modified(key, cache))
        })
        for
          (f, op) in [
            (ordinary, "items.get"),
            (conditional, "items.get_if_modified"),
          ] {
          assert_true(f.reason is InvalidResponse && f.http_status == Some(200))
          assert_eq(f.operation, op)
          assert_true(f.item_key is None)
        }
        assert_eq(requests.map(req => req.path), [
          "/api/",
          GROUP_B_ITEM_PATH,
          GROUP_B_ITEM_PATH,
        ])
      })
    }
    with_groups(
      (req, conn) => {
        let headers : Map[@http.CaseInsensitiveString, String] = {
          "Last-Modified-Version": "7",
        }
        if req.headers.get("If-Modified-Since-Version") is Some(_) {
          headers["Zotero-Server-ID"] = "other-server"
        }
        conn.send_response(200, "Bad body", extra_headers=headers)
        conn.write(b"\xFF")
      },
      (client, requests) => {
        let items = client.group_library(id).items()
        let ordinary = expect_failure(() => ignore(items.get(key)))
        assert_true(
          ordinary.reason is InvalidResponse &&
          ordinary.http_status == Some(200),
        )
        let conditional = expect_failure(() => {
          ignore(items.get_if_modified(key, cache))
        })
        assert_true(
          conditional.reason is InstanceChanged &&
          conditional.http_status == Some(200),
        )
        assert_eq(requests.map(req => req.path), [
          "/api/",
          GROUP_B_ITEM_PATH,
          GROUP_B_ITEM_PATH,
        ])
      },
    )
  })
}
