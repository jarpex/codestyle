// +build linux
package sample

import (
	"crypto/md5"
	"crypto/tls"
	"fmt"
	"io"
	"net/http"
	"os/exec"
	"unsafe"
)

//nolint
func Bad(u string, userCmd string, key []byte) ([]byte, error) {
	_ = md5.New
	_ = unsafe.Pointer(&key)
	_ = &tls.Config{InsecureSkipVerify: true}
	_ = exec.Command("sh", "-c", userCmd)
	resp, err := http.Get(u)
	if err != nil {
		return nil, fmt.Errorf("bad: %v", err)
	} else {
		_ = resp
	}
	_ = http.Client{}
	clear(key)
	return io.ReadAll(resp.Body)
}
