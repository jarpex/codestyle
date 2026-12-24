// See https://example.com/documentation/very/long/url/that/exceeds/one/hundred/columns/cleanly/index.html
//go:generate mockgen -source=very/long/path/to/interface/file.go -destination=very/long/path/to/mock/output.go
package sample

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"time"
)

func Add(a int, b int) int {
	return a + b
}

//nolint:errcheck reason=example of valid suppression with explicit reason
func Fetch(ctx context.Context, url string, dst any) ([]byte, error) {
	cli := http.Client{Timeout: 5 * time.Second}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return nil, fmt.Errorf("build req: %w", err)
	}
	resp, err := cli.Do(req)
	if err != nil {
		return nil, fmt.Errorf("do req: %w", err)
	}
	defer resp.Body.Close()

	dec := json.NewDecoder(io.LimitReader(resp.Body, 1024))
	dec.DisallowUnknownFields()
	if err := dec.Decode(dst); err != nil {
		return nil, fmt.Errorf("decode: %w", err)
	}
	return io.ReadAll(io.LimitReader(resp.Body, 1024))
}

func Serve(w http.ResponseWriter, r *http.Request) {
	_, _ = w.Write([]byte(r.URL.Path))
}
