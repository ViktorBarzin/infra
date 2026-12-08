FROM golang:1.21-alpine@sha256:2414035b086e3c42b99654c8b26e6f5b1b1598080d65fd03c7f499552ff4dc94 AS builder

WORKDIR /app
COPY go.mod ./
COPY main.go ./
COPY static/ ./static/

RUN go build -o excalidraw-library .

FROM alpine:latest@sha256:69447917796609cfd4bc55d0e4989e311549510ca3c5ee4eb768e25dce5f78bc

RUN apk --no-cache add ca-certificates

WORKDIR /app
COPY --from=builder /app/excalidraw-library .

ENV DATA_DIR=/data
ENV PORT=8080

EXPOSE 8080

CMD ["./excalidraw-library"]
