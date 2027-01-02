package rclonebridge

import (
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/rclone/rclone/fs"
	"github.com/rclone/rclone/fs/config"
	"github.com/rclone/rclone/fs/config/configfile"
	"github.com/rclone/rclone/fs/rc/jobs"
)

func TestURLCopy(t *testing.T) {
	dst := t.TempDir()
	t.Setenv("RCLONE_CONFIG", filepath.Join(dst, "rclone.conf"))
	if _, err := fs.Find("drime"); err != nil {
		t.Fatal("Drime not registered")
	}
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Query().Get("sig") != "private+query" {
			http.Error(w, "invalid signature", http.StatusForbidden)
			return
		}
		if r.URL.Path == "/missing" {
			http.Error(w, "private+query", http.StatusNotFound)
			return
		}
		w.Header().Set("Content-Disposition", "attachment; filename=other.txt")
		_, _ = io.WriteString(w, "original bytes")
	}))
	defer server.Close()
	run := func(source string) string {
		t.Helper()
		input, _ := json.Marshal(map[string]string{"fs": dst, "remote": "cloud/dossier/test.txt", "url": source + "?sig=private%2Bquery"})
		res := RPC("bridge/copyurl", string(input))
		var job struct {
			ID int64 `json:"jobid"`
		}
		if res.Status != 200 || json.Unmarshal([]byte(res.Output), &job) != nil || job.ID < 1 {
			t.Fatal("failed to enqueue")
		}
		done := make(chan struct{})
		if _, err := jobs.OnFinish(job.ID, func() { close(done) }); err != nil {
			t.Fatal(err)
		}
		select {
		case <-done:
		case <-time.After(10 * time.Second):
			t.Fatal("timeout")
		}
		body, _ := json.Marshal(map[string]int64{"jobid": job.ID})
		result := RPC("job/status", string(body))
		var status struct {
			Finished, Success bool
			Error             string
		}
		if result.Status != 200 || json.Unmarshal([]byte(result.Output), &status) != nil || !status.Finished ||
			strings.Contains(result.Output, "private") || status.Success != (status.Error == "") {
			t.Fatal("invalid job status or leaked link")
		}
		return status.Error
	}
	if got := run(server.URL + "/missing"); got != "copyurl: transfer failed" {
		t.Fatal(got)
	}
	if got := run(server.URL + "/file"); got != "" {
		t.Fatal(got)
	}
	name := filepath.Join(dst, "cloud/dossier/test.txt")
	if b, err := os.ReadFile(name); err != nil || string(b) != "original bytes" {
		t.Fatal("incorrect destination")
	}
	if err := os.WriteFile(name, []byte("protected"), 0600); err != nil {
		t.Fatal(err)
	}
	if got := run(server.URL + "/file"); got != "copyurl: file exists" {
		t.Fatal(got)
	}
	if b, err := os.ReadFile(name); err != nil || string(b) != "protected" {
		t.Fatal("overwrote destination")
	}
}

func TestURLCopyRejectsInvalidInput(t *testing.T) {
	for _, pair := range [][2]string{
		{"file:///some/path", "file"}, {"https://a:b@example.org", "file"}, {"https://example.org", "../bad"},
		{"https://example.org", "/absolute"}, {"https://example.org", "dir/../other"}, {"http://", "file"},
	} {
		body, _ := json.Marshal(map[string]string{"fs": "test:", "url": pair[0], "remote": pair[1]})
		if startURLCopy(string(body)).Status != 400 {
			t.Fatal("accepted invalid input")
		}
	}
}

type fakeTransport func(*http.Request) (*http.Response, error)

func (f fakeTransport) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func TestPCloudCodeExchange(t *testing.T) {
	if pcloudClient == nil || pcloudClient.ClientID != "DnONSzyJXpm" {
		t.Fatal("pCloud client not available")
	}
	for _, host := range []string{"api.pcloud.com", "eapi.pcloud.com"} {
		body, _ := json.Marshal(map[string]string{"code": "example-code", "hostname": host})
		res := pcloudExchange(string(body), fakeTransport(func(r *http.Request) (*http.Response, error) {
			if r.URL.String() != "https://"+host+"/oauth2_token" || r.Method != "POST" || r.FormValue("code") != "example-code" ||
				r.FormValue("client_id") != pcloudClient.ClientID || r.FormValue("client_secret") == "" || r.FormValue("redirect_uri") != "" {
				t.Fatal("invalid exchange request")
			}
			return &http.Response{StatusCode: 200, Header: http.Header{"Content-Type": {"application/json"}},
				Body: io.NopCloser(strings.NewReader("{\"result\":0,\"access_token\":\"test-access\",\"token_type\":\"bearer\"}"))}, nil
		}))
		if res.Status != 200 || !strings.Contains(res.Output, "test-access") || strings.Contains(res.Output, "example-code") {
			t.Fatal("unexpected token result")
		}
	}
}
func TestPCloudFailureDoesNotExposeCode(t *testing.T) {
	for _, host := range []string{"api.pcloud.com", "api.pcloud.com.example.org"} {
		body, _ := json.Marshal(map[string]string{"code": "private", "hostname": host})
		res := pcloudExchange(string(body), fakeTransport(func(r *http.Request) (*http.Response, error) {
			if host != "api.pcloud.com" {
				t.Fatal("unexpected request")
			}
			return &http.Response{StatusCode: 400, Body: io.NopCloser(strings.NewReader("private"))}, nil
		}))
		if res.Status == 200 || strings.Contains(res.Output, "private") {
			t.Fatal("unsafe error")
		}
	}
}

func TestPCloudWizardConfiguration(t *testing.T) {
	prev := config.GetConfigPath()
	defer config.SetConfigPath(prev)
	filename := filepath.Join(t.TempDir(), "rclone.conf")
	if err := config.SetConfigPath(filename); err != nil {
		t.Fatal(err)
	}
	configfile.Install()
	defer configfile.Install()
	token := "{\"access_token\":\"demo-token\",\"token_type\":\"bearer\"}"
	call := func(method string, params map[string]string, opt map[string]any) map[string]any {
		t.Helper()
		body, _ := json.Marshal(map[string]any{"name": "pcloudtest", "type": "pcloud", "parameters": params, "opt": opt})
		res := RPC(method, string(body))
		var out map[string]any
		if res.Status != 200 || json.Unmarshal([]byte(res.Output), &out) != nil || out["Error"] != "" && out["Error"] != nil {
			t.Fatalf("unexpected %s result: %s", method, res.Output)
		}
		return out
	}
	result := call("config/create", map[string]string{"token": token, "hostname": "eapi.pcloud.com"}, map[string]any{"nonInteractive": true})
	if option, ok := result["Option"].(map[string]any); ok {
		if option["Name"] != "config_refresh_token" {
			t.Fatal("unexpected OAuth question")
		}
		result = call("config/update", map[string]string{}, map[string]any{"nonInteractive": true, "continue": true, "state": result["State"], "result": "false"})
	}
	if result["Option"] != nil || result["State"] != nil && result["State"] != "" {
		t.Fatal("unexpected OAuth continuation")
	}
	conf, err := os.ReadFile(filename)
	if err != nil || !strings.Contains(string(conf), "hostname = eapi.pcloud.com") || !strings.Contains(string(conf), "token = "+token) {
		t.Fatal("region and token must be preserved in the configuration")
	}
}
