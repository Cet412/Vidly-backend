package api

import (
	"archive/zip"
	"bytes"
	"context"
	"crypto/rand"
	"encoding/json"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"mime"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/gin-gonic/gin"

	"github.com/yourusername/vidly-backend/internal/config"
	"github.com/yourusername/vidly-backend/internal/downloader"
	"github.com/yourusername/vidly-backend/internal/ratelimit"
)

// allowedHosts is an exact allowlist of supported platform hosts.
// Using a map (not regex) prevents bypass via userinfo, ports, unicode, etc.
var allowedHosts = map[string]bool{
	"youtube.com":     true,
	"www.youtube.com": true,
	"m.youtube.com":   true,
	"youtu.be":        true,
	"tiktok.com":      true,
	"www.tiktok.com":  true,
	"vm.tiktok.com":   true,
	"vt.tiktok.com":   true,
	"instagram.com":   true,
	"www.instagram.com": true,
	"instagr.am":      true,
}

type Handler struct {
	cfg            *config.Config
	limiter        *ratelimit.Limiter
	ytdlp          *downloader.YtDlp
	gallerydl      *downloader.GalleryDl
	sem            chan struct{} // global concurrency cap

	cookieAlertMu  sync.Mutex
	lastCookieAlert time.Time
}

func NewHandler(cfg *config.Config, limiter *ratelimit.Limiter, ytdlp *downloader.YtDlp) *Handler {
	return &Handler{
		cfg:       cfg,
		limiter:   limiter,
		ytdlp:     ytdlp,
		gallerydl: downloader.NewGalleryDl(cfg),
		sem:       make(chan struct{}, 2), // max 2 concurrent downloads
	}
}

func (h *Handler) Health(c *gin.Context) {
	c.JSON(http.StatusOK, gin.H{"status": "ok", "time": time.Now().UTC()})
}

type downloadRequest struct {
	URL string `json:"url"`
}

// Download handles POST /api/v1/download.
func (h *Handler) Download(c *gin.Context) {
	// Limit request body size to prevent abuse.
	c.Request.Body = http.MaxBytesReader(c.Writer, c.Request.Body, 1<<20) // 1 MB max

	var req downloadRequest
	if err := c.ShouldBindJSON(&req); err != nil {
		respondError(c, http.StatusBadRequest, "format request tidak valid")
		return
	}

	if len(req.URL) == 0 || len(req.URL) > h.cfg.MaxURLLength {
		respondError(c, http.StatusBadRequest, "URL tidak valid")
		return
	}

	safeURL, err := validateURL(req.URL)
	if err != nil {
		respondError(c, http.StatusBadRequest, "platform belum didukung")
		return
	}

	ip := c.ClientIP()
	if !h.limiter.Allow(ip) {
		respondError(c, http.StatusTooManyRequests, "batas unduhan tercapai, coba lagi dalam 1 jam")
		return
	}

	// Global concurrency cap.
	select {
	case h.sem <- struct{}{}:
		defer func() { <-h.sem }()
	case <-c.Request.Context().Done():
		h.limiter.Refund(ip)
		return
	default:
		h.limiter.Refund(ip)
		respondError(c, http.StatusServiceUnavailable, "server sibuk, coba lagi nanti")
		return
	}

	if err := os.MkdirAll(h.cfg.TempDir, 0o750); err != nil {
		h.limiter.Refund(ip)
		respondError(c, http.StatusInternalServerError, "terjadi kesalahan")
		return
	}

	// Per-request temp directory for isolation.
	tempDir, err := os.MkdirTemp(h.cfg.TempDir, "dl_*")
	if err != nil {
		h.limiter.Refund(ip)
		respondError(c, http.StatusInternalServerError, "terjadi kesalahan")
		return
	}
	defer os.RemoveAll(tempDir)

	id, err := randomID()
	if err != nil {
		h.limiter.Refund(ip)
		respondError(c, http.StatusInternalServerError, "terjadi kesalahan")
		return
	}

	// Use fixed output template (never from user input).
	tmpl := filepath.Join(tempDir, id+".%(ext)s")

	// Timeout: 90 seconds max per download.
	ctx, cancel := context.WithTimeout(c.Request.Context(), 90*time.Second)
	defer cancel()

	out, err := h.ytdlp.Download(ctx, safeURL, tmpl)
	if err != nil {
		// yt-dlp cannot handle photo posts; fall back to gallery-dl.
		if isPhotoOnlyError(out) {
			h.servePhotos(c, tempDir, id, safeURL, ip)
			return
		}
		if isCookieError(out) {
			h.alertCookieExpired(string(out))
		}
		h.limiter.Refund(ip)
		// Log detail server-side only; never expose to client.
		fmt.Printf("ytdlp failed: %s\n", redactURL(string(out)))
		respondError(c, http.StatusBadGateway, "gagal mengunduh dari sumber, coba lagi nanti")
		return
	}

	path, err := findOutputFile(tempDir, id)
	if err != nil {
		h.limiter.Refund(ip)
		fmt.Printf("output file not found: %v\n", err)
		respondError(c, http.StatusBadGateway, "gagal mengunduh dari sumber, coba lagi nanti")
		return
	}

	// Validate the resolved path is inside tempDir (prevent traversal).
	absPath, _ := filepath.Abs(path)
	absTemp, _ := filepath.Abs(tempDir)
	if !strings.HasPrefix(absPath, absTemp) {
		h.limiter.Refund(ip)
		respondError(c, http.StatusInternalServerError, "terjadi kesalahan")
		return
	}

	// Post-download size check (max 500 MB).
	fi, err := os.Stat(path)
	if err != nil || fi.Size() > 500*1024*1024 {
		h.limiter.Refund(ip)
		os.Remove(path)
		respondError(c, http.StatusBadRequest, "file terlalu besar")
		return
	}

	defer os.Remove(path)

	serveFile(c, path)
}

