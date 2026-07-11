FROM --platform=$BUILDPLATFORM golang:alpine AS builder

ARG TARGETOS=linux
ARG TARGETARCH

ENV GO111MODULE=on \
    CGO_ENABLED=0 \
    GOOS=${TARGETOS} \
    GOARCH=${TARGETARCH}

RUN apk add git

WORKDIR /build

# Download dependency
COPY . .
RUN go mod download


# Build for the target platform (e.g. linux/amd64 on Vultr)
RUN go build -o main .

WORKDIR /dist

RUN cp /build/main .

# Final image must match the VPS arch (linux/amd64 on Vultr)
FROM --platform=$TARGETPLATFORM scratch

COPY --from=builder /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/
COPY --from=builder /dist/main /

ENTRYPOINT ["/main", "run"]
