# Desain: setup.sh bisa dijalankan ulang untuk update

## Tujuan
Mengubah sebagian setting tanpa mengisi ulang semuanya. Enter = nilai lama dipertahankan.

## Pendekatan
- A. Menu per bagian: hanya bagian terpilih yang ditanyakan. Kode lebih banyak.
- **B. Wizard yang sama, terisi nilai lama (dipilih pengguna).** Lebih sederhana, tetapi semua pertanyaan tetap dilewati.

## Perilaku saat `.config` sudah ada
- Pertanyaan "Timpa?" dihilangkan. `.config` lama tetap dicadangkan ke `.config.bak`.
- Semua pertanyaan memakai nilai lama sebagai default, termasuk pilihan backend, kompresi, dan ya/tidak webhook.
- Password, secret, dan token: tidak ditampilkan. Enter = tetap.
- Isian opsional (prefix, region, grup, exclude, token): `-` = dikosongkan.
- Kategori retention: `-` = dilewati. Kategori yang dulu dikosongkan tetap kosong saat Enter.
- Target: tiap target lama ditampilkan, lalu dipilih pertahankan (default), ubah, atau hapus.
  Sesudah itu menu tambah target, dengan default "Selesai". Minimal satu target tetap berlaku.
  Nomor target diurutkan ulang.
- Jadwal cron: default diambil dari entri crontab `# backup-tool` (atau `# gcbackup`) yang ada.
- Baris `.config` yang tidak dikenal setup (ditambah manual) dipertahankan. Komentar manual tidak.
- Ganti backend: nilai milik backend lama (kredensial AWS, grup repo) dibuang.
- Ganti password repo: hanya mengubah `.config`, tidak mengubah password repository restic.
  Setup menampilkan peringatan.
- Berhenti di tengah (Ctrl+C) sebelum config ditulis: `.config` tidak berubah.

## Setup pertama kali
Tidak berubah.

## Bukan tujuan
Menu per bagian, mode non-interaktif, perubahan pada `backup.sh` atau skrip puller.

## Diserahkan ke pelaksana
Struktur kode dan cara uji (mis. input lewat stdin di salinan sementara dengan `crontab`/`restic` tiruan,
tanpa menyentuh `.config` dan crontab asli). README diperbarui satu-dua kalimat.
