///|
/// The canonical ASCII hostname; does not include a path, credentials, or port.
///
/// ```mbt check
/// test {
///   let host = (source : @doi.Source) => source.host()
///   ignore(host)
/// }
/// ```
pub fn Source::host(self : Source) -> String {
  match self {
    DoiOrg => "doi.org"
    Crossref => "api.crossref.org"
    DataCite => "data.crosscite.org"
  }
}

///|
fn redirect_status(status : Int32) -> Bool {
  status is (301 | 302 | 303 | 307 | 308)
}

///|
fn ascii_digits(text : StringView) -> Bool {
  !text.is_empty() && text.iter().all(c => c is ('0'..<='9'))
}

///|
fn agency_target(
  doi : String,
  location : String?,
) -> Result[Target, FailureReason] {
  guard location is Some(url) &&
    !url
    .iter()
    .any(c => {
      c.is_whitespace() ||
      c
      is (','
      | '\\'
      | '?'
      | '#'
      | '\u{0000}'..<='\u{001F}'
      | '\u{007F}'..<='\u{009F}')
    }) &&
    url.split_once("://") is Some((scheme, rest)) &&
    ascii_lower(scheme) == "https" &&
    rest.split_once("/") is Some((authority, path)) else {
    return Err(UntrustedRedirect)
  }
  let (host, port) = match authority.split_once(":") {
    Some((host, "443")) => (ascii_lower(host), true)
    Some(_) => ("", false)
    None => (ascii_lower(authority), true)
  }
  guard port &&
    !host.is_empty() &&
    host.iter().all(c => c is ('a'..<='z' | '0'..<='9' | '-' | '.')) &&
    !host.split(".").all(label => ascii_digits(label)) else {
    return Err(UntrustedRedirect)
  }
  let source : Source = match host {
    "api.crossref.org" => Crossref
    "data.crosscite.org" => DataCite
    _ => return Err(UnsupportedService)
  }
  let encoded = match source {
    Crossref => {
      guard path.strip_prefix("v1/works/") is Some(tail) &&
        tail.strip_suffix("/transform") is Some(encoded) else {
        return Err(UntrustedRedirect)
      }
      encoded
    }
    DataCite => path
    DoiOrg => return Err(UntrustedRedirect)
  }
  guard encoded
    .iter()
    .all(c => {
      c
      is ('a'..<='z'
      | 'A'..<='Z'
      | '0'..<='9'
      | '-'
      | '.'
      | '_'
      | '~'
      | '!'
      | '$'
      | '&'
      | '\''
      | '('
      | ')'
      | '*'
      | '+'
      | ';'
      | '='
      | ':'
      | '@'
      | '%'
      | '/')
    }) else {
    return Err(UntrustedRedirect)
  }
  let decoded = @percent.decode(encoded) catch {
    _ => return Err(UntrustedRedirect)
  }
  // Compare the decoded bare DOI directly: normalize_doi would strip wrappers
  // and could decode an embedded resolver URL a second time.
  guard ascii_lower(decoded) == doi &&
    !decoded.contains("\\") &&
    !decoded.split("/").any(segment => segment is ("." | "..")) else {
    return Err(UntrustedRedirect)
  }
  let path = doi_path(doi)
  Ok({
    source,
    path: if source is Crossref {
      "/v1/works\{path}/transform"
    } else {
      path
    },
  })
}
