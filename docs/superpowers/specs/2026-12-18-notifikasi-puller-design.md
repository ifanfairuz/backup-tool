# Notifikasi ringkasan puller

## Tujuan
Puller mengirim satu notifikasi ringkasan di akhir setiap run pull, per repo
(pull.sh / pull.ps1 `<nama>`). Pola sama dengan backup: kumpulkan hasil tahap, kirim sekali.

## Keputusan (disetujui pengguna)
- Satu ringkasan per repo per run; selalu dikirim, termasuk saat tidak ada snapshot baru.
- Config per repo di `.config-pull-<nama>`: NOTIFY_WEBHOOK_URL, NOTIFY_WEBHOOK_TOKEN, NOTIFY_CHANNEL_PATH (default `server:puller`). URL kosong = mati.

## Desain
- Isi: nama repo, hasil copy, jumlah snapshot baru disalin (hitung baris `snapshot <id> saved` dari `restic copy`), hasil retention (ok/failed/skipped), durasi, 5 baris log terakhir bila gagal. Severity critical bila gagal, info bila sukses.
- Linux: `pull/notify-pull.sh` mandiri (tidak memakai `../send-notification.sh` karena konteks build Docker hanya `pull/`; duplikasi helper JSON/curl disengaja). Dockerfile menambah `curl` dan menyalin skrip.
- Windows: pull.ps1 mengirim sendiri dengan Invoke-RestMethod; kunci JSON NotifyUrl, NotifyToken, NotifyChannel.
- setup-pull.sh / setup-pull.ps1 menanyakan ketiganya.
- Gagal kirim hanya `[WARN]`; tidak mengubah exit code pull. `idempotency_key` = `pull-<host>-<nama|default>-<run_ts>`.
