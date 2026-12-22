package main

import (
	"reflect"
	"testing"

	op "github.com/1password/onepassword-sdk-go"
)

func fixtureOTP(id, code string) op.ItemField {
	details := op.NewItemFieldDetailsTypeVariantOTP(&op.OTPFieldDetails{Code: &code})
	return op.ItemField{ID: id, FieldType: op.ItemFieldTypeTOTP, Value: "private-seed", Details: &details}
}

func expectMissingField(t *testing.T, item op.Item, action, path string) {
	t.Helper()
	if value, err := itemValue(item, action, path); err != errField || value != nil {
		t.Fatalf("expected field error for %s %q", action, path)
	}
}

func TestItemFieldPaths(t *testing.T) {
	section := "section_1"
	otp := fixtureOTP("otp-2", "012345")
	otp.SectionID = &section
	item := op.Item{
		Sections: []op.ItemSection{{ID: section, Title: "附加"}},
		Notes:    "line one\nline two",
		Fields: []op.ItemField{
			{ID: "username", FieldType: op.ItemFieldTypeText, Value: "sample"},
			{ID: "password", FieldType: op.ItemFieldTypeConcealed, Value: "  test  "},
			{ID: "password", SectionID: &section, Title: "备用", FieldType: op.ItemFieldTypeConcealed, Value: "secondary"},
			{ID: "custom", Title: "自定义", FieldType: op.ItemFieldTypeText, Value: "other"},
			otp,
		},
	}
	want := []field{
		{Name: "附加 · 备用", Path: "section_1/password"},
		{Name: "自定义", Path: "custom"},
		{Name: "附加 · otp-2 · 动态验证码", Path: "section_1/otp-2?attribute=totp"},
		{Name: "备注", Path: "notesPlain"},
	}
	if got, err := itemValue(item, "fields", ""); err != nil || !reflect.DeepEqual(got, want) {
		t.Fatal("unexpected field metadata")
	}
	for path, expected := range map[string]string{
		"username":                       "sample",
		"password":                       "  test  ",
		"section_1/password":             "secondary",
		"custom":                         "other",
		"section_1/otp-2?attribute=totp": "012345",
		"notesPlain":                     item.Notes,
	} {
		if value, err := itemValue(item, "read", path); err != nil || value != expected {
			t.Errorf("wrong result for %q", path)
		}
	}
	for _, path := range []string{"", "PASSWORD", "备用", "otp-2", "section_1/otp-2", "section_1/otp-2?attribute=otp", "custom?attribute=totp"} {
		expectMissingField(t, item, "read", path)
	}
	expectMissingField(t, item, "unknown", "password")
}

func TestItemFieldsRejectAmbiguousOrInvalidPaths(t *testing.T) {
	bad := "a/b"
	mismatched := fixtureOTP("mismatch", "123456")
	mismatched.FieldType = op.ItemFieldTypeText
	item := op.Item{Notes: "note", Fields: []op.ItemField{
		{ID: "a/b", FieldType: op.ItemFieldTypeText, Value: "invalid"},
		{ID: "id", SectionID: &bad, FieldType: op.ItemFieldTypeText, Value: "invalid"},
		{ID: "key", FieldType: op.ItemFieldTypeSSHKey, Value: "private"},
		{ID: "ref", FieldType: op.ItemFieldTypeReference, Value: "reference"},
		{ID: "same", FieldType: op.ItemFieldTypeText, Value: "first"},
		{ID: "same", FieldType: op.ItemFieldTypeText, Value: "second"},
		{ID: "notesPlain", FieldType: op.ItemFieldTypeText, Value: "ambiguous"},
		{ID: "future", FieldType: "Unknown", Value: "private"},
		mismatched,
	}}
	if fields, err := itemValue(item, "fields", ""); err != nil || !reflect.DeepEqual(fields, []field{}) {
		t.Fatal("inaccessible fields were listed")
	}
	for _, path := range []string{"a/b", "a/b/id", "key", "ref", "same", "notesPlain", "../password", "future", "mismatch", "unknown"} {
		expectMissingField(t, item, "read", path)
	}
	empty := op.Item{Fields: []op.ItemField{{ID: "empty", FieldType: op.ItemFieldTypeText}}}
	expectMissingField(t, empty, "read", "empty")
	expectMissingField(t, empty, "read", "notesPlain")
}

func TestOTPOnlyReturnsGeneratedCodes(t *testing.T) {
	for _, code := range []string{"", "1234", "12345678901", "1234a", "１２３４５", "123456\n"} {
		item := op.Item{Fields: []op.ItemField{fixtureOTP("otp", code)}}
		expectMissingField(t, item, "otp", "")
		expectMissingField(t, item, "read", "otp?attribute=totp")
		expectMissingField(t, item, "read", "otp")
	}
	failed := fixtureOTP("otp", "012345")
	msg := "failed"
	failed.Details.OTP().ErrorMessage = &msg
	missing := op.ItemField{ID: "missing", FieldType: op.ItemFieldTypeTOTP, Value: "123456"}
	item := op.Item{Fields: []op.ItemField{failed, missing}}
	expectMissingField(t, item, "otp", "")
	expectMissingField(t, item, "read", "missing?attribute=totp")
	item.Fields = append(item.Fields, fixtureOTP("first", "01234"), fixtureOTP("second", "0123456789"))
	if v, err := itemValue(item, "otp", ""); err != nil || v != "01234" {
		t.Fatal("failed to select first valid code")
	}
	if v, err := itemValue(item, "read", "second?attribute=totp"); err != nil || v != "0123456789" {
		t.Fatal("failed to select requested code")
	}
}

func TestWebsiteHostsAndSelection(t *testing.T) {
	item := op.Item{Websites: []op.Website{
		{URL: "file:///tmp/test"}, {URL: "https://user@example.invalid/"},
		{URL: "https:///path"}, {URL: "https://example.invalid:65536/"}, {URL: "https://bad host/"},
		{URL: "https://[example.invalid]/"}, {URL: "https://example.invalid:443:443/"},
	}}
	expectMissingField(t, item, "website", "")
	const full = "https://example.invalid:8443/login?q=private#fragment"
	item.Websites = append(item.Websites, op.Website{URL: full}, op.Website{URL: "http://other.invalid/"})
	if hosts := websiteHosts(item.Websites); !reflect.DeepEqual(hosts, []string{"example.invalid", "other.invalid"}) {
		t.Fatal("listing must only return valid hostnames")
	}
	if value, err := itemValue(item, "website", ""); err != nil || value != full {
		t.Fatal("failed to return first valid URL")
	}
}
