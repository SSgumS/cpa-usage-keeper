package coworkerupstream

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"strings"
)

// FetchRoutingStrategy reads the Credit Manager auth routing strategy with the
// admin key. Failures use fixed messages so no upstream detail is logged.
func (c *Client) FetchRoutingStrategy(ctx context.Context) (string, error) {
	payload, status, err := c.doAdmin(ctx, http.MethodGet, "credit-manager/auth-quotas/routing", url.Values{}, nil)
	if err != nil {
		return "", errors.New("routing strategy unavailable")
	}
	if status != http.StatusOK {
		return "", fmt.Errorf("routing strategy upstream status %d", status)
	}
	var decoded struct {
		Strategy string `json:"strategy"`
	}
	if err := decodeAllowlist(payload, &decoded); err != nil {
		return "", errors.New("routing strategy shape drifted")
	}
	strategy := strings.ToLower(strings.TrimSpace(decoded.Strategy))
	if strategy == "" {
		return "", errors.New("routing strategy missing")
	}
	return strategy, nil
}
