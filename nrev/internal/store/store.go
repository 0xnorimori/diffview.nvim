package store

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"time"

	_ "modernc.org/sqlite"
)

const schemaVersion = 4

var ErrNotFound = errors.New("comment not found")

var ReplyAuthors = map[string]bool{"user": true, "agent": true}

var CommentTypes = map[string]bool{
	"issue":      true,
	"suggestion": true,
	"question":   true,
	"note":       true,
	"praise":     true,
}

type Store struct {
	db  *sql.DB
	now func() time.Time
}

type Comment struct {
	ID         int64   `json:"id"`
	File       string  `json:"file"`
	Side       string  `json:"side"`
	LineStart  int64   `json:"line_start"`
	LineEnd    int64   `json:"line_end"`
	Rev        string  `json:"rev"`
	LineText   string  `json:"line_text"`
	Type       string  `json:"type"`
	Text       string  `json:"text"`
	Status     string  `json:"status"`
	Resolution *string `json:"resolution"`
	Scope      string  `json:"scope,omitempty"`
	Sent       string  `json:"sent,omitempty"`
	Replies    []Reply `json:"replies,omitempty"`
	CreatedAt  string  `json:"created_at"`
	UpdatedAt  string  `json:"updated_at"`
}

type Reply struct {
	ID        int64  `json:"id"`
	Author    string `json:"author"`
	Text      string `json:"text"`
	CreatedAt string `json:"created_at"`
}

type AddParams struct {
	File      string
	Side      string
	LineStart int64
	LineEnd   int64
	Rev       string
	LineText  string
	Type      string
	Text      string
	Scope     string
}

type ListFilter struct {
	Status string
	File   string
	Scope  *string
}

type SentItem struct {
	ID        int64
	UpdatedAt string
}

func Open(path string) (*Store, error) {
	db, err := sql.Open("sqlite", path)
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(1)
	s := &Store{db: db, now: time.Now}
	if _, err := db.Exec("PRAGMA busy_timeout=5000"); err != nil {
		db.Close()
		return nil, err
	}
	var mode string
	if err := db.QueryRow("PRAGMA journal_mode=DELETE").Scan(&mode); err != nil {
		db.Close()
		return nil, err
	}
	if mode != "delete" {
		db.Close()
		return nil, fmt.Errorf("journal mode stays %s", mode)
	}
	if err := s.migrate(); err != nil {
		db.Close()
		return nil, err
	}
	return s, nil
}

func (s *Store) SetNow(now func() time.Time) { s.now = now }

func (s *Store) Close() error { return s.db.Close() }

func (s *Store) ts() string { return s.now().UTC().Format(time.RFC3339Nano) }

