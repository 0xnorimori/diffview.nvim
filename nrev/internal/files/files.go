package files

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"

	"github.com/ggfarmco/diffview.nvim/nrev/internal/store"
)

const (
	deletedID   = "deleted"
	directoryID = "directory"

	maxHeaderBytes = 1 << 20
	maxCountBytes  = 1 << 20
	hashAtOnce     = 8
)

type Options struct {
	Repo      string
	Base      string
	Head      string
	Generated []string
	Tests     []string
}

type File struct {
	Path      string `json:"path"`
	OldPath   string `json:"oldPath,omitempty"`
	Status    string `json:"status"`
	Additions int    `json:"additions"`
	Deletions int    `json:"deletions"`
	Category  string `json:"category"`
	ContentID string `json:"contentId"`
	Reviewed  bool   `json:"reviewed"`
	Stale     bool   `json:"stale"`
	Comments  int    `json:"comments"`
}

func Read(ctx context.Context, o Options) ([]File, error) {
	if o.Base == "" {
		return nil, errors.New("files requires a base")
	}
	g := git{ctx: ctx, repo: o.Repo}
	list, err := g.changed(o.Base, o.Head)
	if err != nil {
		return nil, err
	}
	if o.Head == "" {
		more, err := g.untracked()
		if err != nil {
			return nil, err
		}
		list = append(list, more...)
		g.hashLocal(list)
	}
	marked, err := g.attrs(list)
	if err != nil {
		return nil, err
	}
	withHeader, err := g.headers(list, o.Head != "")
	if err != nil {
		return nil, err
	}
	r := newRules(o.Generated, o.Tests)
	for i, f := range list {
		a := marked[f.Path]
		a.generated = a.generated || withHeader[f.Path]
		list[i].Category = r.kind(f.Path, a)
	}
	return list, nil
}

func Mark(list []File, m store.Marks, commit bool) {
	versions := map[string]map[string]bool{}
	for _, r := range m.Reviewed {
		if versions[r.File] == nil {
			versions[r.File] = map[string]bool{}
		}
		versions[r.File][r.ContentID] = true
	}
	for i, f := range list {
		list[i].Comments = m.Open[f.Path]
		if f.ContentID == "" {
			continue
		}
		list[i].Reviewed = versions[f.Path][f.ContentID]
		list[i].Stale = !commit && !list[i].Reviewed && len(versions[f.Path]) > 0
	}
}

type git struct {
	ctx  context.Context
	repo string
}

func (g git) command(args ...string) *exec.Cmd {
	cmd := exec.CommandContext(g.ctx, "git", args...)
	cmd.Dir = g.repo
	return cmd
}

func (g git) out(stdin string, args ...string) ([]byte, error) {
	cmd := g.command(args...)
	if stdin != "" {
		cmd.Stdin = strings.NewReader(stdin)
	}
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	out, err := cmd.Output()
	if err != nil {
		return nil, fmt.Errorf("git %s: %w: %s", args[0], err, strings.TrimSpace(stderr.String()))
	}
	return out, nil
}

func (g git) changed(base, head string) ([]File, error) {
	args := []string{"diff", "--ignore-submodules", "--raw", "--numstat", "--no-abbrev", "-z", "--end-of-options", base}
	if head != "" {
		args = append(args, head)
	}
	out, err := g.out("", append(args, "--")...)
	if err != nil {
		return nil, err
	}
	return parseDiff(out, head != "")
}

func parseDiff(out []byte, commit bool) ([]File, error) {
	fields := strings.Split(string(out), "\x00")
	next := func() string {
		if len(fields) == 0 {
			return ""
		}
		f := fields[0]
		fields = fields[1:]
		return f
	}
	var list []File
	for len(fields) > 0 && strings.HasPrefix(fields[0], ":") {
		meta := strings.Fields(next())
		if len(meta) != 5 {
			return nil, fmt.Errorf("git diff: unexpected line %q", meta)
		}
		f := File{Path: next(), Status: meta[4][:1]}
		if f.Status == "R" || f.Status == "C" {
			f.OldPath, f.Path = f.Path, next()
		}
		if commit {
			f.ContentID = meta[3]
			if strings.Trim(meta[3], "0") == "" {
				f.ContentID = deletedID
			}
		}
		list = append(list, f)
	}
	at := make(map[string]int, len(list))
	for i, f := range list {
		at[f.Path] = i
	}
	for len(fields) > 0 && fields[0] != "" {
		add, rest, _ := strings.Cut(next(), "\t")
		del, path, _ := strings.Cut(rest, "\t")
		if path == "" {
			next()
			path = next()
		}
		if i, ok := at[path]; ok {
			list[i].Additions, _ = strconv.Atoi(add)
			list[i].Deletions, _ = strconv.Atoi(del)
		}
	}
	return list, nil
}

func (g git) untracked() ([]File, error) {
	show, err := g.command("config", "status.showUntrackedFiles").Output()
	var exit *exec.ExitError
	if err != nil && !errors.As(err, &exit) {
		return nil, err
	}
	if strings.TrimSpace(string(show)) == "no" {
		return nil, nil
	}
	out, err := g.out("", "ls-files", "--others", "--exclude-standard", "-z")
	if err != nil {
		return nil, err
	}
	var list []File
	for path := range strings.SplitSeq(string(out), "\x00") {
		if path != "" {
			list = append(list, File{Path: path, Status: "?", Additions: lineCount(filepath.Join(g.repo, path))})
		}
	}
	return list, nil
}

