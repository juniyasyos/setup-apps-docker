# Rencana Setup & Analisis Integrasi SSO — Simple Plan

Dokumen ini merangkum analisis kesiapan arsitektur, perbandingan dengan modul **SMSP**, temuan gap teknis, serta rencana implementasi **Single Sign-On (SSO / IAM)** pada project **Simple Plan** (Backend, Frontend, dan Infra).

---

## 1. Ringkasan Eksekutif

- **Perombakan Besar? Tidak.** Sekitar **80% fondasi SSO sudah tersedia** di backend `simple-plan`.
- **Backend (`sources/simple-plan/be`)** sudah memiliki skema database (`users.iam_id`, `users.nip`), `config/iam.php`, `SsoController`, `SsoIamService`, dan route `/api/v1/auth/sso/*`.
- **Pekerjaan utama** berada di:
  1. **Frontend (`sources/simple-plan/fe`)**: Belum ada integrasi SSO di halaman login, route `/sso/callback`, dan logout SSO.
  2. **Backend (`sources/simple-plan/be`)**: Perbaikan minor (terutama decoding `base64:` pada `IAM_JWT_SECRET`, opsional `sso_logout_url` saat logout, dan Feature Test).
  3. **Infra & IAM (`apps/simple-plan` & `iam-server`)**: Registrasi aplikasi di `iam-server`, aktivasi `.env` IAM, serta memastikan routing `/api/v1/*` di Nginx/reverse proxy.

---

## 2. Alur Autentikasi SSO `simple-plan` (Existing Backend Design)

`simple-plan` menggunakan pola **Stateless API + One-Time Exchange Code**:

```mermaid
sequenceDiagram
    participant U as User / Browser
    participant FE as Simple Plan FE (React)
    participant BE as Simple Plan BE (Laravel)
    participant IAM as IAM Server (NexaID)

    U->>FE: Buka /login
    FE->>BE: GET /api/v1/auth/sso/config
    BE-->>FE: enabled, login_url, logout_url, local_login_allowed
    U->>FE: Klik "Masuk dengan SSO" (atau auto-redirect)
    FE->>BE: Redirect ke login_url (/api/v1/auth/sso/login)
    BE->>IAM: Redirect ke /sso/redirect?app=...&callback=...
    IAM-->>U: Form login IAM
    U->>IAM: Submit kredensial
    IAM->>BE: Redirect ke /api/v1/auth/sso/callback?token=JWT
    BE->>BE: Validasi JWT HS256, provision User, sync Role & Unit
    BE->>BE: Simpan one-time code di Cache (TTL 120s)
    BE->>FE: Redirect ke FRONTEND_URL/sso/callback?code=...
    FE->>BE: POST /api/v1/auth/sso/exchange (code)
    BE-->>FE: Sanctum Bearer token + user
    FE->>FE: Simpan token & user ke localStorage, masuk Dashboard
```

---

## 3. Analisis Kondisi Saat Ini

### 3.1 Backend (`sources/simple-plan/be`)

Komponen SSO yang sudah ada:
- **Migrasi & Model**:
  - `database/migrations/0001_01_01_000000_create_users_table.php` sudah memiliki kolom `iam_id` (unique, nullable) dan `nip` (unique, nullable).
  - `app/Models/User.php` sudah memasukkan `iam_id` dan `nip` ke `$fillable` serta memakai `HasApiTokens` (Sanctum) dan `HasRoles` (Spatie).
- **Konfigurasi**: `config/iam.php` sudah menyediakan seluruh key konfigurasi (`enabled`, `app_key`, `base_url`, `jwt_secret`, `jwt_algorithm`, `jwt_leeway`, `issuer`, `audience`, `identifier_field`, `roles_field`, `unit_kerja_field`, `sync_roles`, `sync_unit_kerja`, `require_roles`, `allow_roleless_sso`, `required_roles`, `user_fields`, `exchange_ttl_seconds`, `logout_url`).
- **Controller & Service**:
  - `app/Http/Controllers/Api/V1/Auth/SsoController.php` (`config`, `login`, `callback`, `exchange`).
  - `app/Services/SsoIamService.php` (validasi JWT HS256, JIT provisioning user via `updateOrCreate`, sync role Spatie, sync `unit_id`, dan one-time exchange code via `Cache`).
