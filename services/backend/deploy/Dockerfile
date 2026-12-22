FROM rust:1.100.1-trixie@sha256:df62ac7989cb1de3fe91497ed50fdb5148534baafcb75bdabef0a5f7b965f7a2 AS build
WORKDIR /src
COPY . .
RUN cargo build --manifest-path services/backend/Cargo.toml --release --locked

FROM python:3.14-slim-trixie@sha256:f184ac0582d6fbb935f7398493e0e2dc0a378afb0ee0ce9fe9cf42529e419f76
COPY --from=build /src/services/backend/target/release/agentty-backend /usr/local/bin/agentty-backend
COPY services/backend/deploy/entrypoint /usr/local/bin/agentty-entrypoint
USER 65534:65534
ENTRYPOINT ["/usr/local/bin/agentty-entrypoint"]