func (s *Store) migrate() error {
	var v int
	if err := s.db.QueryRow("PRAGMA user_version").Scan(&v); err != nil {
		return err
	}
	if v >= schemaVersion {
		return nil
	}
	ctx := context.Background()
	conn, err := s.db.Conn(ctx)
	if err != nil {
		return err
	}
	defer conn.Close()
	if _, err := conn.ExecContext(ctx, "BEGIN IMMEDIATE"); err != nil {
		return err
	}
	committed := false
	defer func() {
		if !committed {
			conn.ExecContext(ctx, "ROLLBACK")
		}
	}()
	if err := conn.QueryRowContext(ctx, "PRAGMA user_version").Scan(&v); err != nil {
		return err
	}
	if v >= schemaVersion {
		return nil
	}
	if v < 2 {
		if _, err := conn.ExecContext(ctx, `
CREATE TABLE IF NOT EXISTS comments (
  id          INTEGER PRIMARY KEY AUTOINCREMENT,
  file        TEXT NOT NULL,
  side        TEXT NOT NULL DEFAULT 'new' CHECK (side IN ('old','new')),
  line_start  INTEGER NOT NULL,
  line_end    INTEGER NOT NULL,
  rev         TEXT NOT NULL,
  line_text   TEXT NOT NULL,
  type        TEXT NOT NULL CHECK (type IN ('issue','suggestion','question','note','praise')),
  text        TEXT NOT NULL,
  status      TEXT NOT NULL DEFAULT 'open' CHECK (status IN ('open','resolved')),
  resolution  TEXT,
  created_at  TEXT NOT NULL,
  updated_at  TEXT NOT NULL
);
DROP TABLE IF EXISTS reviewed;
CREATE TABLE reviewed (
  file        TEXT NOT NULL,
  content_id  TEXT NOT NULL,
  reviewed_at TEXT NOT NULL,
  PRIMARY KEY (file, content_id)
);
CREATE TABLE IF NOT EXISTS meta (
  key   TEXT PRIMARY KEY,
  value TEXT NOT NULL
);
PRAGMA user_version = 2;
`); err != nil {
			return err
		}
	}
	if v < 3 {
		if _, err := conn.ExecContext(ctx, `
CREATE TABLE IF NOT EXISTS replies (
  id          INTEGER PRIMARY KEY AUTOINCREMENT,
  comment_id  INTEGER NOT NULL,
  author      TEXT NOT NULL CHECK (author IN ('user','agent')),
  text        TEXT NOT NULL,
  created_at  TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS replies_comment ON replies (comment_id, id);
PRAGMA user_version = 3;
`); err != nil {
			return err
		}
	}
	if _, err := conn.ExecContext(ctx, `
ALTER TABLE comments ADD COLUMN scope TEXT NOT NULL DEFAULT '';
ALTER TABLE comments ADD COLUMN sent TEXT NOT NULL DEFAULT '';
PRAGMA user_version = 4;
`); err != nil {
		return err
	}
	if _, err := conn.ExecContext(ctx, "COMMIT"); err != nil {
		return err
	}
	committed = true
	return nil
}

func (s *Store) Add(p AddParams) (int64, error) {
	if !CommentTypes[p.Type] {
		return 0, fmt.Errorf("invalid type %q", p.Type)
	}
	if p.Side == "" {
		p.Side = "new"
	}
	if p.LineEnd < p.LineStart {
		p.LineEnd = p.LineStart
	}
	ts := s.ts()
	res, err := s.db.Exec(
		`INSERT INTO comments (file, side, line_start, line_end, rev, line_text, type, text, scope, status, resolution, created_at, updated_at)
		 VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 'open', NULL, ?, ?)`,
		p.File, p.Side, p.LineStart, p.LineEnd, p.Rev, p.LineText, p.Type, p.Text, p.Scope, ts, ts,
	)
	if err != nil {
		return 0, err
	}
	return res.LastInsertId()
}