- **Routes**: `routes/api.php` sudah mendaftarkan:
  - `GET /api/v1/auth/sso/config` (`api.v1.auth.sso.config`)
  - `GET /api/v1/auth/sso/login` (`api.v1.auth.sso.login`)
  - `GET /api/v1/auth/sso/callback` (`api.v1.auth.sso.callback`)
  - `POST /api/v1/auth/sso/exchange` (`api.v1.auth.sso.exchange`)

### 3.2 Frontend (`sources/simple-plan/fe`)

Komponen yang masih lokal-only:
- `src/features/auth-login/services/authLoginApi.ts`: hanya memiliki `login()` ke `POST /api/v1/auth/login` (`nip` & `password`).
- `src/features/auth-login/pages/LoginPage.tsx`: hanya merender form NIP/password lokal.
- `src/App.tsx`: hanya mengecualikan `/login` dari `ProtectedRoute`; belum ada route `/sso/callback`.
- `src/features/auth-login/context/AuthContext.tsx` & `src/components/Sidebar/LogoutTab.tsx`: belum mengarahkan ke `logout_url` IAM saat logout.

---

## 4. Perbandingan dengan Modul `smsp`

| Aspek | `smsp` (FE + BE) | `simple-plan` (FE + BE) |
| :--- | :--- | :--- |
| **Stack** | Laravel 12 + Sanctum / React + Vite | Laravel 13 + Sanctum / React 19 + Vite 8 |
| **Integrasi IAM (BE)** | Menggunakan package `juniyasyos/nexaid-client` (`v1.2.17`) | Custom built-in (`SsoController` + `SsoIamService`) |
| **Mekanisme Auth** | Hybrid web session + Sanctum (`auth/mode`, `/sso/login`, `/sso/callback`) | Stateless API Sanctum Bearer token + one-time `code` exchange |
| **Backchannel Sync** | Tersedia via package (`/api/iam/sync-*`, `/api/iam/push-roles`, `/api/sso/verify`) | Tidak ada; sinkronisasi user/role/unit terjadi saat login (JIT provisioning) |
| **Frontend Login** | Cek `VITE_USE_SSO` / `VITE_SSO_URL` di `Login.tsx`, auto-redirect + tombol SSO | Belum ada; perlu implementasi |
| **Frontend Logout** | BE mengembalikan `sso_logout_url` di endpoint logout | Baru menghapus token lokal; perlu dukungan `logout_url` |

**Kesimpulan Perbandingan**:
Desain `simple-plan` (one-time exchange code -> Sanctum Bearer token) lebih cocok untuk arsitektur SPA terpisah karena tidak bergantung pada cookie session lintas port/domain. Tidak perlu mengganti ke `nexaid-client` kecuali dibutuhkan fitur backchannel push-sync dari `iam-server`.

---

## 5. Temuan Gap & Risiko Teknis

1. **Decode `base64:` pada `IAM_JWT_SECRET` (Wajib Diperbaiki di BE)**
   - `iam-server` (`TokenBuilder.php`, `TokenService.php`, `JWTTokenService.php`) men-decode secret yang diawali `base64:` sebelum melakukan signing/verifikasi HMAC.
   - `SsoIamService::validateToken()` di `simple-plan/be` saat ini langsung mengirim `(string) config('iam.jwt_secret')` ke `hash_hmac('sha256', ...)`. Jika `IAM_JWT_SECRET` menggunakan format `base64:...` (seperti di `smsp`), validasi signature akan gagal.
2. **Routing `/api/v1` pada Deployment Nginx FE**
   - `simple-plan/fe/src/config/api.ts` meng-hardcode `API_BASE_URL = "/api/v1"` (saat dev di-proxy oleh `vite.config.ts`).
   - `apps/simple-plan/fe-nginx.conf` saat ini belum memiliki proxy `location /api`. Pastikan reverse proxy/gateway utama meneruskan `/api/v1/*` ke service BE, atau tambahkan konfigurasi proxy / gunakan `BACKEND_URL` untuk redirect SSO (`login_url`).
