package store

import (
	"database/sql"
	"net/url"
)

const (
	reviewedVersion = 2
	scopeVersion    = 4
)

type Marks struct {
	Reviewed []Reviewed
	Open     map[string]int
}

func ReadMarks(path, scope string) (Marks, error) {
	marks := Marks{Open: map[string]int{}}
	file := url.URL{Scheme: "file", Opaque: (&url.URL{Path: path}).EscapedPath(), RawQuery: "mode=ro"}
	db, err := sql.Open("sqlite", file.String())
	if err != nil {
		return marks, err
	}
	defer db.Close()
	db.SetMaxOpenConns(1)
	if _, err := db.Exec("PRAGMA busy_timeout=2000"); err != nil {
		return marks, err
	}
	var v int
	if err := db.QueryRow("PRAGMA user_version").Scan(&v); err != nil {
		return marks, err
	}
	if v < reviewedVersion {
		return marks, nil
	}
	if marks.Reviewed, err = (&Store{db: db}).ListReviewed(); err != nil {
		return marks, err
	}
	if v < scopeVersion && scope != "" {
		return marks, nil
	}
	q, args := "SELECT file, COUNT(*) FROM comments WHERE status = 'open'", []any(nil)
	if v >= scopeVersion {
		q, args = q+" AND scope = ?", append(args, scope)
	}
	rows, err := db.Query(q+" GROUP BY file", args...)
	if err != nil {
		return marks, err
	}
	defer rows.Close()
	for rows.Next() {
		var name string
		var n int
		if err := rows.Scan(&name, &n); err != nil {
			return marks, err
		}
		marks.Open[name] = n
	}
	return marks, rows.Err()
}
