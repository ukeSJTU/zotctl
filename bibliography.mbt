///|
pub struct CollectionKey(String)

///|
pub enum Creator {
  Person(String, String, String)
  Institution(String, String)
}

///|
pub struct BibliographicData {
  title : String
  date : String
  doi : String?
  url : String
  abstract_note : String
  tags : Array[String]
  collections : Array[CollectionKey]
  creators : Array[Creator]
}

///|
pub enum ItemData {
  Bibliography(BibliographicData)
  Note
  Attachment
  Annotation
  Unknown
}

///|
/// Bibliographic types in the Zotero 10.0.11 global schema.
fn classify(kind : String, fields : Map[String, Json]) -> ItemData raise {
  match kind {
    "note" => Note
    "attachment" => Attachment
    "annotation" => Annotation
    "artwork"
    | "audioRecording"
    | "bill"
    | "blogPost"
    | "book"
    | "bookSection"
    | "case"
    | "computerProgram"
    | "conferencePaper"
    | "dataset"
    | "dictionaryEntry"
    | "document"
    | "email"
    | "encyclopediaArticle"
    | "film"
    | "forumPost"
    | "hearing"
    | "instantMessage"
    | "interview"
    | "journalArticle"
    | "letter"
    | "magazineArticle"
    | "manuscript"
    | "map"
    | "newspaperArticle"
    | "patent"
    | "podcast"
    | "preprint"
    | "presentation"
    | "radioBroadcast"
    | "report"
    | "standard"
    | "statute"
    | "thesis"
    | "tvBroadcast"
    | "videoRecording"
    | "webpage" => Bibliography(bibliography(fields))
    _ => Unknown
  }
}

///|
fn bibliography(fields : Map[String, Json]) -> BibliographicData raise {
  fn text(key : String) -> String raise {
    match fields.get(key) {
      Some(String(value)) => value
      None => ""
      _ => fail("invalid text")
    }
  }
  fn entries(key : String) -> Array[Json] raise {
    match fields.get(key) {
      Some(Array(values)) => values
      None => []
      _ => fail("invalid list")
    }
  }
  let creators = entries("creators").map(creator => {
    guard creator is Object(c) &&
      c.get("creatorType") is Some(String(role)) &&
      !role.trim().is_empty() else {
      fail("missing creator role")
    }
    match (c.get("name"), c.get("firstName"), c.get("lastName")) {
      (Some(String(name)), None, None) => Institution(role, name)
      (None, Some(String(first)), Some(String(last))) =>
        Person(role, first, last)
      (None, None, Some(String(last))) => Person(role, "", last)
      _ => fail("invalid creator")
    }
  })
  let tags = entries("tags").map(tag => {
    match tag {
      { "tag": String(name), .. } => name
      _ => fail("invalid tag")
    }
  })
  let collections = entries("collections").map(value => {
    guard value is String(key) else { fail("invalid collection") }
    CollectionKey(ItemKey::parse(key).0)
  })
  let doi = text("DOI")
  {
    title: text("title"),
    date: text("date"),
    doi: if doi.is_empty() {
      None
    } else {
      Some(doi)
    },
    url: text("url"),
    abstract_note: text("abstractNote"),
    creators,
    tags,
    collections,
  }
}