// cookieAlertCooldown prevents alert spam when many requests fail with the same
// expired-cookie condition.
const cookieAlertCooldown = time.Hour

// isPhotoOnlyError reports whether yt-dlp failed only because the post has no
// video, in which case the photo fallback applies.
func isPhotoOnlyError(out []byte) bool {
	s := string(out)
	return strings.Contains(s, "There is no video in this post") ||
		strings.Contains(s, "No video formats found")
}

// isCookieError reports whether a downloader failure looks like an expired or
// rejected Instagram session cookie (or aggressive rate limiting that usually
// follows), so the operator can be alerted instead of silently failing.
func isCookieError(out []byte) bool {
	s := strings.ToLower(string(out))
	patterns := []string{
		"login required",
		"please log in",
		"login page",
		"accounts/login",
		"checkpoint",
		"challenge required",
		"cookies are no longer valid",
		"http error 401",
		"http error 403",
		"rate-limit",
		"rate limit",
		"please wait a few minutes",
		"authentication",
	}
	for _, p := range patterns {
		if strings.Contains(s, p) {
			return true
		}
	}
	return false
}

// alertCookieExpired notifies the operator (log + optional webhook) that the
// configured cookies are likely expired. Cooldown prevents alert storms.
func (h *Handler) alertCookieExpired(reason string) {
	h.cookieAlertMu.Lock()
	defer h.cookieAlertMu.Unlock()
	if time.Since(h.lastCookieAlert) < cookieAlertCooldown {
		return
	}
	h.lastCookieAlert = time.Now()

	msg := reason
	if len(msg) > 300 {
		msg = msg[:300]
	}
	fmt.Printf("ALERT: Instagram cookies likely expired or rejected: %s\n", redactURL(msg))

	if h.cfg.AlertWebhookURL == "" {
		return
	}
	go func(url, body string) {
		payload := map[string]string{
			"text": "Vidly alert: Instagram cookies likely expired or rejected. Check COOKIES_PATH and refresh cookies.txt. Detail: " + body,
		}
		b, err := json.Marshal(payload)
		if err != nil {
			return
		}
		client := &http.Client{Timeout: 10 * time.Second}
		req, err := http.NewRequest(http.MethodPost, url, bytes.NewReader(b))
		if err != nil {
			return
		}
		req.Header.Set("Content-Type", "application/json")
		resp, err := client.Do(req)
		if err == nil && resp != nil {
			resp.Body.Close()
		}
	}(h.cfg.AlertWebhookURL, redactURL(msg))
}

// servePhotos downloads a photo post with gallery-dl. A single photo is served
// as-is; carousels are bundled into one ZIP so the client receives one body.
func (h *Handler) servePhotos(c *gin.Context, tempDir, id, safeURL, ip string) {
	photoDir := filepath.Join(tempDir, "photos")
	if err := os.MkdirAll(photoDir, 0o750); err != nil {
		h.limiter.Refund(ip)
		respondError(c, http.StatusInternalServerError, "terjadi kesalahan")
		return
	}

	out, err := h.gallerydl.Download(c.Request.Context(), safeURL, photoDir)
	if err != nil {
		if isCookieError(out) {
			h.alertCookieExpired(string(out))
		}
		h.limiter.Refund(ip)
		fmt.Printf("gallery-dl failed: %s\n", redactURL(string(out)))
		respondError(c, http.StatusBadGateway, "gagal mengunduh media, coba lagi nanti")
		return
	}

	files, err := listMediaFiles(photoDir)
	if err != nil || len(files) == 0 {
		h.limiter.Refund(ip)
		fmt.Printf("gallery-dl produced no files: %v\n", err)
		respondError(c, http.StatusBadGateway, "media tidak ditemukan")
		return
	}

	for _, f := range files {
		if !validMediaSize(f) {
			h.limiter.Refund(ip)
			respondError(c, http.StatusBadRequest, "file terlalu besar")
			return
		}
	}

	if len(files) == 1 {
		serveFile(c, files[0])
		return
	}

	zipPath := filepath.Join(tempDir, id+".zip")
	if err := zipFiles(files, zipPath); err != nil {
		h.limiter.Refund(ip)
		fmt.Printf("gagal membuat zip: %v\n", err)
		respondError(c, http.StatusInternalServerError, "terjadi kesalahan")
		return
	}
	if !validMediaSize(zipPath) {
		h.limiter.Refund(ip)
		respondError(c, http.StatusBadRequest, "file terlalu besar")
		return
	}

	serveFile(c, zipPath)
}

