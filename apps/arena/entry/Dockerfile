# The framework is built from its source, with the version of the Odin compiler that it pins.
FROM debian:trixie-slim AS build
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates clang curl git lld llvm-dev make openssl xz-utils
ARG SOURCE=https://github.com/noppakorn-11417/runik.git
# This is release v0.1.1. It is written as its commit, because a tag can move.
ARG COMMIT=put here by ./make
WORKDIR /runik
RUN git init -q . && git fetch -q --depth 1 "$SOURCE" "$COMMIT" && git -c advice.detachedHead=false checkout -q FETCH_HEAD
RUN ./setup
# The framework has this app among its examples. Only the files next to this Dockerfile are used.
RUN rm -r apps/arena
COPY . apps/arena/
RUN ./release arena

FROM debian:trixie-slim
RUN apt-get update && apt-get install -y --no-install-recommends libpq5 libssl3t64 && rm -rf /var/lib/apt/lists/*
COPY --from=build /runik/build/arena_release /server
COPY serve.sh /serve.sh
EXPOSE 8080 8081
CMD ["/serve.sh"]
