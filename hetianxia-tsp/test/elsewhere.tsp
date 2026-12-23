import "hetianxia-tsp";

namespace Elsewhere;

enum Mood {
  calm,
}

@Hetianxia.table("strangers")
model Stranger {
  id: Hetianxia.Id;
}
