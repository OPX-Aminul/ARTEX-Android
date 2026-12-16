package agent

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"strings"
	"time"

	"github.com/Autumn-27/artex/egress"
	"github.com/Autumn-27/artex/intercept"
	"github.com/Autumn-27/artex/sandbox"
	actool "github.com/Autumn-27/norma/tool"
)

// withWebFetch returns tools plus the WebFetch tool of an agent session. Every
// agent kind builds WebFetch here, one tool per run, so that its configuration
// can depend on the run: every redirect hop goes through the target gate
// (intercept.RedirectCheck), and every connection through the pinned dialer
// (intercept.PinnedDialer), on the client that uses proxy and on the direct
// retry client alike. ctx is the context of the run: when it carries a target
// scope the dialer never connects without one, and when that scope's gate is
// on the direct retry is turned off for the run, since it would leave without
// the proxy. The tool is added after the session's own tools, where agentcore
// adds it, so the tool list keeps its order. caCert is the recording proxy's
// CA, trusted to verify the HTTPS it re-signs. Each call goes through the shared
// egress governor (see governedFetch). tools is not modified.
// In ARTEX_SANDBOX=required mode each redirect hop is first checked against the
// task's egress policy (sandboxRedirectCheck): through a proxy the sandbox
// dialer only sees the proxy. When that proxy is the recording proxy
// (SandboxProxyHop) the dialer opens it without the egress check.
func withWebFetch(ctx context.Context, tools []actool.CoreTool, proxy, caCert string) []actool.CoreTool {
	scope, scoped := intercept.TargetScopeFromContext(ctx)
	gated := scoped && scope.Enabled != nil && scope.Enabled()
	dialer := intercept.PinnedDialer("WebFetch", scoped)
	disableDirect := gated
	checkRedirect := intercept.RedirectCheck("WebFetch")
	var policyFn func(context.Context) *sandbox.EgressPolicy
	if SandboxRequired() {
		policyFn = func(callCtx context.Context) *sandbox.EgressPolicy {
			if _, ok := SandboxRunInfoFromContext(callCtx); ok {
				return SandboxEgressPolicy(callCtx)
			}
			return SandboxEgressPolicy(ctx)
		}
		dialer = sandboxScopeDialContextDynamic("WebFetch", policyFn, SandboxProxyHop(proxy), dialer)
		checkRedirect = sandboxRedirectCheckDynamic(policyFn, checkRedirect)
		disableDirect = true
	}
	webFetch := actool.NewWebFetch(actool.WebFetchConfig{Proxy: proxy, CACert: caCert, CheckRedirect: checkRedirect,
		DialContext: dialer, DisableDirectRetry: disableDirect})
	// Norma's WebFetch refuses static-asset URLs (.js, .css, .json is allowed,
	// source maps). On Android there is no browser and no Node, so the API client
	// or JS bundle found in a page is often the only way to discover endpoints
	// and request payloads. Fetch those URLs here with the same proxy, CA,
	// redirect check and pinned dialer, and let page fetches stay on Norma.
	webFetch = staticAssetFetch{CoreTool: webFetch, client: newStaticAssetClient(proxy, caCert, dialer, checkRedirect)}
	var wrapped actool.CoreTool = governedFetch{webFetch}
	if SandboxRequired() {
		wrapped = &sandboxScopeWebFetchTool{CoreTool: wrapped, policyFn: policyFn}
	}
	return append(tools[:len(tools):len(tools)], wrapped)
}

// egressGovernor resolves the governor of a WebFetch call, once per call so a
// changed noise profile applies to the next call; a test may pin it.
var egressGovernor = egress.Current

// governedFetch runs each WebFetch call as one send under the egress governor
// (off by default; then the call runs unchanged). Under a noise profile it
// paces the call by the rate, jitter and concurrency of the URL's host, and
// nothing else: WebFetch calls are neither coalesced nor cached, since each
// tool carries its own proxy and redirect and dial gate (see egress.Do).
// Norma owns the HTTP client, so redirect hops are not paced separately and a
// 429/503 is not retried.
type governedFetch struct {
	actool.CoreTool
}

func (f governedFetch) Call(ctx context.Context, input json.RawMessage, tc *actool.ToolContext) (actool.Result, error) {
	var in struct {
		URL string `json:"url"`
	}
	if json.Unmarshal(input, &in) != nil {
		return f.CoreTool.Call(ctx, input, tc)
	}
	u, err := url.Parse(in.URL)
	if err != nil || u.Host == "" {
		return f.CoreTool.Call(ctx, input, tc) // the tool reports the bad URL
	}
	return egress.Do(egressGovernor(), ctx, u, func() (actool.Result, error) {
		return f.CoreTool.Call(ctx, input, tc)
	})
}

// NewWebFetchTool builds a WebFetch tool configured for ctx (including
// ARTEX_SANDBOX=required scope enforcement when SandboxRequired() is true).
func NewWebFetchTool(ctx context.Context, proxy, caCert string) actool.CoreTool {
	tools := withWebFetch(ctx, nil, proxy, caCert)
	return tools[len(tools)-1]
}

