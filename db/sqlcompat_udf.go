package db

// SQLite scalar functions that stand in for PostgreSQL array/JSON behaviour.
// The engine stores PostgreSQL arrays as JSON text in SQLite; these helpers
// accept either a JSON array or a PostgreSQL array literal ("{1,2}") so old
// call shapes keep working.

import (
	"database/sql/driver"
	"encoding/json"
	"fmt"
	"net"
	"net/netip"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"

	"modernc.org/sqlite"
)

func argString(v driver.Value) string {
	switch x := v.(type) {
	case nil:
		return ""
	case string:
		return x
	case []byte:
		return string(x)
	default:
		return fmt.Sprint(x)
	}
}

// pgArrayToJSON converts a PostgreSQL array literal ("{1,2}", `{"a","b"}`,
// "{}") into a JSON array string. ok is false when s is not a PG array literal.
func pgArrayToJSON(s string) (string, bool) {
	s = strings.TrimSpace(s)
	if len(s) < 2 || s[0] != '{' || s[len(s)-1] != '}' {
		return "", false
	}
	inner := strings.TrimSpace(s[1 : len(s)-1])
	if inner == "" {
		return "[]", true
	}
	var parts []string
	var cur strings.Builder
	inQuote := false
	started := false
	for i := 0; i < len(inner); i++ {
		c := inner[i]
		switch {
		case inQuote:
			if c == '\\' && i+1 < len(inner) {
				i++
				cur.WriteByte(inner[i])
			} else if c == '"' {
				inQuote = false
			} else {
				cur.WriteByte(c)
			}
		case c == '"':
			inQuote = true
			started = true
		case c == ',':
			if !started && strings.TrimSpace(cur.String()) == "" {
				return "", false
			}
			parts = append(parts, cur.String())
			cur.Reset()
			started = false
		default:
			cur.WriteByte(c)
			started = true
		}
	}
	if inQuote {
		return "", false
	}
	if !started && strings.TrimSpace(cur.String()) == "" && len(parts) == 0 {
		return "[]", true
	}
	parts = append(parts, cur.String())
	allNum, allSafe := true, true
	for _, p := range parts {
		t := strings.TrimSpace(p)
		if t == "" || t == "NULL" {
			allNum = false
			continue
		}
		if _, err := strconv.ParseFloat(t, 64); err != nil {
			allNum = false
		}
		for _, r := range p {
			if !(r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z' || r >= '0' && r <= '9' || strings.ContainsRune("._-:@/+ ", r)) {
				allSafe = false
			}
		}
	}
	// Reject free text with spaces that is not quoted: it is probably not an array.
	if !allSafe {
		return "", false
	}
	if !allNum {
		for _, p := range parts {
			if strings.ContainsAny(strings.TrimSpace(p), " \t\n;") && !strings.HasPrefix(strings.TrimSpace(inner), `"`) {
				return "", false
			}
		}
	}
	out := make([]any, 0, len(parts))
	for _, p := range parts {
		t := strings.TrimSpace(p)
		if t == "" && len(parts) > 1 {
			out = append(out, nil)
			continue
		}
		if t == "NULL" {
			out = append(out, nil)
			continue
		}
		if allNum {
			if f, err := strconv.ParseFloat(t, 64); err == nil {
				out = append(out, f)
				continue
			}
		}
		out = append(out, p)
	}
	b, err := json.Marshal(out)
	if err != nil {
		return "", false
	}
	return string(b), true
}

// parseJSONArray decodes a JSON array or a PG array literal into Go values.
func parseJSONArray(v driver.Value) ([]any, bool) {
	if v == nil {
		return nil, true
	}
	s := strings.TrimSpace(argString(v))
	if s == "" {
		return nil, true
	}
	if s[0] == '[' {
		var out []any
		if err := json.Unmarshal([]byte(s), &out); err == nil {
			return out, true
		}
		return nil, false
	}
	if s[0] == '{' {
		if j, ok := pgArrayToJSON(s); ok {
			var out []any
			if err := json.Unmarshal([]byte(j), &out); err == nil {
				return out, true
			}
		}
	}
	return nil, false
}

