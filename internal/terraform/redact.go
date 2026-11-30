package terraform

import (
	"errors"
	"fmt"

	"github.com/luthersystems/insideout-terraform-presets/pkg/planredact"
)

// Why this file exists (mars#374): the drift reports and the apply-stage
// outputs files land in the stage's outputs directory, which ui-core uploads
// to S3 as an Argo artifact and then serves to reliable. mars already
// redacts the plan JSON it writes there (planredact, #373); these two files
// still carried every value Terraform marks sensitive in clear text: a
// drifted database password in a drift entry's before and after, and each
// `sensitive = true` output's value. Both helpers fail closed: a caller that
// gets an error must not write the bytes.

// redactDriftEntries masks the values Terraform marks sensitive in each
// resource_drift entry (change.before by before_sensitive, change.after by
// after_sensitive), in place.
//
// It runs the entries through planredact.JSON as the resource_drift member
// of a plan, rather than copying the masking rules here, so mars, the
// reverse-import runner and reliable's serve-time backstop keep one set of
// rules. Callers decide drift from the exact values first: a masked
// attribute reads "(sensitive)" on both sides whether or not it changed.
func redactDriftEntries(entries []map[string]any) error {
	if len(entries) == 0 {
		return nil
	}
	b, err := encodeJSON(map[string]any{"resource_drift": entries}, false)
	if err != nil {
		return fmt.Errorf("redact drift: encode: %w", err)
	}
	red, err := planredact.JSON(b)
	if err != nil {
		return fmt.Errorf("redact drift: %w", err)
	}
	v, err := decodeValue(red)
	if err != nil {
		return fmt.Errorf("redact drift: decode: %w", err)
	}
	obj, _ := v.(map[string]any)
	list, _ := obj["resource_drift"].([]any)
	if len(list) != len(entries) {
		return errors.New("redact drift: entry count changed")
	}
	for i, e := range list {
		m, ok := e.(map[string]any)
		if !ok {
			return fmt.Errorf("redact drift: entry %d is not an object", i)
		}
		markChangedSensitive(entries[i], m)
		entries[i] = m
	}
	return nil
}

// changedPlaceholder replaces the after of a sensitive value that changed.
//
// Why: masking writes planredact.Placeholder on both sides, so a drifted
// password reads "(sensitive)" -> "(sensitive)" and a reader that compares
// before and after (reliable's drift classifier, presets pkg/drift
// providerNoiseRule) takes the entry for provider noise and overrides
// mars's actionable verdict. A distinct after keeps the change visible
// without its value. It says only that the value changed, which the entry
// being in the report already says.
const changedPlaceholder = "(sensitive, changed)"

// markChangedSensitive sets change.after of masked to changedPlaceholder at
// every path where both masked sides are planredact.Placeholder but the
// exact values, null/empty-normalized as drift is decided, differ. exact is
// the entry before masking; masked is its masked copy, changed in place.
func markChangedSensitive(exact, masked map[string]any) {
	ech, _ := exact["change"].(map[string]any)
	mch, _ := masked["change"].(map[string]any)
	if ech == nil || mch == nil {
		return
	}
	if _, has := mch["after"]; !has {
		return
	}
	mch["after"] = markChanged(ech["before"], ech["after"], mch["before"], mch["after"])
}

func markChanged(eb, ea, mb, ma any) any {
	if mb == planredact.Placeholder && ma == planredact.Placeholder {
		if !jsonEqual(normalizeEmpty(eb), normalizeEmpty(ea)) {
			return changedPlaceholder
		}
		return ma
	}
	switch m := ma.(type) {
	case map[string]any:
		ebm, _ := eb.(map[string]any)
		eam, _ := ea.(map[string]any)
		mbm, _ := mb.(map[string]any)
		for k, v := range m {
			m[k] = markChanged(ebm[k], eam[k], mbm[k], v)
		}
		return m
	case []any:
		ebl, _ := eb.([]any)
		eal, _ := ea.([]any)
		mbl, _ := mb.([]any)
		for i, v := range m {
			m[i] = markChanged(at(ebl, i), at(eal, i), at(mbl, i), v)
		}
		return m
	default:
		return ma
	}
}

func at(l []any, i int) any {
	if i < len(l) {
		return l[i]
	}
	return nil
}

// redactOutputs returns raw (`terraform output -json`: an object of output
// name to {"sensitive", "type", "value"}) with the value of every output
// marked sensitive replaced by planredact.Placeholder, the text Terraform
// prints for one. The type stays, so a reader still knows the output's
// shape.
//
// The value is dropped, not kept for a reader, because no reader needs it:
// ui-core reads only gcp_management_sa_email and terraform_role from
// cloud-provision.json, and reliable shows outputs with sensitive values
// already masked (its tf_outputs.go) and reads only resource names from
// them. An output whose sensitive member is anything but false is masked,
// which fails safe on a shape Terraform does not write today.
func redactOutputs(raw []byte) ([]byte, error) {
	v, err := decodeValue(raw)
	if err != nil {
		return nil, fmt.Errorf("redact outputs: decode: %w", err)
	}
	outs, ok := v.(map[string]any)
	if !ok {
		return nil, errors.New("redact outputs: not a JSON object")
	}
	for name, o := range outs {
		obj, ok := o.(map[string]any)
		if !ok {
			return nil, fmt.Errorf("redact outputs: output %q is not an object", name)
		}
		if s, isBool := obj["sensitive"].(bool); isBool && !s {
			continue
		}
		// A null holds nothing, and stays null as planredact leaves it.
		if val, has := obj["value"]; has && val != nil {
			obj["value"] = planredact.Placeholder
		}
	}
	return encodeJSON(outs, true)
}
