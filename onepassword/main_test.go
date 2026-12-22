package main

import (
	"context"
	"errors"
	op "github.com/1password/onepassword-sdk-go"
	"strings"
	"testing"
)

type usernameFixture struct {
	op.SecretsAPI
	refs []string
}

func (fixture *usernameFixture) ResolveAll(_ context.Context, refs []string) (op.ResolveAllResponse, error) {
	fixture.refs = refs
	results := map[string]op.Response[op.ResolvedReference, op.ResolveReferenceError]{}
	for i, ref := range refs {
		parts := strings.Split(ref, "/")
		content := op.ResolvedReference{VaultID: parts[2], ItemID: parts[3], Secret: "user"}
		if i != 0 {
			content.VaultID = "elsewhere"
		}
		results[ref] = op.Response[op.ResolvedReference, op.ResolveReferenceError]{Content: &content}
	}
	return op.ResolveAllResponse{IndividualResponses: results}, nil
}

func TestSummaries(t *testing.T) {
	vault := op.VaultOverview{ID: strings.Repeat("v", 26), Title: "Test"}
	login := op.ItemOverview{ID: strings.Repeat("a", 26), VaultID: vault.ID, Category: op.ItemCategoryLogin, State: op.ItemStateActive, Websites: []op.Website{{URL: "https://example.org/private?query=hidden"}}}
	next, password, archived, invalid, foreign := login, login, login, login, login
	next.ID = strings.Repeat("b", 26)
	password.ID = strings.Repeat("p", 26)
	password.Category = op.ItemCategoryPassword
	archived.State = op.ItemStateArchived
	invalid.ID = "../example"
	foreign.VaultID = strings.Repeat("w", 26)
	rows := appendSummaries(nil, vault, []op.ItemOverview{login, password, archived, invalid, foreign, next})
	if len(rows) != 3 || !rows[0].Login || rows[1].Login || rows[0].Hosts[0] != "example.org" {
		t.Fatal("invalid summary")
	}
	fixture := &usernameFixture{}
	if err := usernames(context.Background(), fixture, rows); err != nil {
		t.Fatal(err)
	}
	if len(fixture.refs) != 2 || fixture.refs[0] != "op://"+vault.ID+"/"+login.ID+"/username" || fixture.refs[1] != "op://"+vault.ID+"/"+next.ID+"/username" {
		t.Fatal("unexpected reference")
	}
	if rows[0].Username != "user" || rows[1].Username != "" || rows[2].Username != "" {
		t.Fatal("username assigned to wrong item")
	}
}

func TestNoRawErrors(t *testing.T) {
	for _, tc := range []struct{ msg, code string }{{"cancelled: private", "denied"}, {"network failure: private", "network"}, {"private", "sdk"}} {
		if errorCode(errors.New(tc.msg)) != tc.code {
			t.Fatal("diagnostic leaked")
		}
	}
}