3. **Identifier & Role Mapping**
   - `apps/simple-plan/.env.example` memakai default `IAM_IDENTIFIER_FIELD=email`, sedangkan `smsp` memakai `nip`. Pastikan nilainya sesuai dengan field utama user di `iam-server` (disarankan `nip` jika konsisten dengan login lokal Simple Plan).
   - Pastikan nama/slug role di `iam-server` untuk app `simple-plan` sama persis dengan role Spatie di database (`super-admin`, `petugas-tik`, `petugas-sarpras`, `koordinator-sarpras`, dll.) karena `SsoIamService::provisionUser()` memanggil `$user->syncRoles($roles)`.

---

## 6. Rencana Setup Bertahap

### Tahap 1 — Konfigurasi `iam-server` & Environment (`apps/simple-plan`)
- [ ] Daftarkan aplikasi `simple-plan` di `iam-server` untuk mendapatkan `app_key` dan `jwt_secret`.
- [ ] Set callback URL di `iam-server` ke `{APP_URL}/api/v1/auth/sso/callback`.
- [ ] Sesuaikan environment backend (`apps/simple-plan/.env.example` / `.env` runtime):
  ```env
  FRONTEND_URL=http://<host>:7410
  USE_SSO=true
  IAM_ENABLED=true
  IAM_APP_KEY=simple-plan
  IAM_BASE_URL=http://<iam-host>:8110
  IAM_ISSUER=http://<iam-host>:8110
  IAM_JWT_SECRET=<secret-dari-iam-server>
  IAM_JWT_ALGORITHM=HS256
  IAM_IDENTIFIER_FIELD=nip
  IAM_SYNC_ROLES=true
  IAM_SYNC_UNIT_KERJA=true
  ```

### Tahap 2 — Penyesuaian Backend (`sources/simple-plan/be`)
- [ ] Update `SsoIamService::validateToken()` agar men-decode secret jika berawalan `base64:`.
- [ ] Update `AuthController::logout()` agar mengembalikan `sso_logout_url` (dari `SsoIamService::logoutUrl()`) saat `config('iam.enabled')` aktif.
- [ ] Tambahkan Feature Test (`tests/Feature/Auth/SsoTest.php`) untuk menguji endpoint `config`, `login`, `callback`, dan `exchange`.

### Tahap 3 — Implementasi Frontend (`sources/simple-plan/fe`)
- [ ] Tambahkan tipe & fungsi API di `src/features/auth-login/services/authLoginApi.ts`:
  - `getSsoConfig()` -> `GET /api/v1/auth/sso/config`
  - `exchangeSsoCode(code)` -> `POST /api/v1/auth/sso/exchange`
- [ ] Buat halaman `SsoCallbackPage` di `src/features/auth-login/pages/SsoCallbackPage.tsx`:
  - Baca query param `?code=...` (atau `?sso_error=...`).
  - Panggil `exchangeSsoCode(code)`, simpan token & user via `useAuth().login(token, user)`, lalu redirect ke `/`.
- [ ] Daftarkan route `/sso/callback` di `src/App.tsx` (di luar `ProtectedRoute`, sejajar `/login`).
- [ ] Update `LoginPage.tsx`:
  - Fetch `getSsoConfig()` saat mount.
  - Tampilkan pesan error jika ada query param `?sso_error=...` (sekaligus mencegah redirect loop).
  - Jika `enabled === true`, tampilkan tombol **"Masuk dengan SSO"** (dan sembunyikan form lokal jika `local_login_allowed === false`).
- [ ] Update alur logout (`MainLayout` / `AuthContext`) untuk mengarahkan ke `sso_logout_url` setelah `clearAuth()` jika SSO aktif.

### Tahap 4 — Verifikasi End-to-End
- [ ] Uji `GET /api/v1/auth/sso/config` mengembalikan `enabled: true` dan `login_url` valid.
- [ ] Uji alur penuh: `/login` -> redirect ke IAM -> login IAM -> callback BE -> redirect `/sso/callback?code=...` -> exchange token -> masuk Dashboard dengan role & unit yang sesuai.
- [ ] Uji error handling: token expired, signature tidak valid, `code` sudah dipakai/kedaluwarsa, dan user tanpa role.
- [ ] Uji logout: token Sanctum terhapus, `localStorage` bersih, dan sesi IAM ikut logout.
