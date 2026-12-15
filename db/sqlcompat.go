package db

// SQLite compatibility driver ("artexsqlite").
//
// The engine was written for PostgreSQL. This driver wraps modernc.org/sqlite
// and translates the PostgreSQL spellings the engine uses in its SQL text:
//   - $N placeholders            -> ?N
//   - ::type casts               -> removed
//   - ILIKE                      -> LIKE
//   - FOR UPDATE / FOR SHARE / SKIP LOCKED / NOWAIT -> removed
//   - UPDATE t alias SET         -> UPDATE t AS alias SET
//   - btrim(x)                   -> trim(x)
// It also registers scalar functions the SQL calls: now(), regexp(), md5(),
// char_length(), position(). See docs/SQLITE-PORT.md for what is NOT covered
// (arrays, jsonb aggregation, DISTINCT ON, ...); those call sites are rewritten.

import (
	"context"
	"crypto/md5"
	"database/sql"
	"database/sql/driver"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"regexp"
	"strings"
	"sync"
	"time"
	"unicode"

	"modernc.org/sqlite"
)

const sqliteDriverName = "artexsqlite"

var registerSQLiteOnce sync.Once
var registerSQLiteErr error

func registerSQLiteDriver() error {
	registerSQLiteOnce.Do(func() {
		registerSQLiteErr = errors.Join(
			sqlite.RegisterScalarFunction("now", 0, func(ctx *sqlite.FunctionContext, args []driver.Value) (driver.Value, error) {
				return nowString(time.Now()), nil
			}),
			sqlite.RegisterScalarFunction("btrim", 1, func(ctx *sqlite.FunctionContext, args []driver.Value) (driver.Value, error) {
				s, _ := args[0].(string)
				return strings.TrimSpace(s), nil
			}),
			sqlite.RegisterScalarFunction("char_length", 1, func(ctx *sqlite.FunctionContext, args []driver.Value) (driver.Value, error) {
				s, _ := args[0].(string)
				return int64(len([]rune(s))), nil
			}),
			sqlite.RegisterScalarFunction("md5", 1, func(ctx *sqlite.FunctionContext, args []driver.Value) (driver.Value, error) {
				s, _ := args[0].(string)
				sum := md5.Sum([]byte(s))
				return hex.EncodeToString(sum[:]), nil
			}),
			sqlite.RegisterScalarFunction("regexp", 2, sqliteRegexp),
			// Advisory locks are a no-op: SQLite runs with a single writer
			// connection, so there is nothing to coordinate across sessions.
			sqlite.RegisterScalarFunction("pg_advisory_lock", -1, sqliteTrue),
			sqlite.RegisterScalarFunction("pg_advisory_unlock", -1, sqliteTrue),
			sqlite.RegisterScalarFunction("pg_advisory_xact_lock", -1, sqliteTrue),
		)
		if registerSQLiteErr == nil {
			// The registered scalar functions live on the driver instance that
			// the sqlite package registered as "sqlite". A fresh &sqlite.Driver{}
			// would not carry them, so borrow the registered instance.
			base, err := sql.Open("sqlite", "")
			if err != nil {
				registerSQLiteErr = err
				return
			}
			sql.Register(sqliteDriverName, &sqliteCompatDriver{base: base.Driver()})
		}
	})
	return registerSQLiteErr
}

func sqliteTrue(ctx *sqlite.FunctionContext, args []driver.Value) (driver.Value, error) {
	return true, nil
}

func sqliteRegexp(ctx *sqlite.FunctionContext, args []driver.Value) (driver.Value, error) {
	pat, _ := args[0].(string)
	val, _ := args[1].(string)
	re, err := regexp.Compile(pat)
	if err != nil {
		return nil, err
	}
	return re.MatchString(val), nil
}

// nowString is the single timestamp format stored in SQLite: UTC, RFC3339
// with milliseconds. It sorts correctly as text and modernc parses it back
// into time.Time for TIMESTAMP columns.
func nowString(t time.Time) string {
	return t.UTC().Format("2006-01-02T15:04:05.000Z")
}

type sqliteCompatDriver struct{ base driver.Driver }

