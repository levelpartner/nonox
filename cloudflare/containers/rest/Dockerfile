# PostgREST's image is a static build with no CA bundle, so libpq cannot
# verify a managed Postgres certificate (PlanetScale, sslmode=verify-full).
# Same binary, plus Alpine's CA bundle; REST_DB_URL points sslrootcert at it.
FROM alpine:3.22 AS certs
RUN apk add --no-cache ca-certificates

FROM docker.io/postgrest/postgrest:v16.8
COPY --from=certs /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
