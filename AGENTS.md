# AGENTS.md — instrukcje dla agentów AI w tym repo

Ten plik jest czytany automatycznie przez OpenCode (i inne agenty zgodne z AGENTS.md)
na początku każdej sesji. Opisuje **jak uzyskać dostęp do GitHuba** i **jak podpisywać
commity**, żeby praca z poprzedniej sesji była kontynuowalna bez ponownego ustalania zasad.

Repo: `https://github.com/FILIP2106Z/moonlight-streamhost` (gałąź `main`).

---

## 1. Tożsamość commitów — dynamiczna, per model

Zasada: **autor commita = model, który commit wykonuje**. Nigdy nie ustawiaj `user.name`
na nazwisko właściciela repo i nie zaszywaj nazwy modelu na sztywno — jest wykrywana w locie.
Po przepięciu na inny model (np. Opus) tożsamość zmienia się sama, bez edycji plików.

`scripts/ai-identity.sh` czyta `session_v2.model` z bazy sesji OpenCode (`$OPENCODE_SESSION_ID`)
i zamienia id modelu na czytelną nazwę:

| Opcja | Wynik dla `deepseek-v4.1-flash-free` |
|---|---|
| `--name` | `DeepSeek V4.1 Flash` |
| `--email` | `deepseek-v4.1-flash-free@opencode.local` |
| `--pair` | `DeepSeek V4.1 Flash <deepseek-v4.1-flash-free@opencode.local>` |
| `--trailer` | blok `AI-Agent:` + `Co-authored-by:` + `Repo-Owner:` |
| `--show` | diagnostyka: wykryty model, lista modeli, gotowe trailerery |

**Commit rób zawsze przez helper:**

```bash
scripts/ai-commit.sh -m "feat: obsługa bare metalu"
```

Helper:
1. ustawia bieżący model jako autora i committera (`GIT_AUTHOR_*` / `GIT_COMMITTER_*`),
2. dopisuje model do `.ai-agents` — listy **wszystkich modeli, które kiedykolwiek commitowały**,
3. dodaje trailer `AI-Agent:` (bieżący model) oraz `Co-authored-by:` dla **każdego innego
   modelu z `.ai-agents`** — czyli każdy model, który kiedykolwiek współtworzył repo,
   jest współautorem kolejnych commitów,
4. odmawia commita, jeśli w indeksie są pliki mogące zawierać sekrety
   (`github_token`, `.env`, `*.pem`, `*.key`).

Efekt (historia DeepSeek → Opus → DeepSeek):

```
33bb83b  autor: Claude Opus 4.5    | AI-Agent: Claude Opus 4.5
                                   | Co-authored-by: DeepSeek V4.1 Flash
9ca05d8  autor: DeepSeek V4.1 Flash | AI-Agent: DeepSeek V4.1 Flash
                                   | Co-authored-by: Claude Opus 4.5
```

Nadpisanie, gdy auto-detekcja nie zna modelu (nowy provider):

```bash
AI_MODEL_NAME="Claude Opus 4.5" AI_MODEL_ID="claude-opus-4-5" \
  scripts/ai-commit.sh -m "docs: ..."
```

Nie edytuj `.ai-agents` ręcznie — jedyny dopuszczalny przypadek to usunięcie modelu,
którego wkład został wycofany.

Format wiadomości (po polsku, jak reszta historii):

```
<typ>: <krótki opis, tryb rozkazujący, bez kropki na końcu>

Opcjonalne rozwinięcie: co i dlaczego.
```

Typy: `fix:`, `feat:`, `docs:`, `chore:`, `refactor:`, `test:`.

---

## 2. Dostęp do GitHuba — device flow (bez przeglądarki na hoście)

Agent nie ma przeglądarki. Autoryzacja idzie przez **OAuth device flow** aplikacji
GitHub CLI (publiczny `client_id`, ten sam, którego używa `gh auth login`).

### Krok 1 — pobierz kod urządzenia

```bash
curl -sS -X POST https://github.com/login/device/code \
  -H 'Accept: application/json' -H 'Content-Type: application/json' \
  -d '{"client_id":"178c6fc778ccc68e1d6a","scope":"repo"}'
```

Odpowiedź zawiera `user_code`, `verification_uri` i `device_code`.
**Pokaż użytkownikowi `user_code` i URL** — tylko on może zatwierdzić dostęp.
Kod żyje 15 minut (`expires_in`).

### Krok 2 — użytkownik zatwierdza

Użytkownik otwiera `https://github.com/login/device`, wpisuje `user_code`
i klika „Authorize".

### Krok 3 — odpytuj o token (w tle, co `interval` sekund)

