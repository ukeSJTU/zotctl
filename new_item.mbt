///|
/// Plain text or caller-trusted HTML for a note.
pub(all) enum NoteBody {
  Text(String)
  Html(String)
}

///|
/// An immutable creation draft, not a library object.
struct NewItem {
  html : String
  parent : ItemKey?
}

///|
/// Prepare a note offline. Text is escaped; Html must already be trusted.
/// A parent key identifies the intended target, not proof that it exists.
///
/// ```mbt check
/// test {
///   let parent = @zotctl.ItemKey::parse("ABCD2345")
///   let draft = @zotctl.NewItem::note(Text("A & B"), parent~)
///   assert_true(draft.to_json() is { "note": "<p>A &amp; B</p>", .. })
/// }
/// ```
pub fn NewItem::note(
  body : NoteBody,
  parent? : ItemKey,
) -> NewItem raise ClientError {
  { html: body.to_html("new_note"), parent, }
}

///|
fn NoteBody::to_html(
  body : NoteBody,
  operation : String,
) -> String raise ClientError {
  let text = match body {
    Html(v) | Text(v) => v
  }
  if text.contains("\u0000") || text.iter().all(c => c.is_whitespace()) {
    raise diagnostic(InputError, operation~)
  }
  if body is Html(html) {
    return html
  }
  let escaped = text
    .replace_all(old="&", new="&amp;")
    .replace_all(old="<", new="&lt;")
    .replace_all(old=">", new="&gt;")
    .replace_all(old="\"", new="&quot;")
    .replace_all(old="'", new="&#39;")
    .replace_all(old="\r\n", new="\n")
    .replace_all(old="\r", new="\n")
    .replace_all(old="\n", new="<br>")
  "<p>" + escaped + "</p>"
}

///|
/// Inspect a fresh copy of the creation fields, without a key or version.
///
/// ```mbt check
/// test {
///   let draft = @zotctl.NewItem::note(Html("<p>Summary</p>"))
///   assert_true(draft.to_json() is { "itemType": "note", .. })
/// }
/// ```
pub fn NewItem::to_json(self : NewItem) -> Json {
  let fields : Map[String, Json] = { "itemType": "note", "note": self.html }
  if self.parent is Some(key) {
    fields["parentItem"] = Json::string(key.0)
  }
  Json::object(fields)
}
