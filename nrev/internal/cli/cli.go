package cli

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/ggfarmco/diffview.nvim/nrev/internal/files"
	"github.com/ggfarmco/diffview.nvim/nrev/internal/render"
	"github.com/ggfarmco/diffview.nvim/nrev/internal/store"
)

var Now = time.Now

const usage = "usage: nrev add|list|files|reply|resolve|reopen|delete|sent|reviewed|prune"

const filesSchema = 1

type filesReply struct {
	Schema int          `json:"schema"`
	Files  []files.File `json:"files"`
}

func Run(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 {
		fmt.Fprintln(stderr, usage)
		return 1
	}
	var err error
	switch cmd, rest := args[0], args[1:]; cmd {
	case "add":
		err = runAdd(rest, stdout)
	case "list":
		err = runList(rest, stdout)
	case "files":
		err = runFiles(rest, stdout)
	case "sent":
		err = runSent(rest, stdout)
	case "reply":
		err = runReply(rest, stdout)
	case "resolve":
		err = runStatus(rest, "resolve")
	case "reopen":
		err = runStatus(rest, "reopen")
	case "delete":
		err = runStatus(rest, "delete")
	case "reviewed":
		err = runReviewed(rest, stdout)
	case "prune":
		err = runPrune(rest, stdout)
	default:
		err = fmt.Errorf("unknown command %q\n%s", cmd, usage)
	}
	if err != nil {
		fmt.Fprintln(stderr, "nrev:", err)
		return 1
	}
	return 0
}

func resolveDBPath(dbPath string) (string, error) {
	if dbPath != "" {
		return dbPath, nil
	}
	out, err := exec.Command("git", "rev-parse", "--git-dir").Output()
	if err != nil {
		return "", fmt.Errorf("not in a git repository")
	}
	return filepath.Join(strings.TrimSpace(string(out)), "review.db"), nil
}

func open(dbPath string) (*store.Store, error) {
	path, err := resolveDBPath(dbPath)
	if err != nil {
		return nil, err
	}
	return openPath(path)
}

func openPath(path string) (*store.Store, error) {
	s, err := store.Open(path)
	if err != nil {
		return nil, err
	}
	s.SetNow(Now)
	return s, nil
}

func relToRepo(file string, skip bool) (string, error) {
	if file == "" || skip {
		return file, nil
	}
	out, err := exec.Command("git", "rev-parse", "--show-toplevel").Output()
	if err != nil {
		return file, nil
	}
	abs, err := filepath.Abs(file)
	if err != nil {
		return "", err
	}
	rel, err := filepath.Rel(strings.TrimSpace(string(out)), abs)
	if err != nil || strings.HasPrefix(rel, "..") {
		return file, nil
	}
	return rel, nil
}

func runAdd(args []string, stdout io.Writer) error {
	fs := flag.NewFlagSet("add", flag.ContinueOnError)
	db := fs.String("db", "", "")
	file := fs.String("file", "", "")
	lineStart := fs.Int64("line-start", 0, "")
	lineEnd := fs.Int64("line-end", 0, "")
	side := fs.String("side", "new", "")
	rev := fs.String("rev", "WORKING", "")
	lineText := fs.String("line-text", "", "")
	typ := fs.String("type", "", "")
	text := fs.String("text", "", "")
	scope := fs.String("scope", "", "")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if *file == "" || *lineStart == 0 || *typ == "" || *text == "" {
		return fmt.Errorf("add requires --file, --line-start, --type, --text")
	}
	rel, err := relToRepo(*file, *db != "")
	if err != nil {
		return err
	}
	s, err := open(*db)
	if err != nil {
		return err
	}
	defer s.Close()
	id, err := s.Add(store.AddParams{
		File: rel, Side: *side, LineStart: *lineStart, LineEnd: *lineEnd,
		Rev: *rev, LineText: *lineText, Type: *typ, Text: *text, Scope: *scope,
	})
	if err != nil {
		return err
	}
	_ = s.AutoGC()
	return json.NewEncoder(stdout).Encode(map[string]int64{"id": id})
}

