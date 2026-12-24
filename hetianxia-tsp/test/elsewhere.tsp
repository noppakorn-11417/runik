import "hetianxia-tsp";

namespace Elsewhere;

scalar Weight extends int32;

enum Mood {
  calm,
}

@Hetianxia.table("strangers")
model Stranger {
  id: Hetianxia.Id;
}
