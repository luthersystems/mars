package terraform

import (
	"strings"
	"testing"
)

// A drifted sensitive attribute is drift (decided on the exact values), and
// neither the report nor the summary holds its value (mars#374).
func TestDriftReportMasksSensitive(t *testing.T) {
	plan := `{
  "resource_drift": [
    {"address": "aws_db_instance.db", "change": {
      "before": {"password": "old-secret", "name": "db", "tags": {"k": "v"}},
      "after": {"password": "new-secret", "name": "db", "tags": {"k": "w"}},
      "before_sensitive": {"password": true},
      "after_sensitive": {"password": true, "tags": {}}}},
    {"address": "aws_db_instance.only_secret", "change": {
      "before": {"password": "a-secret"}, "after": {"password": "b-secret"},
      "before_sensitive": true, "after_sensitive": true}}
  ],
  "resource_changes": [{"address": "aws_db_instance.db", "change": {"actions": ["update"]}}]
}`
	r, err := buildDriftReport([]byte(plan), false)
	if err != nil {
		t.Fatal(err)
	}
	if r.DriftCount != 2 || r.ActionableCount != 1 {
		t.Fatalf("report %+v", r)
	}
	b, err := encodeJSON(r, true)
	if err != nil {
		t.Fatal(err)
	}
	var summary strings.Builder
	printDriftSummary(&summary, r)
	for _, out := range []string{string(b), summary.String()} {
		for _, secret := range []string{"old-secret", "new-secret", "a-secret", "b-secret"} {
			if strings.Contains(out, secret) {
				t.Errorf("%q leaked:\n%s", secret, out)
			}
		}
	}
	// Non-sensitive values stay exact, and the changed sensitive attribute
	// is still listed in the summary.
	for _, want := range []string{`"name": "db"`, `"k": "w"`, `"action": [`} {
		if !strings.Contains(string(b), want) {
			t.Errorf("report lacks %s:\n%s", want, b)
		}
	}
	// A changed sensitive value gets a distinct after, so a reader that
	// compares before and after still sees drift; the whole-side mask
	// prints for each attribute.
	for _, want := range []string{`"password": "(sensitive, changed)"`, `"after": "(sensitive, changed)"`} {
		if !strings.Contains(string(b), want) {
			t.Errorf("report lacks %s:\n%s", want, b)
		}
	}
	for _, want := range []string{
		`password: "(sensitive)" -> "(sensitive, changed)"`,
		`tags: {"k":"v"} -> {"k":"w"}`,
	} {
		if !strings.Contains(summary.String(), want) {
			t.Errorf("summary lacks %s:\n%s", want, summary.String())
		}
	}
	if strings.Count(summary.String(), `password: "(sensitive)" -> "(sensitive, changed)"`) != 2 {
		t.Errorf("summary should list both passwords as changed:\n%s", summary.String())
	}
	if strings.Contains(summary.String(), "name:") {
		t.Errorf("summary lists an unchanged attribute:\n%s", summary.String())
	}
}

func TestRedactOutputs(t *testing.T) {
	raw := `{
  "db_password": {"sensitive": true, "type": "string", "value": "s3cret"},
  "conn": {"sensitive": true, "type": ["object", {"u": "string"}], "value": {"u": "x"}},
  "empty": {"sensitive": true, "type": "string", "value": null},
  "odd": {"sensitive": "yes", "type": "string", "value": "odd-secret"},
  "name": {"sensitive": false, "type": "string", "value": "bucket <a&b>"},
  "big": {"sensitive": false, "type": "number", "value": 100000000000000000001}
}`
	got, err := redactOutputs([]byte(raw))
	if err != nil {
		t.Fatal(err)
	}
	s := string(got)
	for _, secret := range []string{"s3cret", `"u": "x"`, "odd-secret"} {
		if strings.Contains(s, secret) {
			t.Errorf("%s leaked:\n%s", secret, s)
		}
	}
	for _, want := range []string{
		`"value": "(sensitive)"`, `"value": null`, `"bucket <a&b>"`,
		`100000000000000000001`, `"object"`,
	} {
		if !strings.Contains(s, want) {
			t.Errorf("lacks %s:\n%s", want, s)
		}
	}
	for _, bad := range []string{`[]`, `"x"`, `{"a": 1}`, `not json`} {
		if _, err := redactOutputs([]byte(bad)); err == nil {
			t.Errorf("redactOutputs(%s): want error", bad)
		}
	}
}

// An unchanged sensitive value keeps the same placeholder on both sides.
func TestDriftReportUnchangedSensitive(t *testing.T) {
	plan := `{"resource_drift": [{"address": "a.x", "change": {
  "before": {"password": "same", "n": 1}, "after": {"password": "same", "n": 2},
  "before_sensitive": {"password": true}, "after_sensitive": {"password": true}}}]}`
	r, err := buildDriftReport([]byte(plan), false)
	if err != nil {
		t.Fatal(err)
	}
	after := r.Resources[0]["change"].(map[string]any)["after"].(map[string]any)
	if after["password"] != "(sensitive)" {
		t.Errorf("after.password = %v", after["password"])
	}
}