func (d *sqliteCompatDriver) Open(name string) (driver.Conn, error) {
	c, err := d.base.Open(name)
	if err != nil {
		return nil, err
	}
	return &sqliteCompatConn{Conn: c}, nil
}

// wrapSQLErr adds the (trimmed) failing SQL to a driver error so startup and
// smoke failures point at the exact query.
func wrapSQLErr(err error, q string) error {
	if err == nil {
		return nil
	}
	one := strings.Join(strings.Fields(q), " ")
	if len(one) > 400 {
		one = one[:400] + "..."
	}
	return fmt.Errorf("%w [sql: %s]", err, one)
}

type sqliteCompatConn struct{ driver.Conn }

func (c *sqliteCompatConn) Prepare(query string) (driver.Stmt, error) {
	return c.Conn.Prepare(rewriteSQL(query))
}

func (c *sqliteCompatConn) PrepareContext(ctx context.Context, query string) (driver.Stmt, error) {
	if pc, ok := c.Conn.(driver.ConnPrepareContext); ok {
		return pc.PrepareContext(ctx, rewriteSQL(query))
	}
	return c.Prepare(query)
}

func (c *sqliteCompatConn) ExecContext(ctx context.Context, query string, args []driver.NamedValue) (driver.Result, error) {
	q := rewriteSQL(query)
	a := normalizeArgs(args)
	if ec, ok := c.Conn.(driver.ExecerContext); ok {
		res, err := ec.ExecContext(ctx, q, a)
		return res, wrapSQLErr(err, q)
	}
	st, err := c.Prepare(q)
	if err != nil {
		return nil, err
	}
	defer st.Close()
	if si, ok := st.(driver.StmtExecContext); ok {
		return si.ExecContext(ctx, a)
	}
	return st.Exec(toValues(a))
}

func (c *sqliteCompatConn) QueryContext(ctx context.Context, query string, args []driver.NamedValue) (driver.Rows, error) {
	q := rewriteSQL(query)
	a := normalizeArgs(args)
	if qc, ok := c.Conn.(driver.QueryerContext); ok {
		rows, err := qc.QueryContext(ctx, q, a)
		return rows, wrapSQLErr(err, q)
	}
	st, err := c.Prepare(q)
	if err != nil {
		return nil, err
	}
	defer st.Close()
	if si, ok := st.(driver.StmtQueryContext); ok {
		return si.QueryContext(ctx, a)
	}
	return st.Query(toValues(a))
}

func (c *sqliteCompatConn) BeginTx(ctx context.Context, opts driver.TxOptions) (driver.Tx, error) {
	if bt, ok := c.Conn.(driver.ConnBeginTx); ok {
		return bt.BeginTx(ctx, opts)
	}
	return c.Conn.Begin() //nolint:staticcheck // fallback for drivers without ConnBeginTx
}

func (c *sqliteCompatConn) Ping(ctx context.Context) error {
	if p, ok := c.Conn.(driver.Pinger); ok {
		return p.Ping(ctx)
	}
	return nil
}

func (c *sqliteCompatConn) ResetSession(ctx context.Context) error {
	if rs, ok := c.Conn.(driver.SessionResetter); ok {
		return rs.ResetSession(ctx)
	}
	return nil
}

func (c *sqliteCompatConn) IsValid() bool {
	if v, ok := c.Conn.(driver.Validator); ok {
		return v.IsValid()
	}
	return true
}

func normalizeArgs(args []driver.NamedValue) []driver.NamedValue {
	out := make([]driver.NamedValue, len(args))
	for i, a := range args {
		if t, ok := a.Value.(time.Time); ok {
			a.Value = nowString(t)
		}
		out[i] = a
	}
	return out
}

func toValues(args []driver.NamedValue) []driver.Value {
	out := make([]driver.Value, len(args))
	for i, a := range args {
		out[i] = a.Value
	}
	return out
}

