///|
/// DOI evidence distinguishes an absent value from invalid nonempty metadata.
///
/// ```mbt check
/// test {
///   let doi : @duplicates.Doi = @duplicates.normalize_doi("")
///   assert_true(doi is Missing)
/// }
/// ```
pub enum Doi {
  Missing
  Invalid
  Valid(String)
}

///|
/// Normalize a DOI offline; a valid spelling does not prove registration.
///
/// ```mbt check
/// test {
///   assert_true(@duplicates.normalize_doi("10.42/Foo") is Valid("10.42/foo"))
/// }
/// ```
pub fn normalize_doi(value : String) -> Doi {
  let value = value.trim()
  if value.is_empty() {
    Missing
  } else {
    let (path, _) = value.split_once("#").unwrap_or((value, ""))
    let (path, _) = path.split_once("?").unwrap_or((path, ""))
    if path.split_once("://") is Some((scheme, authority_path)) &&
      ascii_lower(scheme) is ("http" | "https") {
      guard authority_path.split_once("/") is Some((host, encoded)) &&
        ascii_lower(host) is ("doi.org" | "dx.doi.org") else {
        return Invalid
      }
      let decoded = @utf8.decode(@percent.decode_to_bytes(encoded)) catch {
        _ => return Invalid
      }
      validate_doi(decoded[:])
    } else if value.length() >= 4 && ascii_lower(value[:4]) == "doi:" {
      validate_doi(value[4:].trim())
    } else {
      validate_doi(value)
    }
  }
}

///|
fn validate_doi(value : StringView) -> Doi {
  guard value.strip_prefix("10.") is Some(body) &&
    body.split_once("/") is Some((registrant, suffix)) &&
    !registrant.is_empty() &&
    registrant.iter().all(c => c is ('0'..<='9')) &&
    !suffix.is_empty() &&
    !suffix
    .iter()
    .any(c => {
      c.is_whitespace() ||
      c is ('\u{0000}'..<='\u{001F}' | '\u{007F}'..<='\u{009F}')
    }) else {
    return Invalid
  }
  Valid(ascii_lower(value))
}

///|
fn ascii_lower_char(c : Char) -> Char {
  if c is ('A'..<='Z') {
    (c.to_int() + 32).unsafe_to_char()
  } else {
    c
  }
}

///|
fn ascii_lower(value : StringView) -> String {
  let out = StringBuilder()
  for c in value {
    out.write_char(ascii_lower_char(c))
  }
  out.to_string()
}
