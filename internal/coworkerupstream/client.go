package coworkerupstream

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"time"
)

// Client 是经过 CPA 访问 credit-manager 的唯一出站入口。用户密钥按请求注入、
// 绝不持久化；日志与错误只允许出现脱敏后的形态，因为密钥泄漏面一旦进入日志
// 或 URL 就无法收回。
// 该边界由 DL-004（用户密钥只在内存 TTL store）与 DL-007（管理密钥只在服务端）共同定义。
type Client struct {
	baseURL    string
	adminKey   string
	timeout    time.Duration
	tlsSkip    bool
	httpClient *http.Client
	// pseudonyms labels upstream accounts; nil refuses account listing.
	pseudonyms *Pseudonymizer
}

// WithPseudonymizer installs the per-install key that labels upstream accounts.
func (c *Client) WithPseudonymizer(pseudonyms *Pseudonymizer) *Client {
	c.pseudonyms = pseudonyms
	return c
}

func NewClient(baseURL, adminKey string, timeout time.Duration, tlsSkipVerify bool) *Client {
	return &Client{
		baseURL:  strings.TrimRight(strings.TrimSpace(baseURL), "/"),
		adminKey: adminKey,
		timeout:  timeout,
		tlsSkip:  tlsSkipVerify,
		httpClient: &http.Client{
			Timeout: timeout,
			// 上游必须是已配置的固定出口：跟随重定向会把服务端管理密钥或用户密钥
			// 送到未审计的地址，因此任何 3xx 都按契约变化处理而非自动跟随。
			CheckRedirect: func(*http.Request, []*http.Request) error {
				return http.ErrUseLastResponse
			},
		},
	}
}

// managementURL 组装 /v0/management/credit-manager/ 下的路径；密钥只进
// Authorization 头，永远不进 URL 查询串。
func (c *Client) managementURL(path string) string {
	return c.baseURL + "/v0/management/" + path
}

func (c *Client) resourceURL(path string) string {
	return c.baseURL + "/v0/resource/plugins/credit-manager/" + path
}

// doAdmin 携带管理密钥调用 management API。
func (c *Client) doAdmin(ctx context.Context, method, path string, query url.Values, body []byte) ([]byte, int, error) {
	return c.do(ctx, method, c.managementURL(path), query, body, c.adminKey)
}

// ForwardAdminWrite 把管理端写操作原文转发到 credit-manager 管理路径；Keeper
// 不解释定价写语义，因为 credit-manager 是唯一的定价权威。
func (c *Client) ForwardAdminWrite(ctx context.Context, path string, body []byte) ([]byte, int, error) {
	return c.doAdmin(ctx, http.MethodPost, path, url.Values{}, body)
}

// doWithUserKey 携带单次请求的用户密钥；调用方负责密钥只在内存 TTL 内存活。
func (c *Client) doWithUserKey(ctx context.Context, method, url string, query url.Values, body []byte, userKey string) ([]byte, int, error) {
	return c.do(ctx, method, url, query, body, userKey)
}

func (c *Client) do(ctx context.Context, method, rawURL string, query url.Values, body []byte, bearer string) ([]byte, int, error) {
	if len(query) > 0 {
		rawURL += "?" + query.Encode()
	}
	var reader io.Reader
	if body != nil {
		reader = bytes.NewReader(body)
	}
	req, err := http.NewRequestWithContext(ctx, method, rawURL, reader)
	if err != nil {
		return nil, 0, fmt.Errorf("build upstream request: %w", err)
	}
	// Bearer 只进头部；错误信息绝不回传 URL 或密钥材料。
	req.Header.Set("Authorization", "Bearer "+bearer)
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	req.Header.Set("Accept", "application/json")
	resp, err := c.httpClient.Do(req)
	if err != nil {
		return nil, 0, fmt.Errorf("upstream request failed: %w", err)
	}
	defer resp.Body.Close()
	payload, err := io.ReadAll(io.LimitReader(resp.Body, 4<<20))
	if err != nil {
		return nil, resp.StatusCode, fmt.Errorf("read upstream response: %w", err)
	}
	return payload, resp.StatusCode, nil
}

// decodeAllowlist decodes only the typed fields declared on out. Additive
// upstream fields are ignored so independently released compatible plugins keep
// working; they cannot escape because every caller projects the decoded typed
// struct and never re-serializes the raw payload. Wrong-typed or non-JSON
// bodies, and trailing data after the first value, still fail the call.
func decodeAllowlist(body []byte, out any) error {
	decoder := json.NewDecoder(bytes.NewReader(body))
	if err := decoder.Decode(out); err != nil {
		return fmt.Errorf("upstream response shape drifted: %w", err)
	}
	if _, err := decoder.Token(); err != io.EOF {
		return fmt.Errorf("upstream response shape drifted: trailing data after JSON value")
	}
	return nil
}
