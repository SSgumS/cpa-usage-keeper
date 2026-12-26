package api

import (
	"context"
	"fmt"
	"net/http"
	"strings"

	"cpa-usage-keeper/internal/coworkerupstream"
	"cpa-usage-keeper/internal/cpa/dto/models"
	"cpa-usage-keeper/internal/service"
	"github.com/gin-gonic/gin"
	"github.com/sirupsen/logrus"
)

// 模型广场只呈现 CPA 当前目录，不混入价格候选中的历史已用模型。
// 复用现有客户端的密钥读取及超时配置；不向浏览器转发原始响应或上游错误。
func registerModelsRoutes(router gin.IRoutes, provider service.ModelsFetcher) {
	router.GET("/models", func(c *gin.Context) {
		setNoStoreHeaders(c)
		data, ok := fetchModelCatalog(c, provider)
		if !ok {
			return
		}
		c.JSON(http.StatusOK, models.ModelsResponse{Object: "list", Data: data})
	})
}

// registerCoworkerModelsRoutes 只读暴露 CPA 目录，并附带 credit-manager 对目录配对的有效价格。
// 价格仅来自目录配对，不读取任何用户的用量历史，也不暴露规则 ID、许可或修订号。
func registerCoworkerModelsRoutes(router gin.IRoutes, provider service.ModelsFetcher, upstream *coworkerupstream.Client) {
	router.GET("/models", pricedModelsHandler(provider, upstream, true))
}

// registerCoworkerAdminModelsRoutes serves administrators of a coworker install.
// They see main's catalog, so configured provider names stay visible.
func registerCoworkerAdminModelsRoutes(router gin.IRoutes, provider service.ModelsFetcher, upstream *coworkerupstream.Client) {
	router.GET("/models", pricedModelsHandler(provider, upstream, false))
}

func pricedModelsHandler(provider service.ModelsFetcher, upstream *coworkerupstream.Client, hideOwnerNames bool) gin.HandlerFunc {
	return func(c *gin.Context) {
		setNoStoreHeaders(c)
		data, ok := fetchModelCatalog(c, provider)
		if !ok {
			return
		}
		// The price lookup needs the raw owner names; coworkers get only the projected view.
		prices := loadCatalogPrices(c.Request.Context(), upstream, data)
		if hideOwnerNames {
			labels := coworkerOwnerLabels(data)
			data, prices = coworkerCatalogView(data, labels), coworkerPricesView(prices, labels)
		}
		c.JSON(http.StatusOK, coworkerModelsResponse{Object: "list", Data: data, Prices: prices})
	}
}

// coworkerPublicOwners are the built-in owner identifiers CPA emits literally in its
// model registry and executors. Any other owner may be an operator-chosen
// compatible-provider name, which can be an account or a person, so it is never
// shown raw. Built-in type names such as "codex" are not listed: CPA never emits
// them as owned_by, so they can only be operator-chosen names.
var coworkerPublicOwners = map[string]struct{}{
	"anthropic": {}, "antigravity": {}, "cognition": {}, "copilot": {}, "deepseek": {},
	"devin": {}, "google": {}, "meta": {}, "moonshot": {}, "nvidia": {},
	"openai": {}, "xai": {}, "zhipu": {},
}

// coworkerOwnerLabels numbers each non-public owner in catalog order. The label is
// derived from position, not from the name: a hash of the name would let a coworker
// confirm a guessed name, and the name itself must not appear.
func coworkerOwnerLabels(catalog []models.ModelInfo) map[string]string {
	labels := map[string]string{}
	for _, model := range catalog {
		owner := strings.TrimSpace(model.OwnedBy)
		if owner == "" || coworkerIsPublicOwner(owner) {
			continue
		}
		if _, seen := labels[owner]; !seen {
			labels[owner] = fmt.Sprintf("%s/%d", connectedOpenAICompatibilityType, len(labels)+1)
		}
	}
	return labels
}

func coworkerIsPublicOwner(owner string) bool {
	_, public := coworkerPublicOwners[strings.ToLower(owner)]
	return public
}

func coworkerOwnedByLabel(owner string, labels map[string]string) string {
	trimmed := strings.TrimSpace(owner)
	if trimmed == "" || coworkerIsPublicOwner(trimmed) {
		return trimmed
	}
	if label, ok := labels[trimmed]; ok {
		return label
	}
	return connectedOpenAICompatibilityType
}

func coworkerCatalogView(catalog []models.ModelInfo, labels map[string]string) []models.ModelInfo {
	view := make([]models.ModelInfo, len(catalog))
	for index, model := range catalog {
		model.OwnedBy = coworkerOwnedByLabel(model.OwnedBy, labels)
		view[index] = model
	}
	return view
}

func coworkerPricesView(prices coworkerModelPrices, labels map[string]string) coworkerModelPrices {
	items := make([]coworkerModelPrice, len(prices.Items))
	for index, item := range prices.Items {
		item.Provider = coworkerOwnedByLabel(item.Provider, labels)
		items[index] = item
	}
	prices.Items = items
	return prices
}