func canonicalValue(v any) string {
	switch x := v.(type) {
	case nil:
		return "null"
	case float64:
		if x == float64(int64(x)) {
			return strconv.FormatInt(int64(x), 10)
		}
		return strconv.FormatFloat(x, 'f', -1, 64)
	case int64:
		return strconv.FormatInt(x, 10)
	case bool:
		if x {
			return "true"
		}
		return "false"
	case string:
		return x
	default:
		b, _ := json.Marshal(x)
		return string(b)
	}
}

func canonicalJSON(v any) string {
	b, err := json.Marshal(v)
	if err != nil {
		return fmt.Sprint(v)
	}
	return string(b)
}

func udfArrayHas(ctx *sqlite.FunctionContext, args []driver.Value) (driver.Value, error) {
	arr, ok := parseJSONArray(args[0])
	if !ok {
		return int64(0), nil
	}
	want := canonicalValue(args[1])
	for _, e := range arr {
		if canonicalValue(e) == want {
			return int64(1), nil
		}
	}
	return int64(0), nil
}

func udfArrayToJSON(ctx *sqlite.FunctionContext, args []driver.Value) (driver.Value, error) {
	arr, ok := parseJSONArray(args[0])
	if !ok {
		return canonicalJSON(argString(args[0])), nil
	}
	if arr == nil {
		arr = []any{}
	}
	b, err := json.Marshal(arr)
	if err != nil {
		return nil, err
	}
	return string(b), nil
}

func udfArrayMerge(ctx *sqlite.FunctionContext, args []driver.Value) (driver.Value, error) {
	a, _ := parseJSONArray(args[0])
	b, _ := parseJSONArray(args[1])
	out := make([]any, 0, len(a)+len(b))
	seen := map[string]bool{}
	for _, list := range [][]any{a, b} {
		for _, e := range list {
			k := canonicalJSON(e)
			if seen[k] {
				continue
			}
			seen[k] = true
			out = append(out, e)
		}
	}
	s, err := json.Marshal(out)
	if err != nil {
		return nil, err
	}
	return string(s), nil
}

func udfArrayAppend(ctx *sqlite.FunctionContext, args []driver.Value) (driver.Value, error) {
	arr, _ := parseJSONArray(args[0])
	v := args[1]
	var raw string
	switch x := v.(type) {
	case []byte:
		raw = string(x)
	case string:
		raw = x
	}
	if t := strings.TrimSpace(raw); t != "" && (strings.HasPrefix(t, "{") || strings.HasPrefix(t, "[")) {
		var decoded any
		if json.Unmarshal([]byte(raw), &decoded) == nil {
			v = decoded
		}
	}
	arr = append(arr, v)
	s, err := json.Marshal(arr)
	if err != nil {
		return nil, err
	}
	return string(s), nil
}

func udfArrayRemove(ctx *sqlite.FunctionContext, args []driver.Value) (driver.Value, error) {
	arr, _ := parseJSONArray(args[0])
	want := canonicalValue(args[1])
	out := make([]any, 0, len(arr))
	for _, e := range arr {
		if canonicalValue(e) != want {
			out = append(out, e)
		}
	}
	s, err := json.Marshal(out)
	if err != nil {
		return nil, err
	}
	return string(s), nil
}

func objectField(m map[string]any, key string) string {
	if m == nil {
		return ""
	}
	v, ok := m[key]
	if !ok || v == nil {
		return ""
	}
	return canonicalValue(v)
}

func udfMergePorts(ctx *sqlite.FunctionContext, args []driver.Value) (driver.Value, error) {
	a, _ := parseJSONArray(args[0])
	b, _ := parseJSONArray(args[1])
	byPort := map[string]map[string]any{}
	for _, list := range [][]any{a, b} {
		for _, e := range list {
			m, ok := e.(map[string]any)
			if !ok {
				continue
			}
			port := objectField(m, "port")
			cur, seen := byPort[port]
			if !seen || (objectField(cur, "service") == "" && objectField(m, "service") != "") {
				byPort[port] = m
			}
		}
	}
	ports := make([]string, 0, len(byPort))
	for p := range byPort {
		ports = append(ports, p)
	}
	sort.Slice(ports, func(i, j int) bool {
		ni, ei := strconv.Atoi(ports[i])
		nj, ej := strconv.Atoi(ports[j])
		if ei == nil && ej == nil {
			return ni < nj
		}
		return ports[i] < ports[j]
	})
	out := make([]any, 0, len(ports))
	for _, p := range ports {
		out = append(out, byPort[p])
	}
	s, err := json.Marshal(out)
	if err != nil {
		return nil, err
	}
	return string(s), nil
}

