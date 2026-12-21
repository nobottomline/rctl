FROM --platform=$BUILDPLATFORM node:25-bookworm-slim@sha256:81db02c4b671288a03915da9534dbd54f96d0e7c24d80ccc54f5b36b2e684370 AS admin

WORKDIR /src/relay/web-admin
COPY relay/web-admin/package*.json ./
RUN npm ci
COPY relay/web-admin/ ./
RUN npm run build

FROM --platform=$BUILDPLATFORM golang:1.26.12-bookworm@sha256:3b99e9aac875be108f84977411858dff8155b1ee26f154a4c025139f7b3353ff AS build

ARG TARGETOS
ARG TARGETARCH
ARG VERSION=dev
ARG COMMIT=unknown

WORKDIR /src
COPY relay/go.mod relay/go.sum* ./
RUN go mod download
COPY relay/ .
COPY --from=admin /src/relay/internal/relay/webdist ./internal/relay/webdist
RUN CGO_ENABLED=0 GOOS="${TARGETOS:-linux}" GOARCH="${TARGETARCH:-$(go env GOARCH)}" go build -trimpath \
    -ldflags="-s -w -X github.com/nobottomline/rctl/relay/internal/relay.Version=${VERSION}" \
    -o /out/rctl-relay ./cmd/rctl-relay
RUN mkdir -p /out/data

FROM --platform=$BUILDPLATFORM node:25-bookworm-slim@sha256:81db02c4b671288a03915da9534dbd54f96d0e7c24d80ccc54f5b36b2e684370 AS web

WORKDIR /src/web
COPY web/package*.json ./
RUN npm ci
COPY web/ ./
COPY control /src/control
COPY protocol/version.json /src/protocol/version.json
RUN npm run build

FROM gcr.io/distroless/static-debian12:nonroot@sha256:afa5c872c891853ca7fcf1f12c3edb23f7eeef36189728842dd51042ff57f7ab

ARG VERSION=dev
ARG COMMIT=unknown
LABEL org.opencontainers.image.source="https://github.com/nobottomline/rctl" \
      org.opencontainers.image.version="${VERSION}" \
      org.opencontainers.image.revision="${COMMIT}" \
      org.opencontainers.image.licenses="Apache-2.0"

COPY --from=build /out/rctl-relay /usr/local/bin/rctl-relay
COPY --from=build --chown=nonroot:nonroot /out/data /data
COPY --from=web --chown=nonroot:nonroot /src/web/dist /app/web
VOLUME ["/data"]
EXPOSE 8080
ENTRYPOINT ["/usr/local/bin/rctl-relay"]