// fetchModelCatalog 写入失败响应并返回 false，使两条路由共享同一错误形状。
func fetchModelCatalog(c *gin.Context, provider service.ModelsFetcher) ([]models.ModelInfo, bool) {
	if provider == nil {
		c.JSON(http.StatusServiceUnavailable, gin.H{"error": "model catalog is unavailable", "code": "models_unavailable"})
		return nil, false
	}
	result, err := provider.FetchModels(c.Request.Context())
	if err != nil || result == nil {
		logrus.WithError(err).Warn("CPA model catalog unavailable")
		c.JSON(http.StatusBadGateway, gin.H{"error": "CPA model catalog is unavailable", "code": "models_unavailable"})
		return nil, false
	}
	data := result.Payload.Data
	if data == nil {
		data = []models.ModelInfo{}
	}
	return data, true
}

type coworkerModelsResponse struct {
	Object string              `json:"object"`
	Data   []models.ModelInfo  `json:"data"`
	Prices coworkerModelPrices `json:"prices"`
}

type coworkerModelPrices struct {
	State string               `json:"state"`
	Items []coworkerModelPrice `json:"items"`
}

type coworkerModelPrice struct {
	Provider string                                     `json:"provider"`
	Model    string                                     `json:"model"`
	State    string                                     `json:"state"`
	Price    *coworkerupstream.EffectivePriceDimensions `json:"price,omitempty"`
	Tiers    []coworkerupstream.EffectiveTier           `json:"tiers,omitempty"`
}

const (
	coworkerPricesStateOK          = "ok"
	coworkerPricesStateUnavailable = "unavailable"

	coworkerModelPriceStatePriced      = "priced"
	coworkerModelPriceStateFree        = "free"
	coworkerModelPriceStateUnavailable = "unavailable"
)

// catalogPriceRef 是目录中一个去重后的 provider/model 配对。credit-manager 只按 model 定价，
// provider 原样回显，因此这里直接使用目录的 owned_by（可为空），不做家族推断。
type catalogPriceRef struct {
	provider string
	model    string
}

func loadCatalogPrices(ctx context.Context, upstream *coworkerupstream.Client, catalog []models.ModelInfo) coworkerModelPrices {
	unavailable := coworkerModelPrices{State: coworkerPricesStateUnavailable, Items: []coworkerModelPrice{}}
	if upstream == nil {
		return unavailable
	}
	refs := catalogPriceRefs(catalog)
	pairs := make([]coworkerupstream.EffectivePair, 0, len(refs))
	for _, ref := range refs {
		pairs = append(pairs, coworkerupstream.EffectivePair{Provider: ref.provider, Model: ref.model})
	}
	// The backend is unknown for a catalog entry, so only the name itself is resolved.
	resolve := make([]coworkerupstream.EffectiveBackendPair, 0, len(refs))
	for _, ref := range refs {
		resolve = append(resolve, coworkerupstream.EffectiveBackendPair{Model: ref.model})
	}
	response, err := upstream.FetchPricingBatched(ctx, pairs, resolve)
	if err != nil {
		logrus.WithError(err).Warn("coworker model pricing unavailable; serving catalog without prices")
		return unavailable
	}
	effective := make(map[string]coworkerupstream.EffectiveItem, len(response.Items))
	for _, item := range response.Items {
		effective[catalogPairKey(item.Provider, item.Model)] = item
	}
	// A name without an own rule costs what its backend costs, so its own answer is no price.
	byBackend := map[string]bool{}
	for _, pair := range response.Resolved {
		switch pair.Segments[len(pair.Segments)-1].Basis {
		case coworkerupstream.BasisRequested, coworkerupstream.BasisDefault:
		default:
			byBackend[pair.Model] = true
		}
	}
	items := make([]coworkerModelPrice, 0, len(refs))
	for _, ref := range refs {
		item, found := effective[catalogPairKey(ref.provider, ref.model)]
		if !found || byBackend[strings.TrimSpace(ref.model)] {
			items = append(items, coworkerModelPrice{Provider: ref.provider, Model: ref.model, State: coworkerModelPriceStateUnavailable})
			continue
		}
		items = append(items, coworkerPriceFromEffective(ref, item))
	}
	return coworkerModelPrices{State: coworkerPricesStateOK, Items: items}
}

// coworkerPriceFromEffective 投影 credit-manager 状态：拒绝与禁用都只显示为不可用，不暴露许可或规则。
func coworkerPriceFromEffective(ref catalogPriceRef, item coworkerupstream.EffectiveItem) coworkerModelPrice {
	price := coworkerModelPrice{Provider: ref.provider, Model: ref.model}
	switch item.Status {
	case "priced", "default_priced":
		price.State = coworkerModelPriceStatePriced
		price.Price = item.Price
		price.Tiers = item.Tiers
	case "allowed_zero":
		price.State = coworkerModelPriceStateFree
		price.Price = item.Price
	default:
		price.State = coworkerModelPriceStateUnavailable
	}
	return price
}

func catalogPriceRefs(catalog []models.ModelInfo) []catalogPriceRef {
	seen := make(map[string]struct{}, len(catalog))
	refs := make([]catalogPriceRef, 0, len(catalog))
	for _, model := range catalog {
		if strings.TrimSpace(model.ID) == "" {
			continue
		}
		ref := catalogPriceRef{provider: strings.TrimSpace(model.OwnedBy), model: model.ID}
		key := catalogPairKey(ref.provider, ref.model)
		if _, duplicate := seen[key]; duplicate {
			continue
		}
		seen[key] = struct{}{}
		refs = append(refs, ref)
	}
	return refs
}

func catalogPairKey(provider, model string) string {
	return strings.TrimSpace(provider) + "\x00" + model
}
