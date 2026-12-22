package main

import (
	"net/netip"
	"net/url"
	"regexp"
	"strconv"
	"strings"

	op "github.com/1password/onepassword-sdk-go"
)

type field struct {
	Name string `json:"name"`
	Path string `json:"path"`
}

const totpAttribute = "?attribute=totp"

var (
	fieldID = regexp.MustCompile(`^[A-Za-z0-9_-]+$`)
	otpCode = regexp.MustCompile(`^[0-9]{5,10}$`)
)

func websiteHost(raw string) string {
	u, err := url.Parse(raw)
	if err != nil || (u.Scheme != "https" && u.Scheme != "http") || u.User != nil ||
		u.Hostname() == "" || strings.HasSuffix(u.Host, ":") || strings.ContainsAny(raw, " \\\t\r\n") {
		return ""
	}
	if port := u.Port(); port != "" {
		if n, err := strconv.ParseUint(port, 10, 16); err != nil || n == 0 {
			return ""
		}
	}
	if strings.HasPrefix(u.Host, "[") {
		if addr, err := netip.ParseAddr(u.Hostname()); err != nil || !addr.Is6() {
			return ""
		}
	} else if strings.ContainsAny(u.Hostname(), "[]:") {
		return ""
	}
	return u.Hostname()
}

func websiteHosts(sites []op.Website) []string {
	hosts := make([]string, 0, len(sites))
	for _, site := range sites {
		if host := websiteHost(site.URL); host != "" {
			hosts = append(hosts, host)
		}
	}
	return hosts
}

// Generate paths from SDK identifiers only. Labels are for display, never lookup.
func fieldPath(f op.ItemField) string {
	if !fieldID.MatchString(f.ID) {
		return ""
	}
	path := f.ID
	if f.SectionID != nil {
		if !fieldID.MatchString(*f.SectionID) {
			return ""
		}
		path = *f.SectionID + "/" + path
	}
	switch f.FieldType {
	case op.ItemFieldTypeTOTP:
		return path + totpAttribute
	case op.ItemFieldTypeText, op.ItemFieldTypeConcealed, op.ItemFieldTypeEmail,
		op.ItemFieldTypeCreditCardType, op.ItemFieldTypeCreditCardNumber, op.ItemFieldTypePhone,
		op.ItemFieldTypeURL, op.ItemFieldTypeMenu, op.ItemFieldTypeMonthYear,
		op.ItemFieldTypeAddress, op.ItemFieldTypeDate:
		if f.Details == nil || f.Details.Type == op.ItemFieldDetailsTypeVariantAddress {
			return path
		}
	}
	return ""
}

// For a TOTP field Value holds the seed, never the generated code.
func generatedCode(f op.ItemField) string {
	if f.FieldType == op.ItemFieldTypeTOTP && f.Details != nil {
		details := f.Details.OTP()
		if details != nil && details.ErrorMessage == nil && details.Code != nil && otpCode.MatchString(*details.Code) {
			return *details.Code
		}
	}
	return ""
}

func itemFields(item op.Item) []field {
	sections := make(map[string]string, len(item.Sections))
	for _, section := range item.Sections {
		sections[section.ID] = section.Title
	}
	counts := make(map[string]int, len(item.Fields))
	for _, f := range item.Fields {
		counts[fieldPath(f)]++
	}
	fields := make([]field, 0, len(item.Fields)+1)
	for _, f := range item.Fields {
		path := fieldPath(f)
		if path == "" || counts[path] != 1 || path == "username" || path == "password" || path == "notesPlain" {
			continue
		}
		name := f.Title
		if name == "" {
			name = f.ID
		}
		if f.SectionID != nil && sections[*f.SectionID] != "" {
			name = sections[*f.SectionID] + " · " + name
		}
		if f.FieldType == op.ItemFieldTypeTOTP {
			name += " · 动态验证码"
		}
		fields = append(fields, field{Name: name, Path: path})
	}
	if item.Notes != "" && counts["notesPlain"] == 0 {
		fields = append(fields, field{Name: "备注", Path: "notesPlain"})
	}
	return fields
}

func itemValue(item op.Item, action, path string) (any, error) {
	switch action {
	case "fields":
		return itemFields(item), nil
	case "website":
		for _, site := range item.Websites {
			if websiteHost(site.URL) != "" {
				return site.URL, nil
			}
		}
	case "otp":
		for _, f := range item.Fields {
			if code := generatedCode(f); code != "" {
				return code, nil
			}
		}
	case "read":
		if path == "" {
			return nil, errField
		}
		var value string
		if path == "notesPlain" {
			value = item.Notes
		}
		for _, f := range item.Fields {
			if fieldPath(f) != path {
				continue
			}
			if path == "notesPlain" || value != "" {
				return nil, errField
			}
			if f.FieldType == op.ItemFieldTypeTOTP {
				value = generatedCode(f)
			} else {
				value = f.Value
			}
			if value == "" {
				return nil, errField
			}
		}
		if value != "" {
			return value, nil
		}
	}
	return nil, errField
}