func (s *Store) List(f ListFilter) ([]Comment, error) {
	q := "SELECT id, file, side, line_start, line_end, rev, line_text, type, text, status, resolution, scope, sent, created_at, updated_at FROM comments WHERE 1=1"
	var args []any
	if f.Status != "" && f.Status != "all" {
		q += " AND status = ?"
		args = append(args, f.Status)
	}
	if f.File != "" {
		q += " AND file = ?"
		args = append(args, f.File)
	}
	if f.Scope != nil {
		q += " AND scope = ?"
		args = append(args, *f.Scope)
	}
	q += " ORDER BY file, line_start, id"
	rows, err := s.db.Query(q, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []Comment
	for rows.Next() {
		var c Comment
		if err := rows.Scan(&c.ID, &c.File, &c.Side, &c.LineStart, &c.LineEnd, &c.Rev, &c.LineText, &c.Type, &c.Text, &c.Status, &c.Resolution, &c.Scope, &c.Sent, &c.CreatedAt, &c.UpdatedAt); err != nil {
			return nil, err
		}
		out = append(out, c)
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	rows.Close()
	return out, s.attachReplies(out)
}

func (s *Store) attachReplies(cs []Comment) error {
	if len(cs) == 0 {
		return nil
	}
	at := make(map[int64]int, len(cs))
	for i, c := range cs {
		at[c.ID] = i
	}
	rows, err := s.db.Query("SELECT id, comment_id, author, text, created_at FROM replies ORDER BY comment_id, id")
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		var r Reply
		var cid int64
		if err := rows.Scan(&r.ID, &cid, &r.Author, &r.Text, &r.CreatedAt); err != nil {
			return err
		}
		if i, ok := at[cid]; ok {
			cs[i].Replies = append(cs[i].Replies, r)
		}
	}
	return rows.Err()
}

func (s *Store) Reply(id int64, author, text string) (int64, error) {
	if !ReplyAuthors[author] {
		return 0, fmt.Errorf("invalid author %q", author)
	}
	tx, err := s.db.Begin()
	if err != nil {
		return 0, err
	}
	defer tx.Rollback()
	ts := s.ts()
	var status string
	var resolution *string
	var resolvedAt string
	err = tx.QueryRow("SELECT status, resolution, updated_at FROM comments WHERE id = ?", id).Scan(&status, &resolution, &resolvedAt)
	if errors.Is(err, sql.ErrNoRows) {
		return 0, ErrNotFound
	}
	if err != nil {
		return 0, err
	}
	if author == "user" && status == "resolved" {
		if resolution != nil {
			if _, err := tx.Exec("INSERT INTO replies (comment_id, author, text, created_at) VALUES (?, 'agent', ?, ?)", id, *resolution, resolvedAt); err != nil {
				return 0, err
			}
		}
		if _, err := tx.Exec("UPDATE comments SET status = 'open', resolution = NULL, sent = '', updated_at = ? WHERE id = ?", ts, id); err != nil {
			return 0, err
		}
	} else if _, err := tx.Exec("UPDATE comments SET updated_at = ? WHERE id = ?", ts, id); err != nil {
		return 0, err
	}
	res, err := tx.Exec("INSERT INTO replies (comment_id, author, text, created_at) VALUES (?, ?, ?, ?)", id, author, text, ts)
	if err != nil {
		return 0, err
	}
	rid, err := res.LastInsertId()
	if err != nil {
		return 0, err
	}
	return rid, tx.Commit()
}

func (s *Store) Resolve(id int64, note string) error {
	var n *string
	if note != "" {
		n = &note
	}
	return s.updateStatus(id, "resolved", n)
}

func (s *Store) Reopen(id int64) error {
	res, err := s.db.Exec("UPDATE comments SET status = 'open', resolution = NULL, sent = '', updated_at = ? WHERE id = ?", s.ts(), id)
	if err != nil {
		return err
	}
	return oneRow(res)
}

func (s *Store) Sent(items []SentItem, to string) ([]int64, error) {
	tx, err := s.db.Begin()
	if err != nil {
		return nil, err
	}
	defer tx.Rollback()
	ts := s.ts()
	marked := []int64{}
	for _, it := range items {
		res, err := tx.Exec(
			"UPDATE comments SET status = 'resolved', sent = ?, updated_at = ? WHERE id = ? AND status = 'open' AND updated_at = ?",
			to, ts, it.ID, it.UpdatedAt,
		)
		if err != nil {
			return nil, err
		}
		n, err := res.RowsAffected()
		if err != nil {
			return nil, err
		}
		if n > 0 {
			marked = append(marked, it.ID)
		}
	}
	return marked, tx.Commit()
}

func (s *Store) Delete(id int64) error {
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if _, err := tx.Exec("DELETE FROM replies WHERE comment_id = ?", id); err != nil {
		return err
	}
	res, err := tx.Exec("DELETE FROM comments WHERE id = ?", id)
	if err != nil {
		return err
	}
	if err := oneRow(res); err != nil {
		return err
	}
	return tx.Commit()
}

func (s *Store) updateStatus(id int64, status string, note *string) error {
	res, err := s.db.Exec("UPDATE comments SET status = ?, resolution = ?, updated_at = ? WHERE id = ?", status, note, s.ts(), id)
	if err != nil {
		return err
	}
	return oneRow(res)
}

func oneRow(res sql.Result) error {
	n, err := res.RowsAffected()
	if err != nil {
		return err
	}
	if n == 0 {
		return ErrNotFound
	}
	return nil
}
