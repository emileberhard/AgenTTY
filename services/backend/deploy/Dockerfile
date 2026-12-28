FROM rust:1.97.0-trixie@sha256:b92b8c8574f8f3b207fcb0912fb3e2de4041580b5934d90312d53938c9a038a9 AS build
WORKDIR /src
COPY . .
RUN cargo build --manifest-path services/backend/Cargo.toml --release --locked

FROM python:3.15-slim-trixie@sha256:0f67aa500f18586fe4e9bb124c4431661e28e5254fddab76027fc8b8fc751b8a
COPY --from=build /src/services/backend/target/release/agentty-backend /usr/local/bin/agentty-backend
COPY services/backend/deploy/entrypoint /usr/local/bin/agentty-entrypoint
USER 65534:65534
ENTRYPOINT ["/usr/local/bin/agentty-entrypoint"]
