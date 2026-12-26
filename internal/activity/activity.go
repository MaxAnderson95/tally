// Package activity sums what one machine's OpenCode recorded, by local day.
package activity

import (
	"context"
	"encoding/json"
	"log/slog"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/MaxAnderson95/tally/api"
	"github.com/MaxAnderson95/tally/internal/opencode"
	"github.com/MaxAnderson95/tally/internal/store"
)

const (
	days          = 30
	cacheFor      = time.Minute
	pricesFor     = 24 * time.Hour
	pricesRetry   = 15 * time.Minute
	pricesCatalog = "https://models.dev/api.json"
)

var providers = []string{"anthropic", "openai", "opencode-go", "opencode", "xai"}

// Reader answers from a fresh scan or one at most a minute old. It works only
// when asked, so an idle server costs nothing.
type Reader struct {
	Database   string
	PricesPath string
	HTTP       *http.Client
	Log        *slog.Logger
	Now        func() time.Time

	mu        sync.Mutex
	last      *api.Activity
	prices    *prices
	pricesTry time.Time
}

type prices struct {
	ReadAt time.Time                   `json:"readAt"`
	Models map[string]map[string]rates `json:"models"` // by provider, then model
}

// rates are USD per million tokens. A nil rate is unknown, not free.
type rates struct {
	Input      *float64 `json:"input"`
	Output     *float64 `json:"output"`
	Reasoning  *float64 `json:"reasoning"`
	CacheRead  *float64 `json:"cache_read"`
	CacheWrite *float64 `json:"cache_write"`
	Tiers      []tier   `json:"tiers,omitempty"`
}

type tier struct {
	rates
	Tier struct {
		Type string  `json:"type"`
		Size float64 `json:"size"`
	} `json:"tier"`
}

func (r *Reader) Read(ctx context.Context) (api.Activity, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	now := r.Now()
	if r.last != nil && now.Sub(r.last.ScannedAt) < cacheFor {
		return *r.last, nil
	}
	r.refreshPrices(ctx, now)

	year, month, day := now.Date()
	start := time.Date(year, month, day-days+1, 0, 0, 0, 0, now.Location())
	result := api.Activity{ScannedAt: now, Timezone: timezone(now), Days: make([]api.ActivityDay, days)}
	index := map[string]int{}
	for i := range result.Days {
		date := time.Date(year, month, day-days+1+i, 0, 0, 0, 0, now.Location()).Format(time.DateOnly)
		result.Days[i] = api.ActivityDay{Date: date, Entries: []api.ActivityEntry{}}
		index[date] = i
	}
	if r.prices != nil {
		result.PricesAt = &r.prices.ReadAt
	}
	err := opencode.ReadRequests(ctx, r.Database, start, now, func(q opencode.Request) {
		i, ok := index[q.At.In(now.Location()).Format(time.DateOnly)]
		if !ok || !slices.Contains(providers, q.Provider) {
			return
		}
		entries := &result.Days[i].Entries
		j := slices.IndexFunc(*entries, func(e api.ActivityEntry) bool { return e.Provider == q.Provider && e.Model == q.Model })
		if j < 0 {
			j = len(*entries)
			*entries = append(*entries, api.ActivityEntry{Provider: q.Provider, Model: q.Model})
		}
		e := &(*entries)[j]
		e.Requests++
		cost, priced := r.price(q)
		if !priced {
			e.UnpricedRequests++
		}
		e.EstimatedCost += cost
		if t := q.Tokens; t != nil {
			e.Tokens.Input += t.Input
			e.Tokens.Output += t.Output
			e.Tokens.Reasoning += t.Reasoning
			e.Tokens.CacheRead += t.CacheRead
			e.Tokens.CacheWrite += t.CacheWrite
		}
	})
	if err != nil {
		return api.Activity{}, err
	}
	for _, day := range result.Days {
		slices.SortFunc(day.Entries, func(a, b api.ActivityEntry) int {
			return strings.Compare(a.Provider+"\x00"+a.Model, b.Provider+"\x00"+b.Model)
		})
	}
	r.last = &result
	return result, nil
}

// price needs every rate the request used, so a partly known cost never looks
// complete.
func (r *Reader) price(q opencode.Request) (float64, bool) {
	if q.Tokens == nil || r.prices == nil {
		return 0, false
	}
	rate, ok := r.prices.Models[q.Provider][q.Model]
	if !ok {
		return 0, false
	}
	t := *q.Tokens
	for _, long := range rate.Tiers {
		if long.Tier.Type == "context" && t.Input+t.CacheRead+t.CacheWrite > long.Tier.Size {
			rate = long.rates
			break
		}
	}
	if rate.Reasoning == nil {
		rate.Reasoning = rate.Output
	}
	total := 0.0
	for _, part := range []struct {
		tokens float64
		rate   *float64
	}{{t.Input, rate.Input}, {t.Output, rate.Output}, {t.Reasoning, rate.Reasoning}, {t.CacheRead, rate.CacheRead}, {t.CacheWrite, rate.CacheWrite}} {
		if part.tokens == 0 {
			continue
		}
		if part.tokens < 0 || part.rate == nil {
			return 0, false
		}
		total += part.tokens * *part.rate / 1e6
	}
	return total, true
}

// refreshPrices keeps the last good catalog when models.dev cannot be read.
func (r *Reader) refreshPrices(ctx context.Context, now time.Time) {
	if r.prices == nil {
		var saved prices
		if err := store.Read(r.PricesPath, &saved); err == nil && saved.Models != nil {
			r.prices = &saved
		}
	}
	if r.prices != nil && now.Sub(r.prices.ReadAt) < pricesFor || now.Sub(r.pricesTry) < pricesRetry {
		return
	}
	r.pricesTry = now
	fresh, err := fetchPrices(ctx, r.HTTP)
	if err != nil {
		r.Log.Warn("API prices not updated", "error", err)
		return
	}
	r.prices = &prices{ReadAt: now, Models: fresh}
	if err := store.Write(r.PricesPath, r.prices); err != nil {
		r.Log.Warn("API prices not saved", "error", err)
	}
}

func fetchPrices(ctx context.Context, client *http.Client) (map[string]map[string]rates, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, pricesCatalog, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("User-Agent", "tally")
	resp, err := client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	var catalog map[string]struct {
		Models map[string]struct {
			Cost *rates `json:"cost"`
		} `json:"models"`
	}
	if resp.StatusCode != http.StatusOK {
		return nil, &api.Fault{Code: "prices_unavailable", Message: "models.dev returned " + resp.Status}
	}
	if err := json.NewDecoder(resp.Body).Decode(&catalog); err != nil {
		return nil, err
	}
	models := map[string]map[string]rates{}
	for _, provider := range providers {
		models[provider] = map[string]rates{}
		for id, model := range catalog[provider].Models {
			if model.Cost != nil {
				models[provider][id] = *model.Cost
			}
		}
	}
	return models, nil
}

// timezone returns the IANA name when the system reveals it, because
// time.Local only calls itself "Local".
func timezone(now time.Time) string {
	if name := now.Location().String(); name != "Local" {
		return name
	}
	if target, err := filepath.EvalSymlinks("/etc/localtime"); err == nil && os.Getenv("TZ") == "" {
		if _, name, ok := strings.Cut(target, "zoneinfo/"); ok {
			return name
		}
	}
	name, _ := now.Zone()
	return name
}
