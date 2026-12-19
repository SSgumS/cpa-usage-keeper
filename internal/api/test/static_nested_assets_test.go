package test

import (
	"net/http"
	"net/http/httptest"
	"testing"

	keeperapi "cpa-usage-keeper/internal/api"
)

const nestedAssetIndexHTML = `<html><head><script>window.__APP_BASE_PATH__ = "__APP_BASE_PATH__";</script><script src="./assets/index-abc.js"></script></head><body>app</body></html>`

func TestNestedStaticAssetsResolveUnderRootAndPrefixedRouters(t *testing.T) {
	staticFS := testStaticFS(t, map[string]string{
		"index.html":          nestedAssetIndexHTML,
		"assets/index-abc.js": "console.log('bundle')",
	})

	for _, tc := range []struct {
		name     string
		basePath string
		path     string
		status   int
		contains string
	}{
		{"root direct link asset", "", "/coworker/models/assets/index-abc.js", http.StatusOK, "console.log('bundle')"},
		{"root relative asset from nested route", "", "/coworker/assets/index-abc.js", http.StatusOK, "console.log('bundle')"},
		{"root deep relative asset", "", "/coworker/usage/models/assets/index-abc.js", http.StatusOK, "console.log('bundle')"},
		{"prefixed nested asset", "/cpa", "/cpa/coworker/models/assets/index-abc.js", http.StatusOK, "console.log('bundle')"},
		{"prefixed relative asset from nested route", "/cpa", "/cpa/coworker/assets/index-abc.js", http.StatusOK, "console.log('bundle')"},
		{"prefixed root asset", "/cpa", "/cpa/assets/index-abc.js", http.StatusOK, "console.log('bundle')"},
		{"missing nested asset is not html", "", "/coworker/assets/missing.js", http.StatusNotFound, ""},
		{"prefixed nested route still serves shell", "/cpa", "/cpa/coworker/models", http.StatusOK, `window.__APP_BASE_PATH__ = "/cpa";`},
		{"nested asset outside prefix is not served", "/cpa", "/coworker/assets/index-abc.js", http.StatusNotFound, ""},
		{"api under nested asset segment stays api", "", "/api/v1/coworker/assets/index-abc.js", http.StatusNotFound, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			router := keeperapi.NewRouter(staticFS, nil, nil, nil, keeperapi.AuthConfig{BasePath: tc.basePath}, nil, tc.basePath)
			resp := httptest.NewRecorder()
			router.ServeHTTP(resp, httptest.NewRequest(http.MethodGet, tc.path, nil))
			if resp.Code != tc.status {
				t.Fatalf("status = %d, want %d, body=%s", resp.Code, tc.status, resp.Body.String())
			}
			if tc.contains != "" && !contains(resp.Body.String(), tc.contains) {
				t.Fatalf("body %q does not contain %q", resp.Body.String(), tc.contains)
			}
			if tc.status == http.StatusOK && contains(tc.path, "/assets/") && contains(resp.Body.String(), "<html>") {
				t.Fatal("asset request must not return the SPA shell")
			}
		})
	}
}

func TestNestedStaticAssetsCarryImmutableCacheHeaders(t *testing.T) {
	staticFS := testStaticFS(t, map[string]string{
		"index.html":          nestedAssetIndexHTML,
		"assets/index-abc.js": "console.log('bundle')",
	})
	router := keeperapi.NewRouter(staticFS, nil, nil, nil, keeperapi.AuthConfig{BasePath: "/cpa"}, nil, "/cpa")

	resp := httptest.NewRecorder()
	router.ServeHTTP(resp, httptest.NewRequest(http.MethodGet, "/cpa/coworker/models/assets/index-abc.js", nil))

	if got := resp.Header().Get("Cache-Control"); got != "public, max-age=31536000, immutable" {
		t.Fatalf("Cache-Control = %q", got)
	}
}

func TestStartupShellServesNestedAssetsBeforeReady(t *testing.T) {
	staticFS := testStaticFS(t, map[string]string{
		"index.html":          nestedAssetIndexHTML,
		"assets/index-abc.js": "console.log('bundle')",
	})
	shell := keeperapi.NewStartupShell(staticFS, keeperapi.AuthConfig{BasePath: "/cpa"}, "/cpa")

	for _, tc := range []struct {
		path     string
		status   int
		contains string
	}{
		{"/cpa/coworker/models/assets/index-abc.js", http.StatusOK, "console.log('bundle')"},
		{"/cpa/coworker/models", http.StatusOK, `window.__APP_BASE_PATH__ = "/cpa";`},
	} {
		resp := httptest.NewRecorder()
		shell.ServeHTTP(resp, httptest.NewRequest(http.MethodGet, tc.path, nil))
		if resp.Code != tc.status || !contains(resp.Body.String(), tc.contains) {
			t.Fatalf("%s: status=%d body=%s", tc.path, resp.Code, resp.Body.String())
		}
	}
}
