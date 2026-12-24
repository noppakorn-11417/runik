import "runik-tsp";

namespace Elsewhere;

scalar Weight extends int32;

enum Mood {
  calm,
}

@Runik.table("strangers")
model Stranger {
  id: Runik.Id;
}
