# dcm4chee-arc-importer

Script memanggil Import Instances pada layanan IMPORT-RS yaitu _endpoint_ REST API khusus di dcm4chee-arc yang berfungsi untuk mendaftarkan dan mengindeks _file_ objek DICOM yang sudah tersimpan secara fisik di dalam _storage_ ke dalam database dcm4chee, tanpa perlu mengirim ulang file lewat C-STORE/STOW.

Script ini dirancang untuk proses rekonstruksi atau migrasi sistem dcm4chee-arc lintas arsitektur maupun perbedaan _engine_ database (misalnya migrasi dari PostgreSQL ke MariaDB atau Oracle). Metadata database baru dapat dibangun ulang langsung dengan membaca file citra yang sudah tersedia di _storage_ fisik.

Fitur utama:

- **Batch**: file dikirim per kelompok (default 2.000 path per request).
- **Bisa dilanjutkan (resume)**: progres disimpan per target. Kalau terhenti (Ctrl+C, server mati, reboot), jalankan perintah yang sama untuk melanjutkan.
- **Isolasi file bermasalah**: batch yang ditolak server otomatis dibelah dua berulang kali sampai ketemu file yang gagal.
- **Target fleksibel**: folder, tahun, rentang tahun, tanggal, atau rentang tanggal.
- **Keycloak (opsional)**: ambil token otomatis dan refresh saat kedaluwarsa.
- **Notifikasi Telegram (opsional)**: laporan per target dan ringkasan akhir.
- **Lock**: mencegah dua proses berjalan bersamaan pada state yang sama.

---

## Daftar isi