func udfAppendPort(ctx *sqlite.FunctionContext, args []driver.Value) (driver.Value, error) {
	arr, _ := parseJSONArray(args[0])
	var elem any
	if json.Unmarshal([]byte(argString(args[1])), &elem) == nil {
		arr = append(arr, elem)
	}
	merged, err := udfMergePorts(ctx, []driver.Value{mustJSON(arr), "[]"})
	if err != nil {
		return nil, err
	}
	return merged, nil
}

func mustJSON(v any) string {
	b, _ := json.Marshal(v)
	return string(b)
}

func udfMergeAuth(ctx *sqlite.FunctionContext, args []driver.Value) (driver.Value, error) {
	a, _ := parseJSONArray(args[0])
	b, _ := parseJSONArray(args[1])
	out := make([]any, 0, len(a)+len(b))
	seen := map[string]bool{}
	for _, list := range [][]any{a, b} {
		for _, e := range list {
			k := canonicalJSON(e)
			if seen[k] {
				continue
			}
			seen[k] = true
			out = append(out, e)
		}
	}
	s, err := json.Marshal(out)
	if err != nil {
		return nil, err
	}
	return string(s), nil
}

func udfMergeParams(ctx *sqlite.FunctionContext, args []driver.Value) (driver.Value, error) {
	a, _ := parseJSONArray(args[0])
	b, _ := parseJSONArray(args[1])
	byKey := map[string]map[string]any{}
	for _, list := range [][]any{a, b} {
		for _, e := range list {
			m, ok := e.(map[string]any)
			if !ok {
				continue
			}
			k := objectField(m, "location") + "\x00" + objectField(m, "name")
			cur, seen := byKey[k]
			// PG keeps the row with the largest elem::text for each key.
			if !seen || canonicalJSON(m) > canonicalJSON(cur) {
				byKey[k] = m
			}
		}
	}
	keys := make([]string, 0, len(byKey))
	for k := range byKey {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	out := make([]any, 0, len(keys))
	for _, k := range keys {
		out = append(out, byKey[k])
	}
	s, err := json.Marshal(out)
	if err != nil {
		return nil, err
	}
	return string(s), nil
}

func udfToJSONB(ctx *sqlite.FunctionContext, args []driver.Value) (driver.Value, error) {
	v := args[0]
	switch x := v.(type) {
	case nil:
		return "null", nil
	case []byte:
		if json.Valid(x) {
			return string(x), nil
		}
		return canonicalJSON(string(x)), nil
	case string:
		return canonicalJSON(x), nil
	case int64, float64, bool:
		return canonicalValue(x), nil
	default:
		return canonicalJSON(x), nil
	}
}

func udfJSONBSet(ctx *sqlite.FunctionContext, args []driver.Value) (driver.Value, error) {
	if len(args) < 3 {
		return nil, fmt.Errorf("artex_jsonb_set needs 3+ args")
	}
	var doc any
	raw := strings.TrimSpace(argString(args[0]))
	if raw == "" {
		return nil, nil
	}
	if err := json.Unmarshal([]byte(raw), &doc); err != nil {
		return nil, fmt.Errorf("artex_jsonb_set target: %w", err)
	}
	// Path: PG text[] literal '{a,b}' or JSON array '["a","b"]'.
	pathRaw := strings.TrimSpace(argString(args[1]))
	var path []string
	if strings.HasPrefix(pathRaw, "[") {
		_ = json.Unmarshal([]byte(pathRaw), &path)
	} else {
		inner := strings.Trim(pathRaw, "{}")
		if inner != "" {
			for _, p := range strings.Split(inner, ",") {
				p = strings.TrimSpace(p)
				p = strings.Trim(p, `"`)
				path = append(path, p)
			}
		}
	}
	if len(path) == 0 {
		return raw, nil
	}
	var newVal any
	if nv := strings.TrimSpace(argString(args[2])); nv != "" {
		if err := json.Unmarshal([]byte(nv), &newVal); err != nil {
			newVal = argString(args[2])
		}
	}
	create := true
	if len(args) >= 4 {
		if b, ok := args[3].(bool); ok {
			create = b
		} else if n, ok := args[3].(int64); ok {
			create = n != 0
		}
	}
	// Walk to the parent of the last key.
	cur := doc
	for _, key := range path[:len(path)-1] {
		if m, ok := cur.(map[string]any); ok {
			nxt, exists := m[key]
			if !exists {
				if !create {
					return raw, nil
				}
				nm := map[string]any{}
				m[key] = nm
				cur = nm
				continue
			}
			cur = nxt
			continue
		}
		if arr, ok := cur.([]any); ok {
			idx, err := strconv.Atoi(key)
			if err != nil || idx < 0 || idx >= len(arr) {
				return raw, nil
			}
			cur = arr[idx]
			continue
		}
		return raw, nil
	}
	last := path[len(path)-1]
	switch parent := cur.(type) {
	case map[string]any:
		if _, exists := parent[last]; !exists && !create {
			return raw, nil
		}
		parent[last] = newVal
	case []any:
		idx, err := strconv.Atoi(last)
		if err == nil && idx >= 0 && idx < len(parent) {
			parent[idx] = newVal
		}
	default:
		return raw, nil
	}
	s, err := json.Marshal(doc)
	if err != nil {
		return nil, err
	}
	return string(s), nil
}

func udfJSONMerge(ctx *sqlite.FunctionContext, args []driver.Value) (driver.Value, error) {
	var left, right any
	l := strings.TrimSpace(argString(args[0]))
	r := strings.TrimSpace(argString(args[1]))
	if l == "" {
		l = "{}"
	}
	if r == "" {
		r = "{}"
	}
	if err := json.Unmarshal([]byte(l), &left); err != nil {
		return l, nil
	}
	if err := json.Unmarshal([]byte(r), &right); err != nil {
		return l, nil
	}
	lm, lok := left.(map[string]any)
	rm, rok := right.(map[string]any)
	if lok && rok {
		for k, v := range rm {
			lm[k] = v
		}
		s, err := json.Marshal(lm)
		if err != nil {
			return nil, err
		}
		return string(s), nil
	}
	// Non-object JSONB || JSONB in PG concatenates arrays.
	if la, aok := left.([]any); aok {
		if ra, bok := right.([]any); bok {
			la = append(la, ra...)
			s, err := json.Marshal(la)
			if err != nil {
				return nil, err
			}
			return string(s), nil
		}
	}
	return canonicalJSON(left), nil
}

func compareValues(a, b any) int {
	fa, ea := a.(float64)
	fb, eb := b.(float64)
	ia, iaok := a.(int64)
	ib, ibok := b.(int64)
	if iaok {
		fa, ea = float64(ia), true
	}
	if ibok {
		fb, eb = float64(ib), true
	}
	if ea && eb {
		switch {
		case fa < fb:
			return -1
		case fa > fb:
			return 1
		}
		return 0
	}
	sa, sb := argString(a), argString(b)
	return strings.Compare(sa, sb)
}

func udfGreatest(ctx *sqlite.FunctionContext, args []driver.Value) (driver.Value, error) {
	var best driver.Value
	for _, a := range args {
		if a == nil {
			continue
		}
		if best == nil || compareValues(a, best) > 0 {
			best = a
		}
	}
	return best, nil
}

func udfLeast(ctx *sqlite.FunctionContext, args []driver.Value) (driver.Value, error) {
	var best driver.Value
	for _, a := range args {
		if a == nil {
			continue
		}
		if best == nil || compareValues(a, best) < 0 {
			best = a
		}
	}
	return best, nil
}

func udfConcat(ctx *sqlite.FunctionContext, args []driver.Value) (driver.Value, error) {
	var b strings.Builder
	for _, a := range args {
		if a == nil {
			continue
		}
		b.WriteString(argString(a))
	}
	return b.String(), nil
}

func udfJSONHas(ctx *sqlite.FunctionContext, args []driver.Value) (driver.Value, error) {
	raw := strings.TrimSpace(argString(args[0]))
	key := argString(args[1])
	if raw == "" {
		return int64(0), nil
	}
	var doc any
	if err := json.Unmarshal([]byte(raw), &doc); err != nil {
		return int64(0), nil
	}
	switch x := doc.(type) {
	case map[string]any:
		if _, ok := x[key]; ok {
			return int64(1), nil
		}
	case []any:
		for _, e := range x {
			if canonicalValue(e) == key {
				return int64(1), nil
			}
		}
	}
	return int64(0), nil
}

func udfToChar(ctx *sqlite.FunctionContext, args []driver.Value) (driver.Value, error) {
	raw := argString(args[0])
	fmtStr := argString(args[1])
	t, err := time.Parse("2006-01-02T15:04:05.000Z", raw)
	if err != nil {
		for _, layout := range []string{time.RFC3339Nano, "2006-01-02T15:04:05.999999999Z07:00", "2006-01-02 15:04:05.999999999-07:00", "2006-01-02 15:04:05"} {
			if tt, e := time.Parse(layout, raw); e == nil {
				t, err = tt, nil
				break
			}
		}
	}
	if err != nil {
		// Already a plain date ("YYYY-MM-DD") or similar: pass through.
		return raw, nil
	}
	repl := strings.NewReplacer(
		"YYYY", "2006",
		"YY", "06",
		"MM", "01",
		"DD", "02",
		"HH24", "15",
		"HH12", "03",
		"HH", "03",
		"MI", "04",
		"SS", "05",
	)
	return t.Format(repl.Replace(fmtStr)), nil
}

func udfDateTrunc(ctx *sqlite.FunctionContext, args []driver.Value) (driver.Value, error) {
	unit := strings.ToLower(argString(args[0]))
	raw := argString(args[1])
	layout := "2006-01-02T15:04:05.000Z"
	t, err := time.Parse(layout, raw)
	if err != nil {
		for _, l := range []string{time.RFC3339Nano, "2006-01-02 15:04:05", "2006-01-02T15:04:05Z"} {
			if tt, e := time.Parse(l, raw); e == nil {
				t, err = tt, nil
				break
			}
		}
	}
	if err != nil {
		return raw, nil
	}
	t = t.UTC()
	switch unit {
	case "year":
		t = time.Date(t.Year(), 1, 1, 0, 0, 0, 0, time.UTC)
	case "month":
		t = time.Date(t.Year(), t.Month(), 1, 0, 0, 0, 0, time.UTC)
	case "week":
		wd := int(t.Weekday())
		if wd == 0 {
			wd = 7
		}
		t = time.Date(t.Year(), t.Month(), t.Day()-(wd-1), 0, 0, 0, 0, time.UTC)
	case "day":
		t = time.Date(t.Year(), t.Month(), t.Day(), 0, 0, 0, 0, time.UTC)
	case "hour":
		t = time.Date(t.Year(), t.Month(), t.Day(), t.Hour(), 0, 0, 0, time.UTC)
	case "minute":
		t = time.Date(t.Year(), t.Month(), t.Day(), t.Hour(), t.Minute(), 0, 0, time.UTC)
	}
	return t.UTC().Format(layout), nil
}

func udfAgo(ctx *sqlite.FunctionContext, args []driver.Value) (driver.Value, error) {
	days := 0
	if n, ok := args[0].(int64); ok {
		days = int(n)
	} else if f, ok := args[0].(float64); ok {
		days = int(f)
	} else {
		var v float64
		if _, err := fmt.Sscan(argString(args[0]), &v); err == nil {
			days = int(v)
		}
	}
	return nowString(time.Now().AddDate(0, 0, -days)), nil
}

func udfTryInet(ctx *sqlite.FunctionContext, args []driver.Value) (driver.Value, error) {
	s := strings.TrimSpace(argString(args[0]))
	if s == "" {
		return nil, nil
	}
	if ip := net.ParseIP(s); ip != nil {
		if v4 := ip.To4(); v4 != nil {
			return v4.String(), nil
		}
		return ip.String(), nil
	}
	return nil, nil
}

func udfInetContains(ctx *sqlite.FunctionContext, args []driver.Value) (driver.Value, error) {
	netStr := strings.TrimSpace(argString(args[0]))
	ipStr := strings.TrimSpace(argString(args[1]))
	if netStr == "" || ipStr == "" {
		return int64(0), nil
	}
	var prefix netip.Prefix
	if strings.Contains(netStr, "/") {
		p, err := netip.ParsePrefix(netStr)
		if err != nil {
			return int64(0), nil
		}
		prefix = p.Masked()
	} else {
		a, err := netip.ParseAddr(netStr)
		if err != nil {
			return int64(0), nil
		}
		a = a.Unmap()
		prefix = netip.PrefixFrom(a, a.BitLen())
	}
	var addr netip.Addr
	if strings.Contains(ipStr, "/") {
		p, err := netip.ParsePrefix(ipStr)
		if err != nil {
			return int64(0), nil
		}
		addr = p.Masked().Addr()
	} else {
		a, err := netip.ParseAddr(ipStr)
		if err != nil {
			return int64(0), nil
		}
		addr = a.Unmap()
	}
	if prefix.Addr().Is4() != addr.Is4() {
		return int64(0), nil
	}
	if prefix.Contains(addr) {
		return int64(1), nil
	}
	return int64(0), nil
}

func translatePOSIXClass(pat string) string {
	r := strings.NewReplacer(
		"[[:space:]]", `\s`,
		"[[:digit:]]", `[0-9]`,
		"[[:alpha:]]", `[A-Za-z]`,
		"[[:alnum:]]", `[A-Za-z0-9]`,
		"[[:upper:]]", `[A-Z]`,
		"[[:lower:]]", `[a-z]`,
	)
	return r.Replace(pat)
}

func udfRegexpReplace(ctx *sqlite.FunctionContext, args []driver.Value) (driver.Value, error) {
	if len(args) < 3 {
		return nil, fmt.Errorf("regexp_replace needs 3 or 4 args")
	}
	src := argString(args[0])
	pat := translatePOSIXClass(argString(args[1]))
	repl := strings.ReplaceAll(argString(args[2]), "\\", "$")
	re, err := regexp.Compile(pat)
	if err != nil {
		return src, nil
	}
	global := false
	if len(args) >= 4 && strings.Contains(argString(args[3]), "g") {
		global = true
	}
	if global {
		return re.ReplaceAllString(src, repl), nil
	}
	loc := re.FindStringIndex(src)
	if loc == nil {
		return src, nil
	}
	return src[:loc[0]] + re.ReplaceAllString(src[loc[0]:loc[1]], repl) + src[loc[1]:], nil
}

func udfRight(ctx *sqlite.FunctionContext, args []driver.Value) (driver.Value, error) {
	runes := []rune(argString(args[0]))
	n := int64(0)
	switch v := args[1].(type) {
	case int64:
		n = v
	case float64:
		n = int64(v)
	}
	if n <= 0 {
		return "", nil
	}
	if int(n) >= len(runes) {
		return string(runes), nil
	}
	return string(runes[len(runes)-int(n):]), nil
}

func udfLeft(ctx *sqlite.FunctionContext, args []driver.Value) (driver.Value, error) {
	runes := []rune(argString(args[0]))
	n := int64(0)
	switch v := args[1].(type) {
	case int64:
		n = v
	case float64:
		n = int64(v)
	}
	if n <= 0 {
		return "", nil
	}
	if int(n) >= len(runes) {
		return string(runes), nil
	}
	return string(runes[:n]), nil
}

func udfMasklen(ctx *sqlite.FunctionContext, args []driver.Value) (driver.Value, error) {
	s := strings.TrimSpace(argString(args[0]))
	if s == "" {
		return int64(0), nil
	}
	if strings.Contains(s, "/") {
		if p, err := netip.ParsePrefix(s); err == nil {
			return int64(p.Bits()), nil
		}
		return int64(0), nil
	}
	if a, err := netip.ParseAddr(s); err == nil {
		if a.Is4() {
			return int64(32), nil
		}
		return int64(128), nil
	}
	return int64(0), nil
}