func runList(args []string, stdout io.Writer) error {
	fs := flag.NewFlagSet("list", flag.ContinueOnError)
	db := fs.String("db", "", "")
	status := fs.String("status", "open", "")
	file := fs.String("file", "", "")
	jsonOut := fs.Bool("json", false, "")
	mdOut := fs.Bool("md", false, "")
	var scope *string
	fs.Func("scope", "", func(v string) error {
		scope = &v
		return nil
	})
	if err := fs.Parse(args); err != nil {
		return err
	}
	if !*jsonOut && !*mdOut {
		return fmt.Errorf("list requires --json or --md")
	}
	path, err := resolveDBPath(*db)
	if err != nil {
		return err
	}
	if _, statErr := os.Stat(path); os.IsNotExist(statErr) {
		if *jsonOut {
			return render.JSON(stdout, nil)
		}
		return nil
	}
	rel, err := relToRepo(*file, *db != "")
	if err != nil {
		return err
	}
	s, err := openPath(path)
	if err != nil {
		return err
	}
	defer s.Close()
	cs, err := s.List(store.ListFilter{Status: *status, File: rel, Scope: scope})
	if err != nil {
		return err
	}
	if *jsonOut {
		return render.JSON(stdout, cs)
	}
	return render.Markdown(stdout, cs)
}

func runStatus(args []string, verb string) error {
	if len(args) == 0 {
		return fmt.Errorf("%s requires an id", verb)
	}
	id, err := strconv.ParseInt(args[0], 10, 64)
	if err != nil {
		return fmt.Errorf("invalid id %q", args[0])
	}
	fs := flag.NewFlagSet(verb, flag.ContinueOnError)
	db := fs.String("db", "", "")
	note := fs.String("note", "", "")
	if err := fs.Parse(args[1:]); err != nil {
		return err
	}
	s, err := open(*db)
	if err != nil {
		return err
	}
	defer s.Close()
	switch verb {
	case "resolve":
		err = s.Resolve(id, *note)
	case "reopen":
		err = s.Reopen(id)
	case "delete":
		err = s.Delete(id)
	}
	if err != nil {
		return err
	}
	_ = s.AutoGC()
	return nil
}

func runReply(args []string, stdout io.Writer) error {
	if len(args) == 0 {
		return fmt.Errorf("reply requires an id")
	}
	id, err := strconv.ParseInt(args[0], 10, 64)
	if err != nil {
		return fmt.Errorf("invalid id %q", args[0])
	}
	fs := flag.NewFlagSet("reply", flag.ContinueOnError)
	db := fs.String("db", "", "")
	text := fs.String("text", "", "")
	author := fs.String("author", "agent", "")
	if err := fs.Parse(args[1:]); err != nil {
		return err
	}
	if strings.TrimSpace(*text) == "" {
		return fmt.Errorf("reply requires --text")
	}
	s, err := open(*db)
	if err != nil {
		return err
	}
	defer s.Close()
	rid, err := s.Reply(id, *author, *text)
	if err != nil {
		return err
	}
	return json.NewEncoder(stdout).Encode(map[string]int64{"id": rid})
}

func runSent(args []string, stdout io.Writer) error {
	n := slices.IndexFunc(args, func(a string) bool { return strings.HasPrefix(a, "-") })
	if n < 0 {
		n = len(args)
	}
	ids, rest := args[:n], args[n:]
	fs := flag.NewFlagSet("sent", flag.ContinueOnError)
	db := fs.String("db", "", "")
	to := fs.String("to", "", "")
	if err := fs.Parse(rest); err != nil {
		return err
	}
	if len(ids) == 0 || *to == "" {
		return fmt.Errorf("sent requires ID@UPDATED_AT and --to")
	}
	items := make([]store.SentItem, 0, len(ids))
	for _, v := range ids {
		num, at, ok := strings.Cut(v, "@")
		id, err := strconv.ParseInt(num, 10, 64)
		if err != nil || !ok || at == "" {
			return fmt.Errorf("invalid item %q, want ID@UPDATED_AT", v)
		}
		items = append(items, store.SentItem{ID: id, UpdatedAt: at})
	}
	s, err := open(*db)
	if err != nil {
		return err
	}
	defer s.Close()
	marked, err := s.Sent(items, *to)
	if err != nil {
		return err
	}
	return json.NewEncoder(stdout).Encode(map[string][]int64{"marked": marked})
}