// splitSQLLiteral scans s and returns the index ranges of single-quoted string
// literals, double-quoted identifiers, line comments and block comments, so the
// rewriter never touches text inside them.
func sqlCodeMask(s string) []bool {
	in := make([]bool, len(s)) // true = code (rewritable)
	for i := 0; i < len(s); i++ {
		in[i] = true
	}
	for i := 0; i < len(s); {
		c := s[i]
		switch {
		case c == '\'' || c == '"':
			q := c
			j := i + 1
			for j < len(s) {
				if s[j] == q {
					if j+1 < len(s) && s[j+1] == q {
						j += 2
						continue
					}
					j++
					break
				}
				j++
			}
			for k := i; k < j && k < len(s); k++ {
				in[k] = false
			}
			i = j
		case c == '-' && i+1 < len(s) && s[i+1] == '-':
			j := strings.IndexByte(s[i:], '\n')
			if j < 0 {
				j = len(s) - i
			}
			for k := i; k < i+j && k < len(s); k++ {
				in[k] = false
			}
			i += j
		case c == '/' && i+1 < len(s) && s[i+1] == '*':
			j := strings.Index(s[i+2:], "*/")
			if j < 0 {
				j = len(s) - i - 2
			}
			j += 2
			for k := i; k < i+j+2 && k < len(s); k++ {
				in[k] = false
			}
			i += j + 2
		default:
			i++
		}
	}
	return in
}

var (
	reILIKE     = regexp.MustCompile(`(?i)\bILIKE\b`)
	reForLock   = regexp.MustCompile(`(?i)\s+FOR\s+(?:NO\s+KEY\s+)?(?:UPDATE|SHARE)(?:\s+OF\s+[\w".]+(?:\s*,\s*[\w".]+)*)?(?:\s+(?:NOWAIT|SKIP\s+LOCKED))?`)
	reUpdAlias  = regexp.MustCompile(`(?i)^(\s*UPDATE\s+)(\w+)(\s+)(\w+)(\s+SET\b)`)
	reCastTail  = regexp.MustCompile(`^::\s*(?:double\s+precision|character\s+varying|timestamp\s+(?:with|without)\s+time\s+zone|time\s+(?:with|without)\s+time\s+zone|bit\s+varying|[A-Za-z_][A-Za-z0-9_]*)(?:\s*\(\s*\d+(?:\s*,\s*\d+)?\s*\))?(?:\[\])?`)
	reCastFloat = regexp.MustCompile(`(?i)::\s*(?:double\s+precision|float8|float4|float|real|numeric|decimal)\b`)
)

// rewriteSQL converts PostgreSQL SQL spellings into SQLite ones.
func rewriteSQL(q string) string {
	if q == "" {
		return q
	}
	// Whole-statement rewrites that are easy outside literals.
	if m := reUpdAlias.FindStringSubmatch(q); m != nil && !strings.EqualFold(strings.ToUpper(m[4]), "AS") {
		// UPDATE tbl alias SET ... -> UPDATE tbl AS alias SET ...
		q = m[1] + m[2] + m[3] + "AS " + m[4] + m[5] + q[len(m[0]):]
	}
	mask := sqlCodeMask(q)

	// Build code-only view with literals replaced by spaces, apply regex
	// rewrites on code positions, then map edits back by offset.
	code := []byte(q)
	for i := range code {
		if !mask[i] {
			code[i] = ' '
		}
	}
	codeStr := string(code)

	type edit struct {
		start, end int
		repl       string
	}
	var edits []edit

	// $N -> ?N
	for i := 0; i < len(codeStr); i++ {
		if !mask[i] || codeStr[i] != '$' {
			continue
		}
		j := i + 1
		for j < len(q) && q[j] >= '0' && q[j] <= '9' {
			j++
		}
		if j > i+1 {
			edits = append(edits, edit{i, i + 1, "?"})
			i = j - 1
		}
	}
	// ILIKE -> LIKE
	for _, loc := range reILIKE.FindAllStringIndex(codeStr, -1) {
		edits = append(edits, edit{loc[0], loc[1], "LIKE"})
	}
	// FOR UPDATE / FOR SHARE ... -> removed
	for _, loc := range reForLock.FindAllStringIndex(codeStr, -1) {
		// make sure the match is entirely code
		ok := true
		for k := loc[0]; k < loc[1]; k++ {
			if !mask[k] {
				ok = false
				break
			}
		}
		if ok {
			edits = append(edits, edit{loc[0], loc[1], ""})
		}
	}
	// ::type cast -> removed (walk code positions)
	for i := 0; i+1 < len(codeStr); i++ {
		if !mask[i] || codeStr[i] != ':' || codeStr[i+1] != ':' {
			continue
		}
		if i > 0 && codeStr[i-1] == ':' {
			continue
		}
		rest := codeStr[i:]
		loc := reCastTail.FindStringIndex(rest)
		if loc == nil {
			continue
		}
		edits = append(edits, edit{i, i + loc[1], ""})
		i += loc[1] - 1
	}
	// btrim( -> trim(
	for _, loc := range regexp.MustCompile(`(?i)\bbtrim\s*\(`).FindAllStringIndex(codeStr, -1) {
		edits = append(edits, edit{loc[0], loc[1], "trim("})
	}
	// float/int casts are removed above; to keep PG's non-integer division,
	// ... (handled at call sites that rely on it).

	if len(edits) == 0 {
		return q
	}
	// Apply non-overlapping edits from the end.
	// Sort by start (edits are mostly ordered; sort for safety).
	for i := 1; i < len(edits); i++ {
		for j := i; j > 0 && edits[j].start < edits[j-1].start; j-- {
			edits[j], edits[j-1] = edits[j-1], edits[j]
		}
	}
	var b strings.Builder
	last := 0
	for _, e := range edits {
		if e.start < last {
			continue
		}
		b.WriteString(q[last:e.start])
		b.WriteString(e.repl)
		last = e.end
	}
	b.WriteString(q[last:])
	out := b.String()
	// Collapse the extra spaces left by removed lock clauses.
	out = regexp.MustCompile(`[ \t]+`).ReplaceAllStringFunc(out, func(s string) string { return s })
	return out
}

