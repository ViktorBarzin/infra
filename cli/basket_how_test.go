package main

import (
	"strings"
	"testing"
)

// Grocery price questions reach basket's agent API and MCP, the app that
// collects daily UK and Bulgarian grocery prices.
func TestHowRoutesGroceryPricesToBasket(t *testing.T) {
	for _, task := range []string{
		"cheapest chain for milk in London",
		"which supermarket is cheapest for dairy this week",
		"UK grocery prices",
		"Bulgarian grocery prices in Sofia",
		"price index for dairy",
		"how much is bread at Lidl",
		"compare Tesco and Sainsbury's prices",
	} {
		if got := topUse(task); !strings.Contains(got, "basket.viktorbarzin.me/api") {
			t.Errorf("homelab how %q: top hit %q, want basket's agent API", task, got)
		}
	}
}

// Watching one product's price for a drop stays with homelab deals.
func TestHowKeepsPriceWatchesOnDeals(t *testing.T) {
	for _, task := range []string{
		"watch the price of this amazon product",
		"tell me when this drops in price",
		"black friday deals",
		"price alert for a monitor",
	} {
		if got := topUse(task); !strings.Contains(got, "homelab deals") {
			t.Errorf("homelab how %q: top hit %q, want homelab deals", task, got)
		}
	}
}
