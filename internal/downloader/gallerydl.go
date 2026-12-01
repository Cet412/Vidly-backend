package downloader

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"

	"github.com/yourusername/vidly-backend/internal/config"
)

// GalleryDl downloads photo posts (single images and carousels). yt-dlp only
// handles video/audio, so photo-only posts fall back to this tool.
type GalleryDl struct {
	cfg *config.Config
}

func NewGalleryDl(cfg *config.Config) *GalleryDl {
	return &GalleryDl{cfg: cfg}
}

// Download runs gallery-dl with hardened arguments, writing files into destDir.
// A fixed range caps how many carousel items one request can produce.
func (g *GalleryDl) Download(ctx context.Context, url, destDir string) ([]byte, error) {
	args := []string{
		"--config-ignore", // ignore attacker-controlled config files
		"--no-mtime",
		"--range", "1-10", // cap carousel items per request
		"--retries", "2",
		"--http-timeout", "15",
		"-d", destDir,
	}
	if g.cfg.CookiesPath != "" {
		// gallery-dl writes back cookies, so it needs a writable copy. Keep it in
		// its own temp dir: destDir holds the media that gets zipped and served.
		if cookieDir, err := os.MkdirTemp("", "vidly-cookies-*"); err == nil {
			defer os.RemoveAll(cookieDir)
			tmpCookies := filepath.Join(cookieDir, "cookies.txt")
			if err := copyFile(g.cfg.CookiesPath, tmpCookies); err == nil {
				args = append(args, "--cookies", tmpCookies)
			}
		}
	}
	// URL is validated (https + exact allowlist), so it can never parse as a flag.
	args = append(args, url)

	cmd := exec.CommandContext(ctx, g.cfg.GalleryDLPath, args...)
	cmd.Dir = destDir

	out, err := cmd.CombinedOutput()
	if err != nil {
		return out, fmt.Errorf("gallery-dl: %w", err)
	}
	return out, nil
}


