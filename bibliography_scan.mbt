///|
/// Active bibliographic entries from a complete scan of one library version.
/// `user_id` is this scan's observation and can be zero for anonymous access.
///
/// ```mbt check
/// test {
///   let count = (scan : @zotctl.BibliographySnapshot) => scan.entries.length()
///   ignore(count)
/// }
/// ```
pub struct BibliographySnapshot {
  entries : Array[Item]
  library : LibraryId
  server_id : ServerId
  user_id : Int64?
  version : LibraryVersion
}

///|
const SCAN_ACTIVE_BIBLIOGRAPHY = "items.scan_active_bibliography"

///|
/// Check all item pages before returning active bibliographic entries. This
/// read does not follow links or request write authorization.
///
/// ```mbt check
/// test {
///   let items = @zotctl.Client::new().personal_library().items()
///   let scan : async () -> @zotctl.BibliographySnapshot = () => {
///     items.scan_active_bibliography()
///   }
///   ignore(scan)
/// }
/// ```
pub async fn Items::scan_active_bibliography(
  self : Items,
) -> BibliographySnapshot {
  let client = self.library.client
  let library = self.library.target_id()
  let (server_id, headers) = client.bound_headers(strict_instance=true)
  let operation = SCAN_ACTIVE_BIBLIOGRAPHY
  let query = ItemQuery::new()
  let invalid = diagnostic(InvalidResponse, operation~, status=200)
  guard server_id.safe_for_report() else { raise invalid }
  let mut anchor = NoPersonalUser
  for _ in 0..<2 {
    let entries = []
    let keys : Set[String] = Set([])
    let mut users = NoPersonalUser
    for start = 0, limit = 100, expected = None {
      let path = query.page_path(LibraryItems, start, limit, None)
      let request_url = client.url + library.api_path() + "/" + path
      let reply = client.read(
        {
          url: request_url,
          operation,
          headers,
          require_instance_on_success: true,
        },
        strict_instance=true,
      )
      let page = decode_page(
        path, library, reply, server_id, start, limit, operation,
      )
      let drift = expected is Some((version, _)) && version != page.version.0
      if expected is Some((_, total)) && !drift && total != page.total {
        raise invalid
      }
      if reply.headers.get("Link") is Some(link) {
        check_bibliography_link(link, request_url, page, limit, query.sort)
      }
      anchor = anchor.merge(page.personal_users)
      users = users.merge(page.personal_users)
      guard !(anchor is ConflictingPersonalUsers) else { raise invalid }
      if drift {
        keys.clear()
      }
      for item in page.entries {
        guard item.version.0 <= page.version.0 &&
          keys.insert_and_check(item.key.0) else {
          raise invalid
        }
        guard item.raw is { "data": Object(fields), .. } else {
          abort("decoded item missing data")
        }
        let active = match fields.get("deleted") {
          Some(True) => false
          None | Some(False) => true
          _ => raise invalid
        }
        if item.data is Bibliography(data) {
          let normalized = scan_bibliography_aliases(
            item.item_type,
            fields,
            data,
          )
          if active && !drift {
            entries.push({ ..item, data: Bibliography(normalized), })
          }
        }
      }
      if drift {
        break
      }
      guard page.next_start is Some(next) else {
        return {
          entries,
          library,
          server_id,
          user_id: users.selection_user_id(operation),
          version: page.version,
        }
      }
      continue next,
        (page.total - next).min(100),
        Some((page.version.0, page.total))
    }
  }
  raise diagnostic(VersionConflict, operation~)
}

///|
fn scan_bibliography_aliases(
  item_type : String,
  fields : Map[String, Json],
  data : BibliographicData,
) -> BibliographicData raise ClientError {
  // Title and date aliases from the fixed schema in bibliography_fixed.mbt.
  fn mapped(
    field : String,
    base : String,
    fallback : String,
  ) -> String raise ClientError {
    match fields.get(field) {
      None => fallback
      Some(String(value)) if !fields.contains(base) || value == fallback =>
        value
      _ =>
        raise diagnostic(
          InvalidResponse,
          operation=SCAN_ACTIVE_BIBLIOGRAPHY,
          status=200,
        )
    }
  }
  match item_type {
    "case" =>
      {
        ..data,
        title: mapped("caseName", "title", data.title),
        date: mapped("dateDecided", "date", data.date),
      }
    "email" => { ..data, title: mapped("subject", "title", data.title), }
    "statute" =>
      {
        ..data,
        title: mapped("nameOfAct", "title", data.title),
        date: mapped("dateEnacted", "date", data.date),
      }
    "patent" => { ..data, date: mapped("issueDate", "date", data.date), }
    _ => data
  }
}

