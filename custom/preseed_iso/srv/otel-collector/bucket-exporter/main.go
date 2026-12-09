package main

import (
	"context"
	"log/slog"
	"net/http"
	"os"
	"strconv"
	"time"

	"github.com/minio/madmin-go/v3"
	"github.com/minio/minio-go/v7/pkg/credentials"
	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/promhttp"
)

// 補 RustFS 沒有透過 OTLP 送出的指標（bucket 數、各 bucket 物件數）——RustFS 的 OTLP
// metrics 只有 rustfs_capacity_current_bytes（全叢集已用容量），細項資料只能透過 admin
// API 查，見官方文件說明。這裡用 madmin-go（MinIO 的 admin SDK）呼叫 DataUsageInfo，
// 因為 RustFS 的 admin API 在 /minio/admin/v3 這個路徑上特別維持跟 MinIO wire-compatible
// 的回傳格式（camelCase 欄位），讓既有工具不用改就能用；RustFS 自己的 /rustfs/admin/v3
// 路徑回的是 snake_case，madmin-go 解不動。madmin.New 預設打的就是 /minio/admin/v3。
var (
	bucketTotal = prometheus.NewGauge(prometheus.GaugeOpts{
		Name: "rustfs_bucket_total",
		Help: "目前 RustFS 上的 bucket 數量",
	})
	bucketObjectsTotal = prometheus.NewGaugeVec(prometheus.GaugeOpts{
		Name: "rustfs_bucket_objects_total",
		Help: "RustFS 各 bucket 的物件數量",
	}, []string{"bucket"})
)

func init() {
	prometheus.MustRegister(bucketTotal, bucketObjectsTotal)
}

func main() {
	endpoint := getenv("RUSTFS_ENDPOINT", "rustfs-svc.rustfs.svc.cluster.local:9000")
	accessKey := os.Getenv("RUSTFS_ACCESS_KEY")
	secretKey := os.Getenv("RUSTFS_SECRET_KEY")

	pollSeconds, err := strconv.Atoi(getenv("POLL_INTERVAL_SECONDS", "60"))
	if err != nil {
		slog.Error("invalid POLL_INTERVAL_SECONDS", "err", err)
		os.Exit(1)
	}

	adminClient, err := madmin.NewWithOptions(endpoint, &madmin.Options{
		Creds:  credentials.NewStaticV4(accessKey, secretKey, ""),
		Secure: false,
	})
	if err != nil {
		slog.Error("failed to create rustfs admin client", "err", err)
		os.Exit(1)
	}

	go pollLoop(adminClient, time.Duration(pollSeconds)*time.Second)

	http.Handle("/metrics", promhttp.Handler())
	http.HandleFunc("/health", func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusOK)
	})

	slog.Info("rustfs-bucket-exporter listening", "addr", ":9100")
	if err := http.ListenAndServe(":9100", nil); err != nil {
		slog.Error("http server failed", "err", err)
		os.Exit(1)
	}
}

func pollLoop(adminClient *madmin.AdminClient, interval time.Duration) {
	ticker := time.NewTicker(interval)
	defer ticker.Stop()

	doRefresh := func() {
		if err := refresh(adminClient); err != nil {
			slog.Error("refresh rustfs data usage info failed", "err", err)
		}
	}

	doRefresh()
	for range ticker.C {
		doRefresh()
	}
}

func refresh(adminClient *madmin.AdminClient) error {
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()

	info, err := adminClient.DataUsageInfo(ctx)
	if err != nil {
		return err
	}

	bucketTotal.Set(float64(info.BucketsCount))
	bucketObjectsTotal.Reset()
	for bucket, usage := range info.BucketsUsage {
		bucketObjectsTotal.WithLabelValues(bucket).Set(float64(usage.ObjectsCount))
	}
	return nil
}

func getenv(key, fallback string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return fallback
}
