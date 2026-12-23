import "vow-tsp";

namespace Elsewhere;

enum Mood {
  calm,
}

@Vow.table("strangers")
model Stranger {
  id: Vow.Id;
}
