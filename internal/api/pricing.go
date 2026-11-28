package api

import (
	"io"
	"net/http"

	"cpa-usage-keeper/internal/coworkerupstream"
	"cpa-usage-keeper/internal/service"
	"github.com/gin-gonic/gin"
)

// registerPricingRoutes 在 coworker 安装中把定价写操作代理到 credit-manager。
// 本地落库保存被拒绝，因为 Keeper 不是定价权威：一旦本地与 credit-manager 分叉，
// 有效快照 revision 与管理员预期就会漂移。写成功后重新读取 revision，让管理端
// 立即感知指纹变化。
// (ref: DL-005)
func registerPricingRoutes(router gin.IRoutes, pricingProvider service.PricingProvider, upstream PricingWriteProxy) {
	if upstream == nil {
		// incumbent 安装沿用既有本地定价权威路由：模型配置、同步契约与重算
		// 全部保持原注册行为，coworker 功能不得回归 incumbent 管理面板。
		registerCompletePricingRoutes(router, pricingProvider)
		registerPricingSyncContractRoutes(router, pricingProvider)
		registerPricingRecalculationRoutes(router, pricingProvider)
		return
	}
	router.POST("/pricing/rules", proxyPricingWrite(upstream, "credit-manager/pricing"))
	router.POST("/pricing/rules/enabled", proxyPricingWrite(upstream, "credit-manager/pricing/enabled"))
	router.POST("/pricing/rules/delete", proxyPricingWrite(upstream, "credit-manager/pricing/delete"))
}

// PricingWriteProxy 由 coworkerupstream 实现：转发请求体并随后重读 revision。
type PricingWriteProxy interface {
	ForwardPricingWrite(ctx *gin.Context, path string, body []byte) (status int, payload []byte, err error)
	RereadRevision(ctx *gin.Context) (string, error)
}

func proxyPricingWrite(upstream PricingWriteProxy, path string) gin.HandlerFunc {
	return func(c *gin.Context) {
		body, err := io.ReadAll(c.Request.Body)
		if err != nil {
			c.JSON(http.StatusBadRequest, gin.H{"error": "invalid body"})
			return
		}
		status, payload, err := upstream.ForwardPricingWrite(c, path, body)
		if err != nil {
			c.JSON(http.StatusBadGateway, gin.H{"error": "pricing upstream unavailable"})
			return
		}
		if status >= 200 && status < 300 {
			// 写后重读 revision：管理面板据此提示快照刷新节奏，也验证写已生效。
			if _, err := upstream.RereadRevision(c); err != nil {
				c.JSON(http.StatusBadGateway, gin.H{"error": "pricing revision reread failed"})
				return
			}
		}
		c.Data(status, "application/json", payload)
	}
}

func rejectLocalPricingWrite(c *gin.Context) {
	c.JSON(http.StatusServiceUnavailable, gin.H{"error": "pricing writes require credit-manager upstream; local-only saves are forbidden"})
}

// upstreamPricingWriteProxy 把 PricingWriteProxy 适配到 coworkerupstream.Client；
// 接口签名里的 gin.Context 只取请求上下文，传输细节全部留在 upstream 包。
type upstreamPricingWriteProxy struct {
	client *coworkerupstream.Client
}

func (p upstreamPricingWriteProxy) ForwardPricingWrite(ctx *gin.Context, path string, body []byte) (int, []byte, error) {
	payload, status, err := p.client.ForwardAdminWrite(ctx.Request.Context(), path, body)
	return status, payload, err
}

// RereadRevision 用空 pair 集合重读有效定价：契约允许空输入只返回 revision。
func (p upstreamPricingWriteProxy) RereadRevision(ctx *gin.Context) (string, error) {
	response, err := p.client.FetchEffectivePricing(ctx.Request.Context(), nil)
	if err != nil {
		return "", err
	}
	return response.Revision, nil
}
