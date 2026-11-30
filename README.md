# Vidly Backend

Backend Go untuk aplikasi Android Vidly — pengunduh video dan foto dari Instagram, TikTok, dan YouTube via share-intent.

## Arsitektur
- **Framework:** Gin
- **Rate limiting:** token bucket in-memory, IP-based, 5 unduhan/jam (failed download tidak memakai token)
- **Downloader:** yt-dlp wrapper (format terbaik, argumen hardened: `--ignore-config`, `--no-playlist`, `--max-downloads 1`, `--max-filesize 100M`, `--restrict-filenames`)
- **Foto:** fallback ke gallery-dl saat post tidak berisi video; satu foto dikirim langsung, carousel (maks 10 item) dikirim sebagai satu ZIP
- **Proxy:** Nginx + Let's Encrypt (HTTPS, HTTP dialihkan ke HTTPS)
- **Service:** systemd (`vidly.service`)
- **API versioning:** `/api/v1/...`

## Struktur
```
cmd/server/          entrypoint, graceful shutdown, server timeouts
internal/api/        routes + handlers
internal/config/     konfigurasi via environment variable
internal/downloader/ wrapper yt-dlp
internal/ratelimit/  token bucket rate limiter
internal/middleware/ structured logger + panic handler (error generik ke client)
scripts/             setup_ec2.sh (one-time server setup)
.github/workflows/   CI (test) + CD (deploy via AWS SSM saat push ke staging/main)
```

## Menjalankan lokal
```bash
cp .env.example .env
go run ./cmd/server
curl http://localhost:8080/health
```

Butuh `yt-dlp` dan `gallery-dl` terpasang lokal untuk test download penuh.

## Endpoint
| Method | Path              | Deskripsi                                  |
|--------|-------------------|--------------------------------------------|
| GET    | /health           | health check (200)                         |
| POST   | /api/v1/download  | body: `{"url": "..."}` — streaming file (ZIP untuk carousel foto) |

Contoh:
```bash
curl -X POST http://localhost:8080/api/v1/download \
  -H "Content-Type: application/json" \
  -d '{"url":"https://www.tiktok.com/@user/video/123"}' -o video.mp4
```

## GitHub Secrets untuk deploy (AWS SSM)
Workflow deploy memakai AWS Systems Manager, jadi CI tidak perlu SSH key atau IP server.

| Secret                | Sumber                                      |
|-----------------------|---------------------------------------------|
| AWS_ACCESS_KEY_ID     | IAM user/role yang diizinkan `ssm:SendCommand` |
| AWS_SECRET_ACCESS_KEY | pasangan access key di atas                 |
| AWS_REGION            | region instance EC2 (mis. `ap-southeast-3`) |
| EC2_INSTANCE_ID       | ID instance EC2 (mis. `i-0123456789abcdef0`) |

Workflow deploy otomatis jalan saat push ke `staging` atau `main`. Instance EC2 clone repo publik,
build binary dari branch tersebut, menukar binary, lalu restart service `vidly`.
Deploy gagal otomatis jika `/health` tidak 200.

## Setup EC2 (step-by-step)
1. Login AWS Console -> EC2 -> Launch Instance
   - Region terdekat (jkt misal: ap-southeast-3)
   - AMI: Ubuntu 22.04 LTS (Free Tier eligible)
   - Type: t2.micro
   - Key pair: buat baru `.pem`, simpan aman
   - IAM instance profile: `AmazonSSMManagedInstanceCore` (wajib agar deploy via SSM bisa masuk)
   - Security Group:
     - SSH (22): My IP saja
     - HTTP (80): Anywhere
     - HTTPS (443): Anywhere
     - **JANGAN buka 8080 dari internet**
   - Storage: 30GB gp3 (free tier max)
2. Connect: `ssh -i key.pem ubuntu@<IP>`
3. Upload script: `scp -i key.pem scripts/setup_ec2.sh ubuntu@<IP>:/tmp`
4. Run: `sudo bash /tmp/setup_ec2.sh`
5. Buat file `.env` di server (`/opt/vidly/.env`) berdasarkan `.env.example`
6. Setelah pertama kali deploy via GitHub Actions:
   `sudo systemctl enable --now vidly && status vidly`
7. Let's Encrypt: `sudo certbot --nginx -d <domain>` — HTTPS + auto redirect
8. UptimeRobot -> monitor https://domain/health

## Prioritas Keamanan yang Sudah Diimplementasi
- HTTPS via Nginx + certbot (redirect otomatis)
- Secret via env file, gitignored; CI pakai GitHub Secrets
- Validasi input: URL length & whitelist host persis (Instagram/TikTok/YouTube)
- Error generik ke client, detail di log
- Security Group minimal, ufw enabled, SSH key-only, root login off
- systemd auto-restart, graceful shutdown, server timeouts
- health endpoint, log rotation
