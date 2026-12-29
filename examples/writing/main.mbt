///|
async fn page(
  items : @sdk.Items,
  author : String,
  year : String,
  start : Int32,
) -> Json {
  let p = items.search(@sdk.ItemQuery::new(author~, year~), limit=1, start~)
  let data = p.entries.map(item => {
    guard item.library is Personal else { fail("expected a personal item") }
    item.raw
  })
  {
    "data": Json::array(data),
    "meta": {
      "library": "personal",
      "total": p.total,
      "limit": p.limit.unwrap(),
      "next_start": match p.next_start {
        Some(n) => Json::number(n.to_double())
        None => Json::null()
      },
    },
  }
}

///|
fn main {
  guard @env.args() is [_, url] && url.has_prefix("http://127.0.0.1:") else {
    @env.exit(2)
  }
  let items = @sdk.Client::new(base_url=url).personal_library().items()
  let pages : Json = [
    page(items, "Smith", "2024", 0),
    page(items, "Smith", "2024", 1),
    page(items, "Smith", "1999", 0),
    page(items, "Jones", "2024", 0),
  ]
  let key = @sdk.ItemKey::parse("ABCD2345")
  let detail = items.get(key)
  let list = items.list(limit=2)
  guard items.get_if_modified(key, detail) is NotModified &&
    items.list_if_modified(list, limit=2) is NotModified else {
    fail("fixture changed")
  }
  let bib = items.export_keys(["ABCD2345", "EFGH5678", "ABCD2345"], BibTeX)
  let errors = try
    items.export_keys(["ABCD2345", "bad", "ZZZZ2222", "FILE2222"], BibTeX)
  catch {
    @sdk.ExportInputError(_, issues) =>
      issues.map(issue => {
        let reason = match issue.reason {
          InvalidKey => "InvalidKey"
          Missing => "Missing"
          NotBibliography => "NotBibliography"
        }
        Json::string("\{issue.index} \{issue.key} \{reason}")
      })
    e => raise e
  } noraise {
    _ => fail("expected invalid selection")
  }
  let result : Json = {
    "pages": pages,
    "detail": detail.raw,
    "bib": bib,
    "errors": Json::array(errors),
  }
  println(result.stringify())
}
