///|
fn parse_csl(body : Bytes, source : Source, doi : String) -> Outcome {
  let invalid = failure(InvalidCsl, source~, status=200)
  let csl = @json.parse(
    @utf8.decode(body),
    reject_duplicate_keys=true,
    preserve_number_repr=true,
  ) catch {
    _ => return invalid
  }
  guard csl is Object(fields) && valid_csl_type(fields) else { return invalid }
  if fields.get("DOI") is Some(value) {
    guard value is String(text) &&
      @duplicates.normalize_doi(text) is Valid(normalized) else {
      return failure(InvalidRecordDoi, source~, status=200)
    }
    guard doi == normalized else {
      return failure(DoiConflict, source~, status=200)
    }
  }
  guard nonempty_string(fields.get("title")) ||
    nonempty_string(fields.get("id")) ||
    integer_id(fields.get("id")) ||
    nonempty_string(fields.get("DOI")) else {
    return invalid
  }
  Resolved({ csl, source, })
}

///|
fn is_csl_media(headers : @http.Headers) -> Bool {
  guard headers.get("Content-Type") is Some(value) else { return false }
  guard single_media_value(value) else { return false }
  let (media, _) = value.split_once(";").unwrap_or((value[:], ""))
  ascii_lower(media.trim())
  is (CSL_MEDIA_TYPE | "application/csl+json" | "application/json")
}

///|
fn ascii_lower(text : StringView) -> String {
  let out = StringBuilder()
  for c in text {
    out.write_char(
      if c is ('A'..<='Z') {
        (c.to_int() + 32).unsafe_to_char()
      } else {
        c
      },
    )
  }
  out.to_string()
}

///|
fn valid_csl_type(fields : Map[String, Json]) -> Bool {
  guard fields.get("type") is Some(String(kind)) else { return false }
  guard !(ascii_lower(kind.trim())
    is ("" | "error" | "errors" | "problem" | "failure")) else {
    return false
  }
  !["error", "errors", "message", "message-type"]
  .iter()
  .any(key => fields.contains(key))
}

///|
fn nonempty_string(value : Json?) -> Bool {
  value is Some(String(text)) && !text.trim().is_empty()
}

///|
fn integer_id(value : Json?) -> Bool {
  value is Some(Number(_, repr=Some(text))) &&
  text.iter().all(c => c is ('-' | '0'..<='9'))
}

///|
fn copy_outcome(outcome : Outcome) -> Outcome {
  match outcome {
    Resolved(record) => Resolved({ ..record, csl: copy_json(record.csl), })
    Failed(_) => outcome
  }
}

///|
priv enum JsonCopy {
  ObjectFields(Map[String, Json], Map[String, Json])
  ArrayItems(Array[Json], Array[Json])
}

///|
fn copy_json(value : Json) -> Json {
  let pending : Array[JsonCopy] = []
  let copy = queue_json_copy(value, pending)
  while pending.pop() is Some(work) {
    match work {
      ObjectFields(fields, copy) =>
        for key, field in fields {
          copy[key] = queue_json_copy(field, pending)
        }
      ArrayItems(items, copy) =>
        for item in items {
          copy.push(queue_json_copy(item, pending))
        }
    }
  }
  copy
}

///|
fn queue_json_copy(value : Json, pending : Array[JsonCopy]) -> Json {
  match value {
    Object(fields) => {
      let copy = Map([])
      pending.push(ObjectFields(fields, copy))
      Json::object(copy)
    }
    Array(items) => {
      let copy = Array(capacity=items.length())
      pending.push(ArrayItems(items, copy))
      Json::array(copy)
    }
    _ => value
  }
}

///|
fn single_media_value(value : StringView) -> Bool {
  // Native HTTP combines repeated fields with a comma. A comma inside
  // a quoted parameter is not a field separator.
  let mut quoted = false
  let mut escaped = false
  for c in value {
    if escaped {
      escaped = false
    } else if quoted && c == '\\' {
      escaped = true
    } else if c == '"' {
      quoted = !quoted
    } else if !quoted && c == ',' {
      return false
    }
  }
  !quoted
}
