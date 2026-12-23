package files

import (
	"regexp"
	"strings"
)

const (
	Code      = "code"
	Test      = "test"
	Generated = "generated"

	headerLines = 5
)

var (
	header = regexp.MustCompile(`^// Code generated .* DO NOT EDIT\.$`)

	tests = []string{
		"*_test.go", "*Tests.swift", "*Test.swift", "*_spec.lua",
		"*.test.{ts,tsx,js,jsx}", "*.spec.{ts,tsx,js,jsx}", "test_*.py", "*_test.py",
		"test/", "tests/", "__tests__/", "testdata/",
	}
	generated = []string{
		"go.sum", "package-lock.json", "pnpm-lock.yaml", "yarn.lock", "Package.resolved",
		"Cargo.lock", "*-lock.json", "*-lock.yaml",
		"vendor/", "node_modules/", "bower_components/", "jspm_packages/", "Pods/",
		"Carthage/", ".venv/", "venv/", "site-packages/",
	}
)

type rules struct {
	generated []pattern
	tests     []pattern
}

type pattern struct {
	re        *regexp.Regexp
	dir, full bool
}

type attrs struct {
	generated, test bool
}

func newRules(moreGenerated, moreTests []string) rules {
	return rules{
		generated: compile(generated, moreGenerated),
		tests:     compile(tests, moreTests),
	}
}

func (r rules) kind(path string, a attrs) string {
	if a.generated || matchAny(r.generated, path) {
		return Generated
	}
	if a.test || matchAny(r.tests, path) {
		return Test
	}
	return Code
}

func compile(lists ...[]string) []pattern {
	var out []pattern
	for _, list := range lists {
		for _, glob := range list {
			name, dir := strings.CutSuffix(glob, "/")
			re, err := regexp.Compile(expr(name))
			if err != nil {
				continue
			}
			out = append(out, pattern{re: re, dir: dir, full: !dir && strings.Contains(name, "/")})
		}
	}
	return out
}

func matchAny(list []pattern, path string) bool {
	segments := strings.Split(path, "/")
	last := len(segments) - 1
	for _, p := range list {
		switch {
		case p.full:
			if p.re.MatchString(path) {
				return true
			}
		case !p.dir:
			if p.re.MatchString(segments[last]) {
				return true
			}
		default:
			for _, s := range segments[:last] {
				if p.re.MatchString(s) {
					return true
				}
			}
		}
	}
	return false
}

func expr(glob string) string {
	var b strings.Builder
	b.WriteString("^")
	depth := 0
	for i := 0; i < len(glob); i++ {
		switch c := glob[i]; {
		case strings.HasPrefix(glob[i:], "**/"):
			b.WriteString("(?:.*/)?")
			i += 2
		case strings.HasPrefix(glob[i:], "**"):
			b.WriteString(".*")
			i++
		case c == '*':
			b.WriteString("[^/]*")
		case c == '?':
			b.WriteString("[^/]")
		case c == '{':
			depth++
			b.WriteString("(?:")
		case c == '}' && depth > 0:
			depth--
			b.WriteString(")")
		case c == ',' && depth > 0:
			b.WriteString("|")
		case c == '[' && strings.IndexByte(glob[i:], ']') > 1:
			end := i + strings.IndexByte(glob[i:], ']')
			set := glob[i+1 : end]
			if not, ok := strings.CutPrefix(set, "!"); ok {
				set = "^" + not
			}
			b.WriteString("[" + strings.ReplaceAll(set, `\`, `\\`) + "]")
			i = end
		case c < 0x80:
			b.WriteString(regexp.QuoteMeta(string(rune(c))))
		default:
			b.WriteByte(c)
		}
	}
	b.WriteString("$")
	return b.String()
}
