///|
test "AnnotationDraft rejects invalid, empty, non-object and duplicate-key positions offline" {
  let parent = @zotctl.ItemKey::parse("FILE2345")
  for
    position in [
      "{", "null", "[]", "{}", "{\"x\":1,\"x\":2}", "{\"x\":{\"y\":1,\"y\":2}}",
    ] {
    let failure = try {
      ignore(
        @zotctl.AnnotationDraft::new(
          parent,
          Highlight,
          position~,
          sort_index="00001|000002|00003",
          color="#a1b2c3",
        ),
      )
      None
    } catch {
      @zotctl.ClientError(failure) => Some(failure.reason)
    }
    assert_true(failure is Some(InputError))
  }
  ignore(
    @zotctl.AnnotationDraft::new(
      parent,
      Highlight,
      position=" {\"pageIndex\":0} ",
      sort_index="00001|000002|00003",
      color="#a1b2c3",
    ),
  )
}

///|
test "AnnotationDraft accepts only exact lowercase RGB colors" {
  let parent = @zotctl.ItemKey::parse("FILE2345")
  for
    color in ["#A1b2c3", "a1b2c3", " #a1b2c3", "#a1b2c3 ", "#a1b2c", "#a1b2cg"] {
    let error = try {
      ignore(
        @zotctl.AnnotationDraft::new(
          parent,
          Highlight,
          position="{\"pageIndex\":0}",
          sort_index="00000|000000|00000",
          color~,
        ),
      )
      None
    } catch {
      @zotctl.ClientError(failure) => Some(failure.reason)
    }
    assert_true(error is Some(InputError))
  }
}

///|
test "AnnotationDraft rejects sort indices matching none of the supported file formats offline" {
  let parent = @zotctl.ItemKey::parse("FILE2345")
  for
    sort_index in [
      "", "123456", "123456789", "１２３４５６７", "12345/12345678", "12345|123456|1234",
    ] {
    let error = try {
      ignore(
        @zotctl.AnnotationDraft::new(
          parent,
          Highlight,
          position="{\"pageIndex\":0}",
          sort_index~,
          color="#ffd400",
        ),
      )
      None
    } catch {
      @zotctl.ClientError(failure) => Some(failure.reason)
    }
    assert_true(error is Some(InputError))
  }
}

///|
test "AnnotationDraft rejects a selected-text field on non-text-selection types offline" {
  let parent = @zotctl.ItemKey::parse("FILE2345")
  let kinds : Array[@zotctl.AnnotationType] = [StickyNote, FreeText, Image, Ink]
  for kind in kinds {
    let error = try {
      ignore(
        @zotctl.AnnotationDraft::new(
          parent,
          kind,
          position="{\"pageIndex\":0}",
          sort_index="00000|000000|00000",
          color="#ffd400",
          selected_text="selection",
        ),
      )
      None
    } catch {
      @zotctl.ClientError(failure) => Some(failure.reason)
    }
    assert_true(error is Some(InputError))
  }
}

///|
test "AnnotationDraft rejects NUL in any optional annotation text offline" {
  let parent = @zotctl.ItemKey::parse("FILE2345")
  for field in ["selected_text", "comment", "page_label", "author_name"] {
    let bad = "inside\u0000text"
    let error = try {
      ignore(
        @zotctl.AnnotationDraft::new(
          parent,
          Highlight,
          position="{\"pageIndex\":0}",
          sort_index="00000|000000|00000",
          color="#ffd400",
          selected_text?=if field == "selected_text" { Some(bad) } else { None },
          comment?=if field == "comment" { Some(bad) } else { None },
          page_label?=if field == "page_label" { Some(bad) } else { None },
          author_name?=if field == "author_name" { Some(bad) } else { None },
        ),
      )
      None
    } catch {
      @zotctl.ClientError(failure) => Some(failure.reason)
    }
    assert_true(error is Some(InputError))
  }
}

///|
test "AnnotationEdit::new rejects an empty edit but accepts explicit clearing" {
  let error = try {
    ignore(@zotctl.AnnotationEdit::new())
    None
  } catch {
    @zotctl.ClientError(failure) => Some(failure.reason)
  }
  assert_true(error is Some(InputError))
  ignore(@zotctl.AnnotationEdit::new(comment=""))
}