///|
fn check_bibliography_link(
  header : String,
  request_url : String,
  page : Page[Item],
  limit : Int32,
  sort : String,
) -> Unit raise ClientError {
  let invalid = diagnostic(
    InvalidResponse,
    operation=SCAN_ACTIVE_BIBLIOGRAPHY,
    status=200,
  )
  let target = StringBuilder()
  let param = StringBuilder()
  let mut in_target = false
  let mut has_target = false
  let mut in_param = false
  let mut quoted = false
  let mut escaped = false
  let seen : Set[String] = Set([])
  // Local API clamps start to Total-Results and uses the current request's
  // limit for all relations, including on a short last page or after drift.
  let start = page.start.min(page.total)
  let last = if start == 0 && limit >= page.total {
    page.start // Zotero echoes the original search params in this branch.
  } else if start == page.total {
    (page.total - limit).max(0)
  } else {
    (page.total - 1) / limit * limit
  }
  fn check_parameter() -> Unit raise ClientError {
    if in_param &&
      param.to_string()[:].split_once("=") is Some((name, value)) &&
      name.trim(chars=" \t").to_owned().to_lower() == "rel" {
      let value = value.trim(chars=" \t")
      let relations = value
        .strip_prefix("\"")
        .bind(inner => inner.strip_suffix("\""))
        .unwrap_or(value)
      for word in relations.split(" ") {
        let relation = word.to_owned().to_lower()
        let offset = match relation {
          "first" => Some(0)
          "prev" => if start > 0 { Some((start - limit).max(0)) } else { None }
          "last" => Some(last)
          "next" => page.next_start
          _ => continue
        }
        guard seen.insert_and_check(relation) &&
          offset is Some(offset) &&
          valid_bibliography_page_link(
            target.to_string(),
            request_url,
            offset,
            limit,
            sort,
          ) else {
          raise invalid
        }
      }
    }
    param.reset()
  }
  for c in header {
    if in_target {
      if c == '>' {
        in_target = false
      } else if c == '<' || c.is_whitespace() {
        raise invalid
      } else {
        target.write_char(c)
      }
    } else if quoted {
      if escaped {
        param.write_char(c)
        escaped = false
      } else if c == '\\' {
        escaped = true
      } else {
        param.write_char(c)
        if c == '"' {
          quoted = false
        }
      }
    } else if c == ';' || c == ',' {
      guard has_target else { raise invalid }
      check_parameter()
      in_param = c == ';'
      if c == ',' {
        has_target = false
        target.reset()
      }
    } else if in_param {
      param.write_char(c)
      quoted = c == '"'
    } else if c == '<' && !has_target {
      has_target = true
      in_target = true
    } else if !(c is (' ' | '\t')) {
      raise invalid
    }
  }
  guard has_target && !in_target && !quoted else { raise invalid }
  check_parameter()
}

///|
fn valid_bibliography_page_link(
  target : String,
  request_url : String,
  offset : Int32,
  limit : Int32,
  sort : String,
) -> Bool {
  try {
    let request = @url.parse(request_url)
    let link = request.resolve_reference(@url.parse(target))
    guard link.scheme == request.scheme &&
      link.host.map(host => if host == "localhost" { "127.0.0.1" } else { host }) ==
      request.host &&
      link.port == request.port &&
      link.userinfo is None &&
      link.path == request.path &&
      link.fragment is None &&
      link.query is Some(query) else {
      return false
    }
    let names : Set[String] = Set([])
    let mut linked_start = 0
    for pair in @url.decode_query(query) {
      let (name, value) = pair

      guard names.insert_and_check(name) else { return false }
      match name {
        "start" if decimal(value) is Some(n) => linked_start = n
        "limit" if decimal(value) == Some(limit) => ()
        "sort" if value == sort => ()
        "direction" if value == "desc" => ()
        _ => return false
      }
    }
    // Zotero preserves the requested limit; omitting it means all remaining rows.
    names.contains("limit") && linked_start == offset
  } catch {
    _ => false
  }
}
