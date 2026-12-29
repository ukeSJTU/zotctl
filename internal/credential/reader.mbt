///|
struct Reader {
  read : (String) -> Bytes
}

///|
pub fn reader(read : (String) -> Bytes) -> Reader {
  { read, }
}

///|
pub fn Reader::load(self : Reader, id : String) -> Bytes {
  (self.read)(id)
}
