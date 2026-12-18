# Notifikasi ringkasan per run

## Tujuan
Satu notifikasi per run backup (bukan satu per target), dikirim di akhir setelah
retention, pengaturan grup repo, dan pemicu puller. Dengan 30+ database, pesan per
target terlalu bising.

## Bukan tujuan
- Mengubah event "run selesai" ke puller (format dan URL tetap).
- Melaporkan hasil pull sebenarnya (terjadi belakangan di mesin puller); ringkasan
  hanya memuat apakah pemicu puller terkirim.

## Pendekatan
1. (dipilih) Kumpulkan hasil target ke file sementara, kirim ringkasan sekali di akhir.
2. Tetap kirim kegagalan langsung, kumpulkan hanya yang sukses. Ditolak: pesan > 1 per run;
   pengguna memilih menunggu ringkasan saja.

## Desain
- `backup.sh`: `notify` tidak mengirim, hanya menambah satu baris TSV
  (status, stage, name, source, snapshot, size, durasi) ke file hasil (mktemp, dibersihkan trap).
  Kegagalan retention dan daftar database ikut dicatat sebagai baris gagal.
- Akhir run: retention -> grup repo -> picu puller (catat sukses/gagal kirim) -> kirim ringkasan.
- `send-notification.sh`: mode baru `summary <results_file> <run_ts> <log_file> <puller_status>`.
  Event `run` ke puller memakai jalur lama tanpa perubahan.
- Isi ringkasan: jumlah sukses/gagal, total data baru, total durasi, status puller,
  daftar target gagal (nama, tahap) + log terakhir. Target sukses hanya dihitung.
- Severity `critical` bila ada gagal, `info` bila tidak. `idempotency_key` = `backup-<host>-summary-<run_ts>`.
- Metadata: backup_host, total, succeeded, failed, size_bytes, duration_seconds, puller, failed_targets.
- Notifikasi tetap tidak pernah menggagalkan backup.
