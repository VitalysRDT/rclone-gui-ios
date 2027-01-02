package rclonebridge

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/url"
	"path"
	"strings"
	"time"

	"github.com/rclone/rclone/fs"
	"github.com/rclone/rclone/fs/config/configmap"
	"github.com/rclone/rclone/fs/operations"
	"github.com/rclone/rclone/fs/rc"
	"github.com/rclone/rclone/fs/rc/jobs"
	"github.com/rclone/rclone/lib/oauthutil"
	"golang.org/x/oauth2"
)

// Read the bundled provider's client once, before any remote can change its
// regional endpoint. Never send client credentials back across the bridge.
var pcloudClient = func() *oauth2.Config {
	ri, err := fs.Find("pcloud")
	if err != nil || ri.Config == nil {
		return nil
	}
	out, err := ri.Config(context.Background(), "", configmap.Simple{"hostname": "api.pcloud.com"}, fs.ConfigIn{})
	if err != nil || out == nil {
		return nil
	}
	opt, ok := out.OAuth.(*oauthutil.Options)
	if !ok || opt.OAuth2Config == nil {
		return nil
	}
	client := opt.OAuth2Config.MakeOauth2Config()
	client.RedirectURL = "" // pCloud displays the code when redirect_uri is omitted.
	client.Endpoint.AuthStyle = oauth2.AuthStyleInParams
	return client
}()

func pcloudExchange(input string, transport http.RoundTripper) *RPCResult {
	var in struct{ Code, Hostname string }
	failure := &RPCResult{Status: 400, Output: "pCloud authorization failed"}
	if json.Unmarshal([]byte(input), &in) != nil || pcloudClient == nil ||
		(in.Hostname != "api.pcloud.com" && in.Hostname != "eapi.pcloud.com") ||
		in.Code == "" || len(in.Code) > 2048 || strings.ContainsAny(in.Code, " \t\r\n") {
		return failure
	}
	client := *pcloudClient
	client.Endpoint.TokenURL = "https://" + in.Hostname + "/oauth2_token"
	httpClient := &http.Client{
		Timeout:       30 * time.Second,
		Transport:     transport,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
	ctx := context.WithValue(context.Background(), oauth2.HTTPClient, httpClient)
	token, err := client.Exchange(ctx, in.Code)
	if err != nil || token.AccessToken == "" {
		return failure // OAuth errors can include the request or response body.
	}
	out, err := json.Marshal(token)
	if err != nil {
		return failure
	}
	return &RPCResult{Status: 200, Output: string(out)}
}

// Keep signed URLs out of librclone's parameter traces, RPC error echoes
// and job history. Use the same async jobs, cancellation, stats and CopyURL
// implementation as operations/copyurl, with an explicit destination only.
func startURLCopy(input string) *RPCResult {
	var in struct{ Fs, Remote, URL string }
	failure := &RPCResult{Status: 400, Output: "Invalid URL transfer"}
	if json.Unmarshal([]byte(input), &in) != nil || in.Fs == "" || in.Remote == "" ||
		path.IsAbs(in.Remote) || path.Clean(in.Remote) != in.Remote ||
		in.Remote == "." || in.Remote == ".." || strings.HasPrefix(in.Remote, "../") {
		return failure
	}
	u, err := url.Parse(in.URL)
	if err != nil || u.Hostname() == "" || (u.Scheme != "https" && u.Scheme != "http") || u.User != nil {
		return failure
	}
	_, result, err := jobs.NewJob(context.Background(), func(ctx context.Context, _ rc.Params) (rc.Params, error) {
		f, err := rc.GetFs(ctx, rc.Params{"fs": in.Fs})
		if err != nil {
			return nil, errors.New("copyurl: destination unavailable")
		}
		// Upstream noClobber alone also proceeds on lookup errors.
		_, err = f.NewObject(ctx, in.Remote)
		if err == nil || errors.Is(err, fs.ErrorIsDir) {
			return nil, errors.New("copyurl: file exists")
		}
		if !errors.Is(err, fs.ErrorObjectNotFound) {
			return nil, errors.New("copyurl: destination unavailable")
		}
		_, err = operations.CopyURL(ctx, f, in.Remote, in.URL, false, false, true)
		if err != nil {
			return nil, errors.New("copyurl: transfer failed")
		}
		return nil, nil
	}, rc.Params{"_async": true})
	if err != nil {
		return failure
	}
	out, err := json.Marshal(result)
	if err != nil {
		return failure
	}
	return &RPCResult{Status: 200, Output: string(out)}
}