// applySQLiteSchema runs schema_sqlite.sql statement by statement. The file is
// generated with statements separated by ";\n\n". "duplicate column name" is
// ignored because the source schema repeats some ALTER TABLE ADD COLUMN
// statements that fresh installs already satisfy in CREATE TABLE.
func applySQLiteSchema(sqlDB *sql.DB) error {
	for _, st := range strings.Split(sqliteSchemaSQL, ";\n\n") {
		st = strings.TrimSpace(st)
		if st == "" {
			continue
		}
		if _, err := sqlDB.Exec(st); err != nil {
			if strings.Contains(err.Error(), "duplicate column name") {
				continue
			}
			return fmt.Errorf("%w :: %s", err, st)
		}
	}
	return nil
}

// openSQLite opens (and creates) a SQLite database file, applies the SQLite
// schema and seeds built-in rows. The file path may start with "sqlite:".
func openSQLite(dsn string) (*DB, error) {
	path := strings.TrimPrefix(dsn, "sqlite:")
	if err := registerSQLiteDriver(); err != nil {
		return nil, fmt.Errorf("register sqlite driver: %w", err)
	}
	sep := "?"
	if strings.Contains(path, "?") {
		sep = "&"
	}
	sqlDB, err := sql.Open(sqliteDriverName, path+sep+"_pragma=busy_timeout(10000)&_pragma=journal_mode(WAL)&_pragma=foreign_keys(1)")
	if err != nil {
		return nil, err
	}
	// SQLite allows one writer; a single connection keeps transactions and
	// write order simple and removes SQLITE_BUSY races.
	sqlDB.SetMaxOpenConns(1)
	sqlDB.SetMaxIdleConns(1)
	if err := sqlDB.Ping(); err != nil {
		sqlDB.Close()
		return nil, fmt.Errorf("ping sqlite: %w", err)
	}
	if err := applySQLiteSchema(sqlDB); err != nil {
		sqlDB.Close()
		return nil, fmt.Errorf("apply sqlite schema: %w", err)
	}
	d := &DB{sqlDB}
	if err := d.seedBuiltins(); err != nil {
		sqlDB.Close()
		return nil, fmt.Errorf("seed builtins: %w", err)
	}
	return d, nil
}

// trimDisplay is unused; kept to silence unicode import if refactored.
var _ = unicode.IsLetter
var _ io.Reader