func (g git) hashLocal(list []File) {
	var at, alone []int
	var paths strings.Builder
	for i, f := range list {
		abs := filepath.Join(g.repo, f.Path)
		stat, err := os.Lstat(abs)
		switch {
		case err != nil:
			list[i].ContentID = deletedID
		case stat.IsDir():
			list[i].ContentID = directoryID
		case !leadsToFile(abs):
		case oneLine(f.Path):
			at = append(at, i)
			paths.WriteString(f.Path + "\n")
		default:
			alone = append(alone, i)
		}
	}
	if len(at) > 0 {
		out, err := g.out(paths.String(), "hash-object", "--stdin-paths")
		if ids := strings.Fields(string(out)); err == nil && len(ids) == len(at) {
			for n, i := range at {
				list[i].ContentID = ids[n]
			}
		} else {
			alone = append(alone, at...)
		}
	}
	slots := make(chan struct{}, hashAtOnce)
	for _, i := range alone {
		slots <- struct{}{}
		go func() {
			defer func() { <-slots }()
			if out, err := g.out("", "hash-object", "--", list[i].Path); err == nil {
				list[i].ContentID = strings.TrimSpace(string(out))
			}
		}()
	}
	for range hashAtOnce {
		slots <- struct{}{}
	}
}

func oneLine(path string) bool {
	return !strings.HasPrefix(path, `"`) && !strings.ContainsAny(path, "\r\n")
}

func leadsToFile(path string) bool {
	stat, err := os.Stat(path)
	return err == nil && stat.Mode().IsRegular()
}

func (g git) attrs(list []File) (map[string]attrs, error) {
	out := map[string]attrs{}
	if len(list) == 0 {
		return out, nil
	}
	var paths strings.Builder
	for _, f := range list {
		paths.WriteString(f.Path + "\x00")
	}
	raw, err := g.out(paths.String(), "check-attr", "-z", "--stdin", "linguist-generated", "diffview-test")
	if err != nil {
		return nil, err
	}
	parts := strings.Split(string(raw), "\x00")
	for i := 0; i+2 < len(parts); i += 3 {
		if v := parts[i+2]; v != "set" && v != "true" {
			continue
		}
		a := out[parts[i]]
		if parts[i+1] == "linguist-generated" {
			a.generated = true
		} else {
			a.test = true
		}
		out[parts[i]] = a
	}
	return out, nil
}

func (g git) headers(list []File, commit bool) (map[string]bool, error) {
	out := map[string]bool{}
	if !commit {
		for _, f := range list {
			if file, err := openRegular(filepath.Join(g.repo, f.Path)); err == nil {
				out[f.Path] = hasHeader(file)
				file.Close()
			}
		}
		return out, nil
	}
	var ids strings.Builder
	var at []string
	for _, f := range list {
		if f.ContentID != deletedID {
			ids.WriteString(f.ContentID + "\n")
			at = append(at, f.Path)
		}
	}
	if len(at) == 0 {
		return out, nil
	}
	cmd := g.command("cat-file", "--batch")
	cmd.Stdin = strings.NewReader(ids.String())
	pipe, err := cmd.StdoutPipe()
	if err != nil {
		return nil, err
	}
	if err := cmd.Start(); err != nil {
		return nil, err
	}
	readErr := readBlobs(bufio.NewReader(pipe), at, out)
	if readErr != nil {
		_, _ = io.Copy(io.Discard, pipe)
	}
	return out, errors.Join(readErr, cmd.Wait())
}

func readBlobs(r *bufio.Reader, paths []string, out map[string]bool) error {
	for _, path := range paths {
		line, err := r.ReadString('\n')
		if err != nil {
			return err
		}
		meta := strings.Fields(line)
		if len(meta) != 3 {
			continue
		}
		size, err := strconv.ParseInt(meta[2], 10, 64)
		if err != nil {
			return err
		}
		blob := io.LimitReader(r, size)
		out[path] = hasHeader(blob)
		if _, err := io.Copy(io.Discard, blob); err != nil {
			return err
		}
		if _, err := r.Discard(1); err != nil {
			return err
		}
	}
	return nil
}

func hasHeader(r io.Reader) bool {
	br := bufio.NewReader(io.LimitReader(r, maxHeaderBytes))
	for range headerLines {
		line, err := br.ReadString('\n')
		if header.MatchString(strings.TrimSuffix(line, "\n")) {
			return true
		}
		if err != nil {
			return false
		}
	}
	return false
}

func openRegular(path string) (*os.File, error) {
	stat, err := os.Lstat(path)
	if err != nil {
		return nil, err
	}
	if !stat.Mode().IsRegular() {
		return nil, os.ErrInvalid
	}
	return os.OpenFile(path, os.O_RDONLY|syscall.O_NONBLOCK, 0)
}

func lineCount(path string) int {
	if stat, err := os.Lstat(path); err == nil && stat.Mode()&os.ModeSymlink != 0 {
		return 1
	}
	f, err := openRegular(path)
	if err != nil {
		return 0
	}
	defer f.Close()
	data, err := io.ReadAll(io.LimitReader(f, maxCountBytes))
	if err != nil || len(data) == 0 || bytes.IndexByte(data, 0) >= 0 {
		return 0
	}
	n := bytes.Count(data, []byte("\n"))
	if data[len(data)-1] != '\n' {
		n++
	}
	return n
}