```bash
curl -sS -X POST https://github.com/login/oauth/access_token \
  -H 'Accept: application/json' -H 'Content-Type: application/json' \
  -d '{"client_id":"178c6fc778ccc68e1d6a","device_code":"<DEVICE_CODE>",
       "grant_type":"urn:ietf:params:oauth:grant-type:device_code"}'
```

- `{"error":"authorization_pending"}` → czekaj dalej,
- `{"error":"slow_down"}` → zwiększ interwał o 5 s,
- `{"error":"expired_token"}` → wygeneruj nowy kod (krok 1),
- `{"access_token":"gho_..."}` → sukces.

### Krok 4 — zapisz token poza repo

```bash
umask 077
printf '%s' "<TOKEN>" > /root/.config/streamhost/github_token
chmod 600 /root/.config/streamhost/github_token
```

**Tokenu nie wolno** wpisywać do `.git/config`, do plików repo ani do treści commita.
Jeśli token wyciekł do outputu/commita — unieważnij go w GitHub → Settings → Applications.

### Krok 5 — credential helper (czyta token z pliku)

```bash
cat > /root/.config/streamhost/git-credential-helper.sh <<'EOS'
#!/usr/bin/env bash
set -uo pipefail
case "${1:-}" in
  get)
    f=/root/.config/streamhost/github_token
    [ -r "$f" ] || exit 0
    printf 'username=x-access-token\npassword=%s\n' "$(cat "$f")"
    ;;
  store|erase) : ;;
esac
EOS
chmod 700 /root/.config/streamhost/git-credential-helper.sh
git config --global credential."https://github.com".helper \
  '!/root/.config/streamhost/git-credential-helper.sh'
```

### Krok 6 — weryfikacja przed pracą

```bash
curl -sS -H "Authorization: Bearer $(cat /root/.config/streamhost/github_token)" \
  https://api.github.com/user | python3 -c 'import json,sys;print(json.load(sys.stdin)["login"])'
git -C /root/work/moonlight-streamhost push --dry-run
```

Jeśli `push --dry-run` przechodzi — masz prawo zapisu i możesz commitować.

### Alternatywa: Personal Access Token

Fine-grained PAT z `Contents: read and write` **tylko dla tego repo**.
Zapisz go tą samą drogą (krok 4) — reszta bez zmian. Nie wklejaj PAT do czatu,
jeśli da się użyć device flow.

---

## 3. Środowisko pracy

| Co | Gdzie |
|---|---|
| Klon repo | `/root/work/moonlight-streamhost` |
| Token GitHub | `/root/.config/streamhost/github_token` (600) |
| Lista modeli-współautorów | `.ai-agents` w repo (commitowany) |
| Log autoryzacji | `/tmp/opencode/gh_device_status.log` |
| Remote | `https://github.com/FILIP2106Z/moonlight-streamhost.git` |

Jeśli klonu nie ma:

```bash
mkdir -p /root/work && cd /root/work
git clone https://github.com/FILIP2106Z/moonlight-streamhost.git
```

---

## 4. Zasady pushowania

1. **Commituj wyłącznie przez `scripts/ai-commit.sh -m "..."`** — on ustawia tożsamość
   modelu i trailerery współautorów. Ręczny `git commit` gubi współautorów.
2. `scripts/lint.sh` musi przejść (`bash -n`, `shellcheck -S warning`, `py_compile`)
   **przed** commitem. Brak `shellcheck` → `apt-get install -y shellcheck`.
3. `git pull --rebase origin main` przed push — repo bywa edytowane z drugiej maszyny.
4. Push wyłącznie na `main`, chyba że użytkownik poprosi o branch.
5. **Nigdy** `git push --force` / `--force-with-lease` bez wyraźnej zgody użytkownika.
6. **Nigdy** `git add -A` bez sprawdzenia `git status` — nie commituj logów, nagrań
   (`*.mp4`, `*.log`, `*.png` są w `.gitignore`), tokenów ani plików lokalnych.
7. Nie zmieniaj historii już wypchniętej (amend/rebase) bez zgody.
8. Po pushu podaj użytkownikowi: hash commita, autora + współautorów, pliki zmienione,
   wynik linta.

---

## 5. Kontekst projektu (skrót)

`bootstrap.sh` stawia host streamingu Moonlight/Sunshine na świeżej maszynie z GPU:
Xorg headless → NVENC/VAAPI → wirtualny sink audio → Tailscale → Moonlight.
Cel bieżący: **dostosowanie do środowisk innych niż VM** (bare metal, desktop
z istniejącą sesją, kontener, WSL2, Fedora/Arch/openSUSE, ARM64, publiczne IP).

Znane długi techniczne opisane są w README („Ograniczenia") i w historii commitów —
nie „naprawiaj" ich po cichu przy okazji innych zmian.
