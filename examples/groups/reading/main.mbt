///|
fn main {
  guard @env.args() is [_, group_id, .. keys, "--base-url", url] &&
    url.has_prefix("http://127.0.0.1:") else {
    @env.exit(2)
  }
  let client = @sdk.Client::new(base_url=url)
  let library = client.group_library(@sdk.GroupId::parse(group_id))
  let batch = @material.read(library, keys.to_owned().map(@sdk.ItemKey::parse)) catch {
    @material.EmptyReadingBatch => {
      @stdio.stderr.text.write("Reading requires at least one item key\n")
      @env.exit(2)
    }
    e => raise e
  }
  guard batch.library is Group(group) else { fail("unexpected library") }
  let drafts : Array[Json] = []
  for material in batch.entries {
    guard material.parent is Some(parent) &&
      material.attachments is Some(attachments) else {
      continue
    }
    for attachment in attachments {
      guard attachment.annotations is Some(annotations) else { continue }
      for annotation in annotations {
        guard annotation.parent.0 == attachment.item.key.0 &&
          annotation.annotation_text is Some(text) &&
          !text.trim().is_empty() else {
          continue
        }
        // The note belongs to the verified bibliographic parent, not the PDF.
        let draft = @sdk.NewItem::note(Text(text), parent=parent.key)
        drafts.push({
          "index": material.index,
          "instance": batch.server_id.0,
          "group": Json::number(group.0.to_double(), repr=group.0.to_string()),
          "parent": parent.key.0,
          "attachment": attachment.item.key.0,
          "annotation": annotation.item.key.0,
          "draft": draft.to_json(),
        })
      }
    }
  }
  println(Json::array(drafts).stringify())
}
