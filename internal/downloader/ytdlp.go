package downloader

import (
	"context"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"

	"github.com/yourusername/vidly-backend/internal/config"
)

type YtDlp struct {
	cfg *config.Config
}

func New(cfg *config.Config) *YtDlp {
	return &YtDlp{cfg: cfg}
}

// Update attempts to update yt-dlp in place.
func (y *YtDlp) Update() error {
	cmd := exec.Command(y.cfg.YTDLPPath, "--update")
	out, err := cmd.CombinedOutput()
	fmt.Printf("ytdlp update: %s\n", out)
	return err
}

func (y *YtDlp) Version() (string, error) {
	out, err := exec.Command(y.cfg.YTDLPPath, "--version").Output()
	if err != nil {
		return "", err
	}
	return string(out), nil
}

// Download runs yt-dlp with hardened arguments.
// Uses exec.CommandContext for timeout/cancellation support.
func (y *YtDlp) Download(ctx context.Context, url, outputPath string) ([]byte, error) {
	args := []string{
		"--ignore-config",       // prevent reading attacker-controlled config
		"--no-playlist",         // prevent playlist expansion
		"--no-warnings",
		"--restrict-filenames",  // sanitize special chars
		"--max-filesize", "500M",
		"--socket-timeout", "15",
		"--retries", "3",
	}
	if y.cfg.CookiesPath != "" {
		// yt-dlp tries to write back cookies after use; copy to the per-request
		// temp dir so it has a writable path and the source file stays intact.
		tmpCookies := filepath.Join(filepath.Dir(outputPath), "cookies.txt")
		if err := copyFile(y.cfg.CookiesPath, tmpCookies); err == nil {
			args = append(args, "--cookies", tmpCookies)
		}
	}
	args = append(args,
		"-o", outputPath,
		"--",                    // prevent argument injection
		url,
	)

	cmd := exec.CommandContext(ctx, y.cfg.YTDLPPath, args...)
	cmd.Dir = filepath.Dir(outputPath)

	out, err := cmd.CombinedOutput()

	if err != nil {
		return out, fmt.Errorf("ytdlp: %w", err)
	}
	return out, nil
}

func copyFile(src, dst string) error {
	in, err := os.Open(src)
	if err != nil {
		return err
	}
	defer in.Close()
	out, err := os.Create(dst)
	if err != nil {
		return err
	}
	defer out.Close()
	_, err = io.Copy(out, in)
	return err
}
