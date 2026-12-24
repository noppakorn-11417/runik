# The framework is built from its source, with the version of the Odin compiler that it pins.
FROM debian:trixie-slim AS build
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates clang curl git lld llvm-dev make openssl xz-utils
ARG SOURCE=https://github.com/noppakorn-11417/runik.git
ARG COMMIT=put here by ./make
WORKDIR /runik
RUN git init -q . && git fetch -q --depth 1 "$SOURCE" "$COMMIT" && git -c advice.detachedHead=false checkout -q FETCH_HEAD
RUN ./setup
# The framework has this app among its examples. Only the files next to this Dockerfile are used.
RUN rm -r arena
COPY . arena/
RUN ./release arena

FROM debian:trixie-slim
RUN apt-get update && apt-get install -y --no-install-recommends libpq5 && rm -rf /var/lib/apt/lists/*
COPY --from=build /runik/build/arena_release /server
EXPOSE 8080
CMD ["sh", "-c", "DATABASE_CONNECTIONS=$DATABASE_MAX_CONN exec /server serve 8080"]
