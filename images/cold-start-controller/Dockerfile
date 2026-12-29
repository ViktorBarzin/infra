# Cold-start controller (spec 014, ADR-0068). Built and pushed by
# .github/workflows/build-cold-start-controller.yml (ADR-0002); Renovate
# moves the digest-pinned FROM lines.
FROM golang:1.26@sha256:32e4116251cf38ec753a68834050bf4c973d3fd6678ffc02a0d932d1bcd4b0f3 AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY *.go ./
RUN CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -ldflags="-s -w" -o /cold-start-controller .

FROM gcr.io/distroless/static:nonroot@sha256:8ce6dd87e9823c5b48dcfb2c8604714ccb351ce59607327bcc4957448da279b5
COPY --from=build /cold-start-controller /cold-start-controller
USER nonroot:nonroot
EXPOSE 9464
ENTRYPOINT ["/cold-start-controller"]
