// Each process owns one desktop client. The SDK binds the shared library to its first account.
package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"io"
	"log"
	"os"
	"regexp"
	"strings"

	op "github.com/1password/onepassword-sdk-go"
)

type request struct {
	Action  string `json:"action"`
	Account string `json:"account"`
	Vault   string `json:"vault"`
	Item    string `json:"item"`
	Field   string `json:"field"`
}

type summary struct {
	ID        string   `json:"id"`
	Title     string   `json:"title"`
	Vault     string   `json:"vault"`
	VaultName string   `json:"vaultName"`
	Login     bool     `json:"login"`
	Username  string   `json:"username,omitempty"`
	Hosts     []string `json:"hosts"`
	Updated   int64    `json:"updated,omitempty"`
}

var validID = regexp.MustCompile(`^[A-Za-z0-9]{26}$`)
var errField = errors.New("invalid field")

func appendSummaries(rows []summary, vault op.VaultOverview, items []op.ItemOverview) []summary {
	for _, item := range items {
		login := item.Category == op.ItemCategoryLogin
		if item.State != op.ItemStateActive || (!login && item.Category != op.ItemCategoryPassword) ||
			item.VaultID != vault.ID || !validID.MatchString(item.ID) {
			continue
		}
		row := summary{ID: item.ID, Title: item.Title, Vault: vault.ID, VaultName: vault.Title,
			Login: login, Hosts: websiteHosts(item.Websites)}
		if row.Hosts == nil {
			row.Hosts = []string{}
		}
		if !item.UpdatedAt.IsZero() {
			row.Updated = item.UpdatedAt.Unix()
		}
		rows = append(rows, row)
	}
	return rows
}

// Only resolve usernames. Fetching full login items here would expose passwords and OTP seeds.
func usernames(ctx context.Context, api op.SecretsAPI, rows []summary) error {
	refs := make([]string, 0, len(rows))
	indexes := make(map[string]int)
	for i, r := range rows {
		if r.Login {
			ref := "op://" + r.Vault + "/" + r.ID + "/username"
			refs = append(refs, ref)
			indexes[ref] = i
		}
	}
	if len(refs) == 0 {
		return nil
	}
	result, err := api.ResolveAll(ctx, refs)
	if err != nil {
		return err
	}
	for ref, res := range result.IndividualResponses {
		i, ok := indexes[ref]
		if ok && res.Error == nil && res.Content != nil && res.Content.VaultID == rows[i].Vault && res.Content.ItemID == rows[i].ID {
			rows[i].Username = res.Content.Secret
		}
	}
	return nil
}

func handle(ctx context.Context, c *op.Client, q request) (any, error) {
	if q.Action == "list" {
		details := true
		vaults, err := c.Vaults().List(ctx, op.VaultListParams{DecryptDetails: &details})
		if err != nil {
			return nil, err
		}
		rows := []summary{}
		for _, v := range vaults {
			if !validID.MatchString(v.ID) {
				return nil, errors.New("invalid vault")
			}
			items, err := c.Items().List(ctx, v.ID)
			if err != nil {
				return nil, err
			}
			rows = appendSummaries(rows, v, items)
		}
		if err := usernames(ctx, c.Secrets(), rows); err != nil {
			return nil, err
		}
		return rows, nil
	}
	if !validID.MatchString(q.Vault) || !validID.MatchString(q.Item) {
		return nil, errField
	}
	switch q.Action {
	case "fields", "website", "read", "otp":
		item, err := c.Items().Get(ctx, q.Vault, q.Item)
		if err != nil {
			return nil, err
		}
		if item.ID != q.Item || item.VaultID != q.Vault ||
			(item.Category != op.ItemCategoryLogin && item.Category != op.ItemCategoryPassword) {
			return nil, errField
		}
		return itemValue(item, q.Action, q.Field)
	}
	return nil, errField
}

// Never forward raw diagnostics, which may contain private account and item data.
func errorCode(err error) string {
	if errors.Is(err, errField) {
		return "field"
	}
	s := strings.ToLower(err.Error())
	switch {
	case strings.Contains(s, "cancel"), strings.Contains(s, "denied"), strings.Contains(s, "reject"):
		return "denied"
	case strings.Contains(s, "timeout"), strings.Contains(s, "network"), strings.Contains(s, "offline"), strings.Contains(s, "timed out"):
		return "network"
	default:
		return "sdk"
	}
}

func main() {
	log.SetOutput(io.Discard)
	in := bufio.NewScanner(os.Stdin)
	out := json.NewEncoder(os.Stdout)
	ctx := context.Background()
	var client *op.Client
	var account string
	for in.Scan() {
		var q request
		if json.Unmarshal(in.Bytes(), &q) != nil || q.Account == "" || len(q.Account) > 256 || (client != nil && q.Account != account) {
			return
		}
		var err error
		if client == nil {
			account = q.Account
			client, err = op.NewClient(ctx, op.WithDesktopAppIntegration(account), op.WithIntegrationInfo("Lumen", os.Getenv("LUMEN_VERSION")))
		}
		var result any
		if err == nil {
			result, err = handle(ctx, client, q)
		}
		if err != nil {
			result = map[string]string{"error": errorCode(err)}
		}
		if out.Encode(result) != nil || (err != nil && !errors.Is(err, errField)) {
			return
		}
	}
}