- [Persyaratan](#persyaratan)
- [Instalasi](#instalasi)
- [Konfigurasi](#konfigurasi)
- [Penggunaan](#penggunaan)
- [Format target](#format-target)
- [Cara kerja](#cara-kerja)
- [Resume, retry, dan reset](#resume-retry-dan-reset)
- [Struktur folder state](#struktur-folder-state)
- [Notifikasi Telegram](#notifikasi-telegram)
- [Menjalankan di background](#menjalankan-di-background)
- [Exit code](#exit-code)
- [Troubleshooting](#troubleshooting)
- [Referensi](#referensi)

---

## Persyaratan

| Kebutuhan            | Keterangan                                                                          |
| -------------------- | ----------------------------------------------------------------------------------- |
| OS                   | Linux (diuji untuk server tempat dcm4chee-arc berjalan)                             |
| Bash                 | **4.0 atau lebih baru** (memakai associative array)                                 |
| `curl`               | Request ke dcm4chee, Keycloak, dan Telegram                                         |
| `jq`                 | Parsing respons JSON                                                                |
| GNU coreutils        | `date -d`, `split -d`, `md5sum`, `head`, `tail`, `wc`                               |
| `find`, `sed`        | Membuat daftar file                                                                 |
| `flock` _(opsional)_ | Dari paket `util-linux`. Kalau tidak ada, proteksi dua proses bersamaan tidak aktif |

Instalasi dependensi:

```bash
# Debian / Ubuntu
sudo apt install curl jq coreutils findutils util-linux

# RHEL / Rocky / Alma
sudo dnf install curl jq coreutils findutils util-linux
```

> **macOS tidak didukung langsung**, karena `date` dan `split` bawaan macOS bukan versi GNU dan Bash bawaannya versi 3.2. Jalankan script di server Linux.

Syarat lain:

- User yang menjalankan script harus bisa **membaca** folder storage (`STORAGE_DIR`).
- dcm4chee-arc harus punya storage dengan ID `STORAGE_ID` yang root-nya **menunjuk ke folder yang sama** dengan `STORAGE_DIR`. Path yang dikirim bersifat relatif terhadap root storage tersebut.
- Server dcm4chee-arc bisa diakses dari mesin tempat script berjalan.

---

## Instalasi

```bash
git clone <url-repo> dcm4chee-arc-importer
cd dcm4chee-arc-importer

chmod +x dcm4chee-import.sh
cp .env.example .env
chmod 600 .env      # .env berisi password, batasi aksesnya
```

Lalu edit `.env` sesuai server Anda (lihat [Konfigurasi](#konfigurasi)).

Cek bahwa script bisa jalan:

```bash
./dcm4chee-import.sh --help
```

---

## Konfigurasi

Konfigurasi dibaca dari file `.env` di folder yang sama dengan script. Lokasi lain bisa dipakai lewat variabel `ENV_FILE`:

```bash
ENV_FILE=/etc/dcm4chee-import.env ./dcm4chee-import.sh 2025
```

Aturan pembacaan `.env`:

- Format `KEY=VALUE`, satu per baris. Prefix `export` boleh dipakai.
- Baris kosong dan baris yang diawali `#` diabaikan.
- Nilai yang mengandung spasi atau karakter khusus sebaiknya diberi kutip (`"..."` atau `'...'`).
- **Variabel environment yang sudah di-set selalu menang** atas nilai di `.env`. Contoh: `BATCH_SIZE=1000 ./dcm4chee-import.sh 2025` memakai 1000 walaupun `.env` berisi nilai lain.
- Line ending Windows (CRLF) ditangani otomatis.

### Daftar variabel

#### dcm4chee-arc

| Variabel            | Default                                 | Keterangan                                                                                      |
| ------------------- | --------------------------------------- | ----------------------------------------------------------------------------------------------- |
| `DCM4CHEE_BASE_URL` | `http://localhost:8080/dcm4chee-arc`    | Base URL aplikasi dcm4chee-arc                                                                  |
| `PACS_AET`          | `DCM4CHEE`                              | AE Title archive                                                                                |
| `STORAGE_ID`        | `fs1`                                   | ID storage di konfigurasi dcm4chee-arc                                                          |
| `API_URL`           | _(dibentuk dari tiga variabel di atas)_ | URL lengkap endpoint. Kalau di-set, `DCM4CHEE_BASE_URL`, `PACS_AET`, dan `STORAGE_ID` diabaikan |
| `STORAGE_DIR`       | `/media/pacs/fs1`                       | Root folder storage di disk. Harus sama dengan root storage `STORAGE_ID`                        |

#### Keycloak (opsional)

| Variabel            | Default                                                               | Keterangan             |
| ------------------- | --------------------------------------------------------------------- | ---------------------- |
| `KEYCLOAK_USERNAME` | _(kosong)_                                                            | User Keycloak          |
| `KEYCLOAK_PASSWORD` | _(kosong)_                                                            | Password user tersebut |
| `KEYCLOAK_URL`      | `https://localhost:8843/realms/dcm4che/protocol/openid-connect/token` | Endpoint token         |

- Isi **keduanya** untuk mengaktifkan autentikasi, atau kosongkan **keduanya** kalau dcm4chee tidak diamankan. Kalau hanya salah satu yang diisi, script berhenti dengan error.
- Token diambil dengan grant `password` dan client `dcm4chee-arc-ui`. User harus punya role yang diizinkan memanggil REST API (biasanya role admin dcm4chee).
- Request ke Keycloak memakai `curl -k`, jadi sertifikat self-signed tetap diterima.
- Kalau token kedaluwarsa di tengah proses (HTTP 401), script otomatis meminta token baru.

#### Telegram (opsional)

| Variabel             | Default    | Keterangan                |
| -------------------- | ---------- | ------------------------- |
| `TELEGRAM_BOT_TOKEN` | _(kosong)_ | Token bot dari @BotFather |
| `TELEGRAM_CHAT_ID`   | _(kosong)_ | ID chat/grup tujuan       |

Kalau salah satu kosong, notifikasi dimatikan. Lihat [Notifikasi Telegram](#notifikasi-telegram).

#### Proses

| Variabel        | Default                | Keterangan                                                                                                                     |
| --------------- | ---------------------- | ------------------------------------------------------------------------------------------------------------------------------ |
| `STATE_DIR`     | `~/.dcm4chee-import`   | Folder penyimpanan progres. Harus bisa ditulis oleh user yang menjalankan script                                               |
| `BATCH_SIZE`    | `2000`                 | Jumlah path per request                                                                                                        |
| `MAX_RETRY`     | `10`                   | Jumlah percobaan per batch untuk error selain 401                                                                              |
| `RETRY_DELAY`   | `5`                    | Jeda antar percobaan (detik)                                                                                                   |
| `SPLIT_ON_FAIL` | `true`                 | Belah batch yang gagal untuk mencari file bermasalah. `false` = batch gagal dibiarkan utuh dan dicoba lagi pada run berikutnya |
| `SPLIT_RETRY`   | `2`                    | Jumlah percobaan untuk tiap potongan hasil belahan                                                                             |
| `ENV_FILE`      | `<folder script>/.env` | Lokasi file konfigurasi. Hanya bisa di-set dari environment                                                                    |

> Kalau ingin `STATE_DIR` di `/var/lib`, buat foldernya dulu dengan root lalu berikan ke user yang menjalankan script:
>
> ```bash
> sudo mkdir -p /var/lib/dcm4chee-import
> sudo chown "$USER" /var/lib/dcm4chee-import
> ```

---

## Penggunaan

```
./dcm4chee-import.sh [OPSI] <TARGET> [TARGET ...]
```

| Opsi           | Keterangan                                                                        |
| -------------- | --------------------------------------------------------------------------------- |
| `--status`     | Tampilkan progres semua target yang pernah dijalankan (tidak butuh TARGET)        |
| `--reset`      | Hapus state target yang disebut, lalu proses ulang dari awal                      |
| `-h`, `--help` | Tampilkan bantuan                                                                 |
| `--`           | Argumen setelahnya selalu dianggap TARGET (untuk folder yang namanya diawali `-`) |

Contoh:

```bash
# Seluruh storage
./dcm4chee-import.sh .

# Satu tahun
./dcm4chee-import.sh 2025

# Beberapa target sekaligus
./dcm4chee-import.sh 2023 2024 2025-01-15

# Lihat progres
./dcm4chee-import.sh --status

# Proses ulang tahun 2025 dari nol
./dcm4chee-import.sh --reset 2025
```

Contoh output `--status`:

```
STATUS          TOTAL    SUCCESS  REMAINING         ELAPSED  FOLDER
------------------------------------------------------------------------------------------
DONE           152340     152340          0     00h 04m 12s  2023
STOPPED         98000      45000      53000     00h 28m 40s  2024
RUNNING      21405943     800000   20605943     01h 25m 10s  .
INDEXING            ?          0          ?     00h 01m 05s  2026/01
```

| Status     | Arti                                                                                      |
| ---------- | ----------------------------------------------------------------------------------------- |
| `INDEXING` | Proses sedang berjalan membuat daftar file                                                |
| `RUNNING`  | Daftar file sudah ada dan proses upload sedang aktif berjalan                             |
| `STOPPED`  | Belum selesai, tetapi tidak ada proses yang sedang jalan (terhenti/menunggu di-resume)    |
| `DONE`     | Semua file berhasil didaftarkan                                                           |

Kolom `ELAPSED` menghitung **akumulasi waktu proses aktif saja** (jeda waktu ketika proses dihentikan `Ctrl+C`, server mati/reboot, atau menunggu dijalankan ulang tidak ikut dihitung).

---

## Format target

Setiap TARGET bisa berupa:

### 1. Folder

Path relatif terhadap `STORAGE_DIR`, atau path absolut yang berada **di dalam** `STORAGE_DIR`.

```bash
./dcm4chee-import.sh .                          # seluruh storage
./dcm4chee-import.sh 2025/08
./dcm4chee-import.sh "studies/CT/patient A"     # beri kutip kalau ada spasi
./dcm4chee-import.sh /media/pacs/fs1/xyz
```

Path absolut di luar `STORAGE_DIR` ditolak.

### 2. Tahun dan rentang tahun

```bash
./dcm4chee-import.sh 2025          # folder 2025/
./dcm4chee-import.sh 2022-2026     # folder 2022/ sampai 2026/
```

Tahun yang foldernya tidak ada dilewati (`[SKIP]`).

### 3. Tanggal dan rentang tanggal

```bash
./dcm4chee-import.sh 2025-03-15
./dcm4chee-import.sh 2025-03-01-2025-03-31
```

Untuk setiap tanggal, script mencari folder dengan layout berikut, berurutan, dan memakai yang pertama ditemukan:

| Layout      | Contoh untuk 2025-03-15 |
| ----------- | ----------------------- |
| `%Y/%m/%d`  | `2025/03/15`            |
| `%Y/%Y%m%d` | `2025/20250315`         |
| `%Y-%m-%d`  | `2025-03-15`            |
| `%Y%m%d`    | `20250315`              |

Tanggal yang foldernya tidak ditemukan dilewati. Tanggal tidak valid (misal `2025-02-30`) atau rentang terbalik menghentikan script.

Layout lain bisa ditambahkan dengan mengubah array `DATE_LAYOUTS` di dalam script.

### 4. Gabungan dengan koma

```bash
./dcm4chee-import.sh 2024,2025-03-15,2026/01
```

Folder yang namanya memang mengandung koma tetap diperlakukan sebagai satu folder kalau folder itu ada.

Target yang sama tidak diproses dua kali walaupun disebut berulang.

---

## Cara kerja

```mermaid
flowchart TD
    A[Baca .env dan argumen] --> B[Resolve TARGET ke folder]
    B --> PC{Pre-flight check endpoint}
    PC -- gagal --> PF[Berhenti dengan pesan error server]
    PC -- siap --> C{State target sudah COMPLETE?}
    C -- ya --> S[Lewati]
    C -- tidak --> D{Daftar file sudah ada?}
    D -- tidak --> E[find + split jadi chunk per BATCH_SIZE]
    D -- ya --> F[Antrekan chunk pending dan chunk gagal]
    E --> F
    F --> G[POST chunk ke dcm4chee]
    G --> H{HTTP}
    H -- 200/202/409 --> I[Tandai .done]
    H -- 401 --> J[Refresh token tanpa kurangi retry]
    H -- 403/405/406/415 --> O[Hentikan semua, simpan progres]
    H -- lainnya --> K[Retry sampai MAX_RETRY]
    K -- tetap 000/404/502/503/504 --> O
    K -- tetap gagal karena isi batch --> L{Isi chunk > 1 file?}
    L -- ya --> M[Belah dua, proses tiap belahan]
    L -- tidak --> N[Tandai .fail]
    I --> P[Laporan target + Telegram]
    N --> P
```

Detail:

1. **Pre-flight check.** Sebelum indexing atau memproses state, script mengirim satu `POST` kosong ke `API_URL` untuk memastikan server dcm4chee terjangkau, autentikasi/role Keycloak diterima, serta `PACS_AET` dan `STORAGE_ID` terdaftar. Kalau belum siap atau konfigurasi salah, script langsung berhenti beserta detail pesan dari server tanpa mengubah state.
2. **Indexing.** Untuk setiap target, script menjalankan `find` sekali dan memecah hasilnya menjadi file chunk berisi maksimal `BATCH_SIZE` path. File yang dilewati:
   - file kosong (0 byte),
   - file `*.md5` (bisa ditambah lewat array `EXCLUDE_NAMES` di script).

   Folder yang tidak bisa dibaca dicatat di `find_errors.log` dan diberi peringatan, tapi proses tetap jalan.

3. **Upload.** Setiap chunk dikirim sebagai body `text/plain` ke `API_URL`. Timeout per request 10 menit.
4. **Respons:**
   - `200`, `202`, `409`: dianggap berhasil (`409` biasanya berarti instance sudah terdaftar).
   - `401`: token di-refresh tanpa mengurangi jatah `MAX_RETRY` upload, lalu dicoba lagi. Kalau autentikasi tidak dikonfigurasi atau tetap ditolak setelah refresh, proses dihentikan.
   - `403`, `405`, `406`, `415`: masalah hak akses/konfigurasi endpoint — proses langsung **dihentikan** tanpa membelah batch.
   - Kode lain: dicoba lagi sampai `MAX_RETRY` kali dengan jeda `RETRY_DELAY` detik sambil menampilkan ringkasan pesan error server.
   - `000` (koneksi putus/timeout), `502`, `504`: script mengecek apakah endpoint dcm4chee sebenarnya masih hidup. Kalau **masih hidup** (artinya batch terlalu berat hingga melewati batas timeout koneksi/proxy), batch langsung **dibelah dua** agar waktu request lebih pendek. Kalau server memang **tidak terjangkau**, proses dihentikan setelah `MAX_RETRY` supaya file tidak salah ditandai gagal.
   - `404` (endpoint/storage/AET tidak ditemukan atau WildFly sedang redeploy), `503` setelah semua percobaan habis: **seluruh proses dihentikan** dan progres tetap tersimpan.
5. **Isolasi file gagal.** Kalau server menolak isi sebuah chunk (misal `500` atau `400` akibat file korup), chunk dibelah dua dan tiap belahan dicoba lagi (`SPLIT_RETRY` kali). Proses berulang sampai tersisa file tunggal yang ditolak. File itu ditandai `.fail` dan dicatat di `failed_files.txt`. Akibatnya, satu file rusak tidak menggagalkan ribuan file lain dalam batch yang sama.
6. **Laporan.** Setelah tiap target selesai, script mencetak ringkasan (total, sukses, gagal) dan mengirimnya ke Telegram. Di akhir dicetak ringkasan seluruh target.

---

## Resume, retry, dan reset

- **Resume:** jalankan **perintah yang sama**. Chunk yang sudah `.done` dilewati, sisanya dilanjutkan.
- **Retry file gagal:** juga cukup jalankan perintah yang sama. File yang sebelumnya `.fail` otomatis diantrekan lagi.
- **Target yang sudah `DONE`** dilewati dengan pesan `[SKIP] ... already completed`.
- **Reset:** `--reset <TARGET>` menghapus state target tersebut, membuat ulang daftar file, lalu mengirim semuanya lagi. File yang sudah terdaftar akan dijawab server sebagai sukses/duplikat.

Hal yang perlu diperhatikan:

- Daftar file dibuat **sekali** saat indexing. File baru yang masuk ke folder setelah itu **tidak ikut** sampai target di-`--reset`.
- Mengecilkan `BATCH_SIZE` akan otomatis memecah chunk pending yang lebih besar saat diproses (tanpa perlu `--reset`). Gunakan `--reset` hanya kalau ingin memperbesar ukuran chunk dari awal.
- State dibedakan berdasarkan path asli storage + folder target. Target `2025` dan `/media/pacs/fs1/2025` memakai state yang sama.
- Ctrl+C atau `kill` (SIGTERM) menghentikan proses dengan rapi. Progres tersimpan dan notifikasi "interrupted" dikirim.

---

## Struktur folder state

```
~/.dcm4chee-import/
├── .lock                          # lock agar tidak ada dua proses bersamaan
└── 2025_1a2b3c4d5e/               # <nama folder>_<hash>, satu per target
    ├── meta                       # path target, total file, waktu indexing
    ├── elapsed                    # total detik proses aktif yang sudah tersimpan
    ├── active                     # PID & timestamp sesi aktif (hanya ada saat berjalan)
    ├── LIST_OK                    # penanda indexing selesai
    ├── COMPLETE                   # penanda semua file sukses
    ├── find_errors.log            # error saat membaca folder
    ├── failed_files.txt           # daftar file yang ditolak server
    └── chunks/
        ├── chunk_000000.done      # sukses
        ├── chunk_000001           # pending
        ├── chunk_000002.split     # sudah dibelah menjadi _a dan _b
        ├── chunk_000002_a.done
        └── chunk_000002_b_b.fail  # file tunggal yang ditolak
```

Isi chunk adalah teks biasa (satu path per baris), jadi bisa diperiksa dengan `cat`, `wc -l`, dan sejenisnya.

Untuk menghapus seluruh progres semua target: `rm -rf ~/.dcm4chee-import` (pastikan tidak ada proses yang sedang jalan).

---

## Notifikasi Telegram

1. Buat bot lewat [@BotFather](https://t.me/BotFather) dengan perintah `/newbot`, lalu salin token-nya.
2. Kirim pesan apa saja ke bot (atau tambahkan bot ke grup dan kirim pesan di grup).
3. Ambil chat ID:

   ```bash
   curl -s "https://api.telegram.org/bot<TOKEN>/getUpdates" | jq '.result[].message.chat.id'
   ```

   ID grup biasanya bernilai negatif, misalnya `-1001234567890`.

4. Isi `TELEGRAM_BOT_TOKEN` dan `TELEGRAM_CHAT_ID` di `.env`.

Pesan yang dikirim:

| Kapan                                | Pesan                                     |
| ------------------------------------ | ----------------------------------------- |
| Target selesai tanpa gagal           | ✅ PACS Import Completed                  |
| Target selesai dengan file gagal     | ⚠️ PACS Import Partially Failed           |
| Server tidak terjangkau              | 🛑 PACS Import Stopped                    |
| Dihentikan manual (Ctrl+C / SIGTERM) | 🛑 PACS Import Interrupted                |
| Semua target selesai                 | 🏁 PACS Import Finished (ringkasan total) |

Kegagalan mengirim Telegram dicoba 3 kali dan **tidak** menghentikan proses import.

---

## Menjalankan di background

Proses untuk storage besar bisa berjalan berjam-jam. Jalankan di sesi yang tidak ikut mati saat SSH terputus.

**tmux** (disarankan):

```bash
tmux new -s import
./dcm4chee-import.sh 2022-2025 2>&1 | tee -a import.log
# lepas sesi: Ctrl+B lalu D
# kembali:    tmux attach -t import
```

**nohup**:

```bash
nohup ./dcm4chee-import.sh 2022-2025 > import.log 2>&1 &
tail -f import.log
```

**cron** (misalnya melanjutkan otomatis setiap malam jam 22.00):

```cron
0 22 * * * /opt/dcm4chee-arc-importer/dcm4chee-import.sh 2025 >> /var/log/dcm4chee-import.log 2>&1
```

Karena ada lock, cron tidak akan menjalankan proses kedua kalau proses sebelumnya masih jalan (selama `flock` terpasang).

---

## Exit code

| Kode  | Arti                                                                                                            |
| ----- | --------------------------------------------------------------------------------------------------------------- |
| `0`   | Semua target selesai tanpa file gagal, atau tidak ada yang perlu diproses                                       |
| `1`   | Ada file gagal, server tidak terjangkau, konfigurasi salah, dependensi kurang, atau proses lain sedang berjalan |
| `130` | Dihentikan dengan Ctrl+C / SIGTERM                                                                              |

---

## Troubleshooting

| Pesan                                                      | Penyebab dan solusi                                                                                                                                |
| ---------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------- |
| `[ERROR] Missing dependency: <cmd>`                        | Install paket yang berisi perintah tersebut (lihat [Persyaratan](#persyaratan))                                                                    |
| `[ERROR] Storage not found`                                | `STORAGE_DIR` salah atau belum di-mount                                                                                                            |
| `[ERROR] Cannot create state directory`                    | `STATE_DIR` tidak bisa ditulis. Ganti lokasi atau perbaiki permission                                                                              |
| `[WARN] .env file not found`                               | `.env` belum dibuat di folder script. Script tetap jalan dengan nilai default                                                                      |
| `[ERROR] Set both KEYCLOAK_USERNAME and KEYCLOAK_PASSWORD` | Hanya salah satu yang diisi. Isi keduanya atau kosongkan keduanya                                                                                  |
| `[AUTH ERROR] HTTP: 401` / `invalid_grant`                 | Username/password salah, atau `KEYCLOAK_URL` salah                                                                                                 |
| `[AUTH ERROR] curl failed`                                 | Keycloak tidak terjangkau. Cek host, port, dan firewall                                                                                            |
| `Server requires authentication (HTTP 401)`                | dcm4chee diamankan Keycloak, tapi kredensial belum diisi                                                                                           |
| `[ERROR] Another instance is already running`              | Ada proses lain yang memakai `STATE_DIR` yang sama. Tunggu selesai, atau pakai `STATE_DIR` berbeda                                                 |
| `[ERROR] Folder is outside the storage`                    | Path absolut tidak berada di dalam `STORAGE_DIR`                                                                                                   |
| `[ERROR] Unknown folder or format`                         | Folder tidak ada dan argumen bukan format tahun/tanggal yang dikenali                                                                              |
| `[FATAL] Endpoint not found (HTTP 404)` / `[RETRY] HTTP 404` | `API_URL` belum siap atau salah: cek `DCM4CHEE_BASE_URL`, `PACS_AET`, dan `STORAGE_ID` (lihat baris `Server detail`)                               |
| `[FATAL] Access denied (HTTP 403)`                         | User Keycloak tidak punya role untuk mengakses `PACS_AET` tersebut                                                                                 |
| `[FATAL] Cannot reach dcm4chee-arc` / `[RETRY] HTTP 000`   | Server dcm4chee tidak terjangkau atau timeout                                                                                                      |
| `[FAIL] Problematic file`                                  | Server menolak file tersebut (bukan DICOM valid, rusak, atau path tidak ditemukan oleh dcm4chee). Lihat `failed_files.txt` dan log server dcm4chee |
| Semua file gagal padahal file ada                          | Root storage `STORAGE_ID` di dcm4chee tidak sama dengan `STORAGE_DIR`, sehingga path relatif yang dikirim tidak cocok                              |

Log server dcm4chee-arc (WildFly) biasanya berisi alasan penolakan yang lebih rinci.

---

## Referensi

- [dcm4chee-arc-light Wiki — Import Instances on Storage](https://github.com/dcm4che/dcm4chee-arc-light/wiki/Import-Instances-on-Storage)
- [dcm4chee-arc REST API (IMPORT-RS / ImportInstances)](https://smart-api.info/ui/be87344696148a41f577aca202ce84df#/IMPORT-RS/ImportInstances)