// serveFile streams a downloaded file with explicit metadata headers.
func serveFile(c *gin.Context, path string) {
	fi, err := os.Stat(path)
	if err != nil {
		respondError(c, http.StatusInternalServerError, "terjadi kesalahan")
		return
	}
	c.Header("Content-Type", contentTypeFor(path))
	c.Header("Content-Disposition", fmt.Sprintf("attachment; filename=%q", filepath.Base(path)))
	c.Header("Content-Length", fmt.Sprintf("%d", fi.Size()))
	c.File(path)
}

func contentTypeFor(path string) string {
	if ct := mime.TypeByExtension(strings.ToLower(filepath.Ext(path))); ct != "" {
		return ct
	}
	return "application/octet-stream"
}

// validMediaSize accepts non-empty files up to the 100 MB limit.
func validMediaSize(path string) bool {
	fi, err := os.Stat(path)
	return err == nil && fi.Size() > 0 && fi.Size() <= 500*1024*1024
}

// mediaExtensions is the set of extensions treated as downloadable media.
// gallery-dl may leave non-media files (cookies, metadata) in its output dir;
// those must never be listed, zipped, or served.
var mediaExtensions = map[string]bool{
	".jpg":  true,
	".jpeg": true,
	".png":  true,
	".gif":  true,
	".webp": true,
	".heic": true,
	".mp4":  true,
	".webm": true,
	".mkv":  true,
}

// listMediaFiles collects regular media files produced by gallery-dl, sorted for
// a deterministic archive order and capped at 20 entries.
func listMediaFiles(dir string) ([]string, error) {
	var files []string
	err := filepath.WalkDir(dir, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.Type().IsRegular() && mediaExtensions[strings.ToLower(filepath.Ext(path))] {
			files = append(files, path)
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	sort.Strings(files)
	if len(files) > 20 {
		files = files[:20]
	}
	return files, nil
}

// zipFiles bundles already-compressed media without recompression.
func zipFiles(files []string, dest string) error {
	out, err := os.Create(dest)
	if err != nil {
		return err
	}
	zw := zip.NewWriter(out)
	for _, f := range files {
		if err := addToZip(zw, f); err != nil {
			zw.Close()
			out.Close()
			return err
		}
	}
	if err := zw.Close(); err != nil {
		out.Close()
		return err
	}
	return out.Close()
}

func addToZip(zw *zip.Writer, path string) error {
	src, err := os.Open(path)
	if err != nil {
		return err
	}
	defer src.Close()

	fi, err := src.Stat()
	if err != nil {
		return err
	}
	w, err := zw.CreateHeader(&zip.FileHeader{
		Name:     filepath.Base(path),
		Method:   zip.Store,
		Modified: fi.ModTime(),
	})
	if err != nil {
		return err
	}
	_, err = io.Copy(w, src)
	return err
}

// validateURL parses and validates the URL against an exact host allowlist.
func validateURL(raw string) (string, error) {
	u, err := url.Parse(raw)
	if err != nil {
		return "", err
	}
	if u.Scheme != "https" {
		return "", errors.New("scheme must be https")
	}
	if u.User != nil {
		return "", errors.New("userinfo not allowed")
	}
	if u.Port() != "" {
		return "", errors.New("port not allowed")
	}
	host := strings.ToLower(u.Hostname())
	if !allowedHosts[host] {
		return "", errors.New("host not allowed")
	}
	// Return canonical URL string.
	return u.String(), nil
}

// findOutputFile locates the file yt-dlp wrote.
func findOutputFile(dir, id string) (string, error) {
	matches, err := filepath.Glob(filepath.Join(dir, id+".*"))
	if err != nil || len(matches) == 0 {
		return "", errors.New("output file not found")
	}
	return matches[0], nil
}

func fileSize(path string) int64 {
	fi, err := os.Stat(path)
	if err != nil {
		return 0
	}
	return fi.Size()
}

func randomID() (string, error) {
	b := make([]byte, 16)
	if _, err := rand.Read(b); err != nil {
		return "", err
	}
	return hex.EncodeToString(b), nil
}

func respondError(c *gin.Context, code int, msg string) {
	c.AbortWithStatusJSON(code, gin.H{"error": msg})
}

// redactURL removes query parameters from URLs in log output.
func redactURL(s string) string {
	// Simple redaction: replace query strings.
	if idx := strings.Index(s, "?"); idx >= 0 {
		return s[:idx] + "?[REDACTED]"
	}
	return s
}