// staticAssetExts are URL extensions that norma's WebFetch refuses. The Android
// wrapper fetches them as raw text (JavaScript bundles, styles, source maps).
var staticAssetExts = map[string]bool{
	".js": true, ".mjs": true, ".cjs": true, ".css": true, ".map": true,
	".png": true, ".jpg": true, ".jpeg": true, ".gif": true, ".svg": true,
	".webp": true, ".avif": true, ".ico": true, ".bmp": true,
	".woff": true, ".woff2": true, ".ttf": true, ".otf": true, ".eot": true,
	".wasm": true, ".mp4": true, ".webm": true, ".mp3": true, ".wav": true, ".ogg": true,
}

func staticAssetExt(rawURL string) string {
	path := rawURL
	if u, err := url.Parse(rawURL); err == nil {
		path = u.Path
	}
	if i := strings.LastIndexByte(path, '/'); i >= 0 {
		path = path[i+1:]
	}
	dot := strings.LastIndexByte(path, '.')
	if dot < 0 {
		return ""
	}
	if ext := strings.ToLower(path[dot:]); staticAssetExts[ext] {
		return ext
	}
	return ""
}

const maxStaticAssetFetchBytes = 2 << 20

// staticAssetFetch delegates ordinary fetches to norma's WebFetch and answers
// static-asset URLs (which norma rejects) with a bounded raw-text GET.
type staticAssetFetch struct {
	actool.CoreTool
	client *http.Client
}

func (t staticAssetFetch) Description() string {
	return "Fetches an HTTP(S) page, API response, or a text asset (including JavaScript, JSON, CSS and source maps) and returns it. HTML is converted to Markdown; other text is returned as-is. Set `extract=true` for HTML to list comments, scripts, endpoints, forms and meta tags. Large responses may be truncated. This makes an external network request."
}

func (t staticAssetFetch) InputSchema() map[string]any {
	return map[string]any{
		"type": "object",
		"properties": map[string]any{
			"url":     map[string]any{"type": "string", "description": "The absolute http(s) URL to fetch, including .js/.css/API URLs."},
			"extract": map[string]any{"type": "boolean", "description": "For HTML: append a RECON section preserving comments, scripts, endpoints, forms and meta tags."},
		},
		"required": []any{"url"},
	}
}

func (t staticAssetFetch) Call(ctx context.Context, input json.RawMessage, tc *actool.ToolContext) (actool.Result, error) {
	var in struct {
		URL string `json:"url"`
	}
	if json.Unmarshal(input, &in) != nil || strings.TrimSpace(in.URL) == "" || staticAssetExt(in.URL) == "" {
		return t.CoreTool.Call(ctx, input, tc)
	}
	if !strings.HasPrefix(in.URL, "http://") && !strings.HasPrefix(in.URL, "https://") {
		return actool.Errorf("Error: url must start with http:// or https://"), nil
	}
	cctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(cctx, http.MethodGet, in.URL, nil)
	if err != nil {
		return actool.Errorf("Error: " + err.Error()), nil
	}
	req.Header.Set("user-agent", "norma/0.4")
	resp, err := t.client.Do(req)
	if err != nil {
		return actool.Errorf("Error fetching URL: " + err.Error()), nil
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(resp.Body, maxStaticAssetFetchBytes))
	header := fmt.Sprintf("[%d %s] %s\n", resp.StatusCode, http.StatusText(resp.StatusCode), in.URL)
	out := header + strings.TrimSpace(string(body))
	if len(out) > 50000 {
		out = out[:50000] + "\n[truncated]"
	}
	if tc != nil {
		out = actool.Capture(tc, out)
	}
	return actool.Text(out), nil
}

// newStaticAssetClient builds the HTTP client for static-asset fetches with the
// same proxy, CA trust, redirect check and pinned dialer as WebFetch.
func newStaticAssetClient(proxy, caCert string, dial func(ctx context.Context, network, addr string) (net.Conn, error), checkRedirect func(*http.Request, []*http.Request) error) *http.Client {
	tr := &http.Transport{DialContext: dial, DisableKeepAlives: dial != nil}
	if proxy != "" {
		raw := proxy
		if !strings.Contains(raw, "://") {
			raw = "http://" + raw
		}
		if pu, err := url.Parse(raw); err == nil {
			tr.Proxy = http.ProxyURL(pu)
		}
	}
	if caCert != "" {
		if pem, err := os.ReadFile(caCert); err == nil {
			pool, _ := x509.SystemCertPool()
			if pool == nil {
				pool = x509.NewCertPool()
			}
			if pool.AppendCertsFromPEM(pem) {
				tr.TLSClientConfig = &tls.Config{RootCAs: pool}
			}
		}
	}
	return &http.Client{Transport: tr, CheckRedirect: checkRedirect}
}
