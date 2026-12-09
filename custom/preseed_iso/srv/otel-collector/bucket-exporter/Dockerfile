# 原始碼複製自 /var/projects/lg-laravel/services/rustfs-bucket-exporter——
# k3s 時代的同一支 exporter，這裡是這個 VM（otel-collector rootless 使用者
# 自己 podman build 出來的本地 image，不經過任何外部 registry，見
# otel-collector-install.yml 開頭的完整說明）第一次用到的版本，日後若原始
# 專案有更新，要手動同步過來，沒有共用機制。
ARG GOLANG_IMAGE=docker.io/library/golang:alpine@sha256:f1ddd9fe14fffc091dd98cb4bfa999f32c5fc77d2f2305ea9f0e2595c5437c14
ARG STATIC_IMAGE=gcr.io/distroless/static-debian12
FROM ${GOLANG_IMAGE} AS builder

WORKDIR /build

COPY go.mod go.sum ./
RUN go mod download

COPY . .
RUN CGO_ENABLED=0 GOOS=linux go build -mod=mod -o /app/rustfs-bucket-exporter .

FROM ${STATIC_IMAGE}

COPY --from=builder /app/rustfs-bucket-exporter /rustfs-bucket-exporter

EXPOSE 9100

ENTRYPOINT ["/rustfs-bucket-exporter"]
