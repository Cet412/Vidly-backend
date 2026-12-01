package api

import (
	"os"
	"path/filepath"
	"testing"
)

func TestListMediaFilesIgnoresNonMedia(t *testing.T) {
	dir := t.TempDir()
	write := func(name string) {
		t.Helper()
		if err := os.WriteFile(filepath.Join(dir, name), []byte("x"), 0o600); err != nil {
			t.Fatalf("write %s: %v", name, err)
		}
	}

	write("cookies.txt")
	write("metadata.json")
	write("b.jpg")
	write("a.PNG")

	got, err := listMediaFiles(dir)
	if err != nil {
		t.Fatalf("listMediaFiles: %v", err)
	}
	if len(got) != 2 {
		t.Fatalf("want 2 media files, got %d: %v", len(got), got)
	}
	if filepath.Base(got[0]) != "a.PNG" || filepath.Base(got[1]) != "b.jpg" {
		t.Fatalf("unexpected media files: %v", got)
	}
}

func TestIsCookieError(t *testing.T) {
	cases := []struct {
		in   string
		want bool
	}{
		{"There is no video in this post", false},
		{"HTTP Error 403: Forbidden", true},
		{"Please log in to continue", true},
		{"downloaded 123 bytes", false},
	}
	for _, c := range cases {
		if got := isCookieError([]byte(c.in)); got != c.want {
			t.Errorf("isCookieError(%q) = %v, want %v", c.in, got, c.want)
		}
	}
}
