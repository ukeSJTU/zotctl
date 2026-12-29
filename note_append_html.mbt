///|
priv struct NoteFragmentScanner {
  source : String
  mut offset : Int32
}

///|
// All syntax is ASCII. Keep UTF-16 offsets so the merge can splice the
// original string without decoding entities or reserializing any HTML.
fn NoteFragmentScanner::peek(self : NoteFragmentScanner) -> Char {
  if self.offset == self.source.length() {
    return '\u0000'
  }
  let unit = self.source[self.offset].to_int()
  if unit < 128 {
    unit.to_char().unwrap()
  } else {
    '\u0080'
  }
}

///|
fn NoteFragmentScanner::take(self : NoteFragmentScanner, c : Char) -> Bool {
  if self.peek() == c {
    self.offset += 1
    true
  } else {
    false
  }
}

///|
fn NoteFragmentScanner::skip_while(
  self : NoteFragmentScanner,
  accepts : (Char) -> Bool,
) -> Bool {
  let start = self.offset
  while self.offset < self.source.length() && accepts(self.peek()) {
    self.offset += 1
  }
  self.offset != start
}

///|
fn note_html_space(c : Char) -> Bool {
  c is (' ' | '\t' | '\r' | '\n' | '\u000c')
}

///|
fn note_html_letter(c : Char) -> Bool {
  c is ('a'..<='z' | 'A'..<='Z')
}

///|
fn note_html_attribute_char(c : Char) -> Bool {
  note_html_letter(c) || c is ('0'..<='9' | '-' | '_' | ':')
}

///|
fn note_html_void(name : String) -> Bool {
  name is ("br" | "img" | "hr" | "col")
}

///|
fn note_html_inline(name : String) -> Bool {
  name
  is ("span"
  | "a"
  | "strong"
  | "b"
  | "em"
  | "i"
  | "u"
  | "s"
  | "strike"
  | "del"
  | "ins"
  | "sup"
  | "sub"
  | "code"
  | "mark"
  | "small"
  | "br"
  | "img")
}

///|
// None denotes a non-whitespace text node. Whitespace is always allowed.
fn note_html_allows_child(parent : String, child : String?) -> Bool {
  match parent {
    "ul" | "ol" => child is Some("li")
    "table" => child is Some("thead" | "tbody" | "tfoot" | "colgroup" | "tr")
    "thead" | "tbody" | "tfoot" => child is Some("tr")
    "tr" => child is Some("th" | "td")
    "colgroup" => child is Some("col")
    "" | "div" | "blockquote" | "li" | "th" | "td" | "figure" | "figcaption" => {
      guard child is Some(child) else { return true }
      note_html_inline(child) ||
      child
      is ("div"
      | "p"
      | "pre"
      | "blockquote"
      | "ul"
      | "ol"
      | "h1"
      | "h2"
      | "h3"
      | "h4"
      | "h5"
      | "h6"
      | "table"
      | "figure"
      | "hr") ||
      (parent == "figure" && child == "figcaption")
    }
    _ =>
      match child {
        None => true
        Some(name) => note_html_inline(name)
      }
  }
}

///|
fn NoteFragmentScanner::read_opening_tail(
  self : NoteFragmentScanner,
  name : String,
  allow_schema~ : Bool,
) -> Bool? {
  let seen : Set[String] = Set([])
  let mut schema = false
  while true {
    let separated = self.skip_while(note_html_space)
    if self.take('>') {
      return Some(schema)
    }
    if self.take('/') {
      guard note_html_void(name) && self.take('>') else { return None }
      return Some(schema)
    }
    guard separated && note_html_letter(self.peek()) else { return None }
    let start = self.offset
    ignore(self.skip_while(note_html_attribute_char))
    let attr = self.source[start:self.offset].to_owned()
    let canonical = attr.to_lower()
    guard !seen.contains(canonical) && self.take('=') else { return None }
    let quote = self.peek()
    guard quote is ('\'' | '"') && self.take(quote) else { return None }
    let value_start = self.offset
    ignore(self.skip_while(c => c != quote && c != '<'))
    let value_end = self.offset
    guard self.take(quote) else { return None }
    if canonical == "data-schema-version" {
      guard allow_schema &&
        name == "div" &&
        seen.is_empty() &&
        attr == canonical &&
        quote == '"' &&
        digits(self.source[value_start:value_end]) else {
        return None
      }
      schema = true
    }
    seen.insert(canonical)
  }
  None
}

///|
// A valid fragment returns either its end or the outer schema div's closing
// offset. A schema div is allowed only as the old body's sole root element.
fn note_fragment_insertion(source : String, allow_schema~ : Bool) -> Int32? {
  let scanner : NoteFragmentScanner = { source, offset: 0, }
  let stack : Array[String] = []
  let mut only_outer_space = true
  let mut schema = false
  let mut in_link = false
  let mut insertion = source.length()
  while scanner.offset < source.length() {
    let start = scanner.offset
    let parent = stack.last().unwrap_or("")
    if !scanner.take('<') {
      ignore(scanner.skip_while(note_html_space))
      if scanner.offset < source.length() && scanner.peek() != '<' {
        guard note_html_allows_child(parent, None) else { return None }
        if stack.is_empty() {
          guard !schema else { return None }
          only_outer_space = false
        }
        ignore(scanner.skip_while(c => c != '<'))
      }
      continue
    }
    let closing = scanner.take('/')
    let name_start = scanner.offset
    ignore(scanner.skip_while(c => c is ('a'..<='z' | '0'..<='9')))
    let name = source[name_start:scanner.offset].to_owned()
    if closing {
      guard scanner.take('>') && stack.pop() == Some(name) else { return None }
      if name == "a" {
        in_link = false
      }
      if schema && stack.is_empty() {
        insertion = start
      }
    } else {
      let root = stack.is_empty()
      guard (!root || !schema) &&
        note_html_allows_child(parent, Some(name)) &&
        !(in_link && name == "a") else {
        return None
      }
      if name == "a" {
        in_link = true
      }
      guard scanner.read_opening_tail(
          name,
          allow_schema=allow_schema && root && only_outer_space,
        )
        is Some(has_schema) else {
        return None
      }
      if root {
        schema = has_schema
        only_outer_space = false
      }
      if !note_html_void(name) {
        stack.push(name)
      }
    }
  }
  guard stack.is_empty() else { return None }
  Some(insertion)
}