func runFiles(args []string, stdout io.Writer) error {
	fs := flag.NewFlagSet("files", flag.ContinueOnError)
	db := fs.String("db", "", "")
	base := fs.String("base", "", "")
	head := fs.String("head", "", "")
	scope := fs.String("scope", "", "")
	jsonOut := fs.Bool("json", false, "")
	var generated, tests []string
	fs.Func("generated", "", func(v string) error {
		generated = append(generated, v)
		return nil
	})
	fs.Func("tests", "", func(v string) error {
		tests = append(tests, v)
		return nil
	})
	if err := fs.Parse(args); err != nil {
		return err
	}
	if !*jsonOut || *base == "" {
		return fmt.Errorf("files requires --base and --json")
	}
	top, err := exec.Command("git", "rev-parse", "--show-toplevel").Output()
	if err != nil {
		return fmt.Errorf("not in a git repository")
	}
	path, err := resolveDBPath(*db)
	if err != nil {
		return err
	}
	list, err := files.Read(context.Background(), files.Options{
		Repo: strings.TrimSuffix(string(top), "\n"), Base: *base, Head: *head, Generated: generated, Tests: tests,
	})
	if err != nil {
		return err
	}
	if _, statErr := os.Stat(path); statErr == nil {
		marks, err := store.ReadMarks(path, *scope)
		if err != nil {
			return err
		}
		files.Mark(list, marks, *head != "")
	}
	if list == nil {
		list = []files.File{}
	}
	return json.NewEncoder(stdout).Encode(filesReply{Schema: filesSchema, Files: list})
}

func runReviewed(args []string, stdout io.Writer) error {
	if len(args) == 0 {
		return fmt.Errorf("reviewed requires set|unset|list")
	}
	sub, rest := args[0], args[1:]
	var file string
	if sub == "set" || sub == "unset" {
		if len(rest) == 0 || strings.HasPrefix(rest[0], "-") {
			return fmt.Errorf("reviewed %s requires FILE", sub)
		}
		file, rest = rest[0], rest[1:]
	}
	fs := flag.NewFlagSet("reviewed", flag.ContinueOnError)
	db := fs.String("db", "", "")
	contentID := fs.String("content-id", "", "")
	if err := fs.Parse(rest); err != nil {
		return err
	}
	switch sub {
	case "set", "unset":
		if *contentID == "" {
			return fmt.Errorf("--content-id is required")
		}
		rel, err := relToRepo(file, *db != "")
		if err != nil {
			return err
		}
		s, err := open(*db)
		if err != nil {
			return err
		}
		defer s.Close()
		if err := s.SetReviewed(rel, *contentID, sub == "set"); err != nil {
			return err
		}
		_ = s.AutoGC()
		return nil
	case "list":
		path, err := resolveDBPath(*db)
		if err != nil {
			return err
		}
		if _, statErr := os.Stat(path); os.IsNotExist(statErr) {
			return nil
		}
		s, err := openPath(path)
		if err != nil {
			return err
		}
		defer s.Close()
		rows, err := s.ListReviewed()
		if err != nil {
			return err
		}
		for _, r := range rows {
			fmt.Fprintf(stdout, "%s\t%s\n", r.File, r.ContentID)
		}
		return nil
	default:
		return fmt.Errorf("reviewed: unknown subcommand %q", sub)
	}
}

func runPrune(args []string, stdout io.Writer) error {
	fs := flag.NewFlagSet("prune", flag.ContinueOnError)
	db := fs.String("db", "", "")
	resolved := fs.String("resolved-older-than", "30d", "")
	reviewed := fs.String("reviewed-older-than", "60d", "")
	if err := fs.Parse(args); err != nil {
		return err
	}
	rTTL, err := parseDur(*resolved)
	if err != nil {
		return err
	}
	vTTL, err := parseDur(*reviewed)
	if err != nil {
		return err
	}
	s, err := open(*db)
	if err != nil {
		return err
	}
	defer s.Close()
	res, err := s.Prune(rTTL, vTTL)
	if err != nil {
		return err
	}
	fmt.Fprintf(stdout, "pruned %d comments, %d reviewed entries\n", res.Comments, res.Reviewed)
	return nil
}

func parseDur(v string) (time.Duration, error) {
	if strings.HasSuffix(v, "d") {
		n, err := strconv.Atoi(strings.TrimSuffix(v, "d"))
		if err != nil {
			return 0, fmt.Errorf("invalid duration %q", v)
		}
		return time.Duration(n) * 24 * time.Hour, nil
	}
	return time.ParseDuration(v)
}
