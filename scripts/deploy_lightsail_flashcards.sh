#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$ROOT_DIR"

DOMAIN="${CS_FLASHCARDS_DOMAIN:-cs.chamung.com}"
ORIGIN_DOMAIN="${CS_FLASHCARDS_ORIGIN_DOMAIN:-cs-origin.chamung.com}"
REMOTE_HOST="${CS_FLASHCARDS_LIGHTSAIL_HOST:-}"
REMOTE_USER="${CS_FLASHCARDS_LIGHTSAIL_USER:-ubuntu}"
SSH_KEY="${CS_FLASHCARDS_LIGHTSAIL_KEY:-}"
REMOTE_DIR="${CS_FLASHCARDS_REMOTE_DIR:-/home/ubuntu/cs-flashcards}"
REMOTE_DB_PATH="$REMOTE_DIR/state/progress.sqlite"
REMOTE_PORT="${CS_FLASHCARDS_REMOTE_PORT:-8010}"
USERNAME="${CS_FLASHCARDS_USERNAME:-cs}"
PASSWORD="${CS_FLASHCARDS_PASSWORD:-}"
STATE_DIR="$ROOT_DIR/.omx"
PASSWORD_FILE="$STATE_DIR/cs_flashcards_public_password"
CHALOG_CONFIG="/Users/jwp/Developer/ChaLog/.ec2-config"
WIKI_BOOK_SRC="${CS_FLASHCARDS_WIKI_BOOK_SRC:-$ROOT_DIR/../wikidocs-ebook}"
WIKI_GITHUB_TOKEN="${CS_FLASHCARDS_WIKI_GITHUB_TOKEN:-${GITHUB_TOKEN:-${GH_TOKEN:-}}}"
WIKI_GITHUB_REPO="${CS_FLASHCARDS_WIKI_GITHUB_REPO:-}"
WIKI_GITHUB_BRANCH="${CS_FLASHCARDS_WIKI_GITHUB_BRANCH:-}"
WIKI_GITHUB_PATH_PREFIX="${CS_FLASHCARDS_WIKI_GITHUB_PATH_PREFIX:-}"
OPENAI_API_KEY_VALUE="${OPENAI_API_KEY:-${CS_FLASHCARDS_OPENAI_API_KEY:-}}"



if [[ -f "$CHALOG_CONFIG" ]]; then
  # shellcheck disable=SC1090
  source "$CHALOG_CONFIG"
  REMOTE_HOST="${REMOTE_HOST:-${EC2_HOST:-}}"
  REMOTE_USER="${CS_FLASHCARDS_LIGHTSAIL_USER:-${EC2_USER:-ubuntu}}"
  SSH_KEY="${SSH_KEY:-${SSH_KEY_PATH:-${LIGHTSAIL_KEY_PATH:-}}}"
fi

extract_github_repo() {
  local remote_url="${1:-}"
  remote_url="${remote_url%.git}"
  case "$remote_url" in
    https://github.com/*)
      printf '%s\n' "${remote_url#https://github.com/}"
      ;;
    git@github.com:*)
      printf '%s\n' "${remote_url#git@github.com:}"
      ;;
    ssh://git@github.com/*)
      printf '%s\n' "${remote_url#ssh://git@github.com/}"
      ;;
    *)
      return 1
      ;;
  esac
}

verify_sqlite_has_cards() {
  local db_path="$1"
  local label="$2"
  python3 - <<'PY' "$db_path" "$label"
import importlib
import sys
from pathlib import Path

sqlite = importlib.import_module("sqlite3")
path = Path(sys.argv[1])
label = sys.argv[2]
if not path.exists():
    raise SystemExit(f"{label} progress.sqlite 파일이 없습니다: {path}")
with sqlite.connect(path) as conn:
    table = conn.execute(
        "SELECT name FROM sqlite_master WHERE type='table' AND name='cards'"
    ).fetchone()
    if table is None:
        raise SystemExit(f"{label} progress.sqlite 에 cards 테이블이 없습니다: {path}")
    count = int(conn.execute("SELECT COUNT(*) FROM cards").fetchone()[0] or 0)
    if count <= 0:
        raise SystemExit(f"{label} progress.sqlite 에 카드가 없습니다: {path}")
print(f"{label} progress.sqlite 카드 수: {count}")
PY
}

append_env_line() {
  local key="$1"
  local value="$2"
  python3 - <<'PY' "$key" "$value" >> "$TMP_RUNTIME_ENV"
import sys
key, value = sys.argv[1], sys.argv[2]
if "\n" in value or "\r" in value:
    raise SystemExit(f"Refusing multiline runtime secret for {key}")
escaped = value.replace('\\', '\\\\').replace('"', '\\"')
print(f'{key}="{escaped}"')
PY
}



if [[ -d "$WIKI_BOOK_SRC/.git" ]]; then
  if [[ -z "$WIKI_GITHUB_REPO" ]]; then
    ORIGIN_URL="$(git -C "$WIKI_BOOK_SRC" remote get-url origin 2>/dev/null || true)"
    if DETECTED_WIKI_GITHUB_REPO="$(extract_github_repo "$ORIGIN_URL")"; then
      WIKI_GITHUB_REPO="$DETECTED_WIKI_GITHUB_REPO"
    fi
  fi
  if [[ -z "$WIKI_GITHUB_BRANCH" ]]; then
    WIKI_GITHUB_BRANCH="$(git -C "$WIKI_BOOK_SRC" branch --show-current 2>/dev/null || true)"
  fi
fi
WIKI_GITHUB_BRANCH="${WIKI_GITHUB_BRANCH:-main}"
if [[ -n "$WIKI_GITHUB_REPO" && -z "$WIKI_GITHUB_TOKEN" ]] && command -v gh >/dev/null 2>&1; then
  WIKI_GITHUB_TOKEN="$(gh auth token 2>/dev/null || true)"
fi

if [[ ! -f "${SSH_KEY:-}" && -f "/Users/jwp/Developer/ChaLog/LightsailDefaultKey-ap-northeast-2.pem" ]]; then
  SSH_KEY="/Users/jwp/Developer/ChaLog/LightsailDefaultKey-ap-northeast-2.pem"
fi
if [[ -z "$PASSWORD" && -f "$PASSWORD_FILE" ]]; then
  PASSWORD="$(cat "$PASSWORD_FILE")"
fi
if [[ -z "$PASSWORD" ]]; then
  echo "CS_FLASHCARDS_PASSWORD 또는 $PASSWORD_FILE 이 필요합니다." >&2
  exit 1
fi

if [[ -z "${REMOTE_HOST:-}" || ! -f "${SSH_KEY:-}" ]]; then
  echo "Lightsail 접속 정보가 없습니다. CS_FLASHCARDS_LIGHTSAIL_HOST / CS_FLASHCARDS_LIGHTSAIL_KEY를 지정하세요." >&2
  exit 1
fi
if [[ -n "${CS_FLASHCARDS_REMOTE_DB_PATH:-}" && "$CS_FLASHCARDS_REMOTE_DB_PATH" != "$REMOTE_DB_PATH" ]]; then
  echo "원격 DB 경로 변경은 금지됩니다: $CS_FLASHCARDS_REMOTE_DB_PATH" >&2
  exit 1
fi


echo "개념 이미지: SQLite cards 테이블에 URL/미디어를 기록하고 AI 재생성 이미지는 서버 state/ai_images 에 저장"

chmod 400 "$SSH_KEY" 2>/dev/null || true
SSH=(ssh -i "$SSH_KEY" -o BatchMode=yes -o ConnectTimeout=12 -o StrictHostKeyChecking=accept-new "$REMOTE_USER@$REMOTE_HOST")
SCP=(scp -i "$SSH_KEY" -o BatchMode=yes -o ConnectTimeout=12 -o StrictHostKeyChecking=accept-new)

echo "배포 대상: $REMOTE_USER@$REMOTE_HOST:$REMOTE_DIR"
echo "도메인: http://$DOMAIN (443 개방 시 https://$DOMAIN)"
echo "원격 wiki_book 권한: 서버 로컬 원본 유지 (일반 배포에서 덮어쓰지 않음)"
if [[ -n "$WIKI_GITHUB_REPO" && -n "$WIKI_GITHUB_TOKEN" ]]; then
  echo "위키 GitHub 수동 보관 버튼: $WIKI_GITHUB_REPO@$WIKI_GITHUB_BRANCH"
else
  echo "위키 GitHub 수동 보관 버튼: 비활성"
fi
ensure_stage_has_no_sqlite_payload() {
  local stage_dir="$1"
  local archive_path="$2"
  local archive_listing
  local -a staged_sqlite_files=()

  if [[ -e "$stage_dir/state" ]]; then
    echo "배포 스테이지에 state 디렉터리가 포함되면 원격 SQLite를 덮어쓸 수 있으므로 중단합니다: $stage_dir/state" >&2
    exit 1
  fi

  while IFS= read -r staged_file; do
    staged_sqlite_files+=("$staged_file")
  done < <(find "$stage_dir" -type f \( -name '*.sqlite' -o -name '*.sqlite-*' -o -name '*.db' -o -name '*.db-*' \) | sort)
  if (( ${#staged_sqlite_files[@]} > 0 )); then
    printf '배포 스테이지에 SQLite payload가 감지되면 중단합니다:\n' >&2
    printf ' - %s\n' "${staged_sqlite_files[@]}" >&2
    exit 1
  fi

  archive_listing="$(tar -tzf "$archive_path")"
  if grep -Eq '(^|/)(state/|[^/]+\.(sqlite|sqlite-[^/]+|db|db-[^/]+))$' <<<"$archive_listing"; then
    printf '배포 아카이브에 SQLite/state payload가 감지되면 중단합니다:\n%s\n' "$archive_listing" >&2
    exit 1
  fi
}



stage_interview_assets() {
  local source_dir="$1"
  local stage_dir="$2"
  local question_number padded_number
  mkdir -p "$stage_dir/audio" "$stage_dir/fonts"
  # Ship only the mobile site, never the surrounding application materials or render scratch files.
  local asset
  for asset in index.html interview.css audio-player.js underline.js reading-highlight.js focus-study.js questions.md answers.md whiteboard.html whiteboard.css; do
    cp "$source_dir/$asset" "$stage_dir/$asset"
  done
  cp "$source_dir/fonts/PretendardVariable.woff2" "$source_dir/fonts/LICENSE.txt" "$stage_dir/fonts/"
  cp "$source_dir/audio/manifest.json" "$stage_dir/audio/"
  for ((question_number=1; question_number<=100; question_number++)); do
    printf -v padded_number '%03d' "$question_number"
    cp "$source_dir/audio/question-$padded_number.mp3" "$source_dir/audio/answer-$padded_number.mp3" "$stage_dir/audio/"
  done
}

TMP_ARCHIVE="$(mktemp -t cs-flashcards.XXXXXX.tar.gz)"
REMOTE_ARCHIVE="/tmp/cs-flashcards-$(date +%Y%m%dT%H%M%S)-$$.tar.gz"
TMP_STAGE="$(mktemp -d -t cs-flashcards-stage.XXXXXX)"
TMP_RUNTIME_ENV="$(mktemp -t cs-flashcards-runtime.XXXXXX.env)"
cleanup() {
  rm -f "$TMP_ARCHIVE" "$TMP_RUNTIME_ENV"
  rm -rf "$TMP_STAGE"
}
trap cleanup EXIT

append_env_line "CS_FLASHCARDS_USERNAME" "$USERNAME"
append_env_line "CS_FLASHCARDS_PASSWORD" "$PASSWORD"
append_env_line "CS_FLASHCARDS_WIKI_GITHUB_REPO" "$WIKI_GITHUB_REPO"
append_env_line "CS_FLASHCARDS_WIKI_GITHUB_BRANCH" "$WIKI_GITHUB_BRANCH"
append_env_line "CS_FLASHCARDS_WIKI_GITHUB_TOKEN" "$WIKI_GITHUB_TOKEN"
append_env_line "CS_FLASHCARDS_WIKI_GITHUB_PATH_PREFIX" "$WIKI_GITHUB_PATH_PREFIX"
append_env_line "OPENAI_API_KEY" "$OPENAI_API_KEY_VALUE"

if [[ -f "$ROOT_DIR/state/progress.sqlite" ]]; then
  verify_sqlite_has_cards "$ROOT_DIR/state/progress.sqlite" "로컬"
else
  echo "로컬 progress.sqlite 없음: 원격 DB 보존 배포로 로컬 DB 검증을 생략합니다."
fi
mkdir -p "$TMP_STAGE/data"
cp app.py flashcards_backend.py question_generator.py requirements.txt "$TMP_STAGE/"
cp -R static "$TMP_STAGE/"
stage_interview_assets "$ROOT_DIR/applications/class101-interview" "$TMP_STAGE/applications/class101-interview"
mkdir -p "$TMP_STAGE/applications/ucle-interview"
for asset in index.html study.css study.js audio-player.js stack-basics.html source.md answers.md; do
  cp "$ROOT_DIR/applications/ucle-interview/$asset" "$TMP_STAGE/applications/ucle-interview/"
done
cp -R "$ROOT_DIR/applications/ucle-interview/audio" "$TMP_STAGE/applications/ucle-interview/"
cp data/recruitment_schedule_2026.json "$TMP_STAGE/data/"
echo "원격 state/progress.sqlite 보호: 배포 번들에 SQLite 파일을 포함하지 않습니다."

WIKI_PACKAGE_SRC="$WIKI_BOOK_SRC"
if [[ -d "$WIKI_PACKAGE_SRC" ]]; then
  if [[ ! -f "$WIKI_PACKAGE_SRC/README.md" || ! -f "$WIKI_PACKAGE_SRC/TOC.md" || ! -d "$WIKI_PACKAGE_SRC/pages" ]]; then
    echo "위키 문서 디렉터리 구조가 올바르지 않습니다: $WIKI_PACKAGE_SRC" >&2
    exit 1
  fi
  echo "위키 시드 포함: $WIKI_PACKAGE_SRC"
  mkdir -p "$TMP_STAGE/wiki_book_seed"
  cp "$WIKI_PACKAGE_SRC/README.md" "$TMP_STAGE/wiki_book_seed/README.md"
  cp "$WIKI_PACKAGE_SRC/TOC.md" "$TMP_STAGE/wiki_book_seed/TOC.md"
  cp -R "$WIKI_PACKAGE_SRC/pages" "$TMP_STAGE/wiki_book_seed/"
  # The wiki workspace may contain local agent state under pages/.omx.
  # Never ship that state directory or let the SQLite payload guard reject a
  # otherwise valid application bundle.
  rm -rf "$TMP_STAGE/wiki_book_seed/pages/.omx"
else
  echo "경고: 위키 문서 디렉터리를 찾지 못해 위키 시드 없이 배포합니다: $WIKI_PACKAGE_SRC"
fi
COPYFILE_DISABLE=1 tar --no-xattrs -czf "$TMP_ARCHIVE" -C "$TMP_STAGE" .
ensure_stage_has_no_sqlite_payload "$TMP_STAGE" "$TMP_ARCHIVE"

"${SSH[@]}" "mkdir -p '$REMOTE_DIR' '$REMOTE_DIR/backups'"
"${SCP[@]}" "$TMP_ARCHIVE" "$REMOTE_USER@$REMOTE_HOST:$REMOTE_ARCHIVE"
"${SCP[@]}" "$TMP_RUNTIME_ENV" "$REMOTE_USER@$REMOTE_HOST:/tmp/cs-flashcards-runtime.env"
rm -f "$TMP_ARCHIVE"

"${SSH[@]}" bash -s -- "$REMOTE_DIR" "$REMOTE_ARCHIVE" "$REMOTE_PORT" "$DOMAIN" "$ORIGIN_DOMAIN" <<'REMOTE'
set -euo pipefail
REMOTE_DIR="$1"
REMOTE_ARCHIVE="$2"
REMOTE_PORT="$3"
DOMAIN="$4"
ORIGIN_DOMAIN="$5"
RUNTIME_ENV_PATH="$REMOTE_DIR/.runtime-secrets.env"
REMOTE_DB_PATH="$REMOTE_DIR/state/progress.sqlite"
PREVIOUS_WIKI_GITHUB_TOKEN="$(python3 - <<'PY' "$RUNTIME_ENV_PATH"
import ast
import sys
from pathlib import Path

env_path = Path(sys.argv[1])
if not env_path.exists():
    print("")
    raise SystemExit(0)
values: dict[str, str] = {}
for raw_line in env_path.read_text(encoding='utf-8').splitlines():
    line = raw_line.strip()
    if not line or line.startswith('#') or '=' not in line:
        continue
    key, raw_value = line.split('=', 1)
    key = key.strip()
    raw_value = raw_value.strip()
    if raw_value.startswith('"') and raw_value.endswith('"'):
        value = ast.literal_eval(raw_value)
    else:
        value = raw_value
    values[key] = value
print(values.get('CS_FLASHCARDS_WIKI_GITHUB_TOKEN', ''))
PY
)"


export DEBIAN_FRONTEND=noninteractive
sudo apt-get update -y >/dev/null
sudo apt-get install -y git python3 python3-venv python3-pip nginx certbot python3-certbot-nginx >/dev/null

mkdir -p "$REMOTE_DIR" "$REMOTE_DIR/state" "$REMOTE_DIR/backups"
if [[ ! -f "$REMOTE_DB_PATH" ]]; then
  echo "원격 SQLite 파일이 없으면 배포를 중단합니다: $REMOTE_DB_PATH" >&2
  exit 1
fi
install -m 600 /tmp/cs-flashcards-runtime.env "$RUNTIME_ENV_PATH"
rm -f /tmp/cs-flashcards-runtime.env
if [[ -n "$PREVIOUS_WIKI_GITHUB_TOKEN" ]]; then
  python3 - <<'PY' "$RUNTIME_ENV_PATH" "$PREVIOUS_WIKI_GITHUB_TOKEN"
import sys
from pathlib import Path

env_path = Path(sys.argv[1])
preserved_token = sys.argv[2]
raw_lines = env_path.read_text(encoding='utf-8').splitlines()
updated: list[str] = []
seen = False
replaced = False
escaped = preserved_token.replace('\\', '\\\\').replace('"', '\\"')
for raw_line in raw_lines:
    stripped = raw_line.strip()
    if stripped.startswith('CS_FLASHCARDS_WIKI_GITHUB_TOKEN='):
        seen = True
        if stripped == 'CS_FLASHCARDS_WIKI_GITHUB_TOKEN=""':
            updated.append(f'CS_FLASHCARDS_WIKI_GITHUB_TOKEN="{escaped}"')
            replaced = True
        else:
            updated.append(raw_line)
    else:
        updated.append(raw_line)
if not seen:
    updated.append(f'CS_FLASHCARDS_WIKI_GITHUB_TOKEN="{escaped}"')
    replaced = True
if replaced:
    env_path.write_text('\n'.join(updated) + '\n', encoding='utf-8')
PY
fi

# Remove stale pre-flattened layout from older deployments.
rm -rf "$REMOTE_DIR/cs_flashcards"
tar -xzf "$REMOTE_ARCHIVE" -C "$REMOTE_DIR"
rm -f "$REMOTE_ARCHIVE"
rm -rf "$REMOTE_DIR/static/generated"
if [[ -d "$REMOTE_DIR/wiki_book_seed/pages" ]]; then
  if [[ -d "$REMOTE_DIR/wiki_book/pages" ]]; then
    echo "원격 wiki_book 보존: 기존 서버 위키를 그대로 유지합니다."
  else
    echo "원격 wiki_book 부트스트랩: 로컬 시드로 초기화합니다."
    mv "$REMOTE_DIR/wiki_book_seed" "$REMOTE_DIR/wiki_book"
  fi
fi
rm -rf "$REMOTE_DIR/wiki_book_seed"
cd "$REMOTE_DIR"
python3 -m venv .venv
.venv/bin/python -m pip install -q --upgrade pip
.venv/bin/python -m pip install -q -r requirements.txt
.venv/bin/python - <<'PY'
import json
import app
summary = app.progress_db_runtime_summary(app.PROGRESS_DB_PATH)
print("SQLite runtime db:", json.dumps(summary, ensure_ascii=False))
if not summary.get("ok"):
    raise SystemExit(f"Runtime progress DB is not healthy: {summary}")
PY

sudo tee /etc/systemd/system/cs-flashcards.service >/dev/null <<EOF
[Unit]
Description=CS Flashcards FastAPI
After=network.target

[Service]
Type=simple
User=ubuntu
WorkingDirectory=$REMOTE_DIR
Environment=CS_FLASHCARD_BACKUP_DIR=$REMOTE_DIR/backups
Environment=CS_FLASHCARD_PROGRESS_DB=$REMOTE_DB_PATH
Environment=CS_FLASHCARD_PROGRESS_DB_MUST_EXIST=1
Environment=CS_FLASHCARDS_WIKI_BOOK_DIR=$REMOTE_DIR/wiki_book
EnvironmentFile=$RUNTIME_ENV_PATH
ExecStart=$REMOTE_DIR/.venv/bin/uvicorn app:app --host 127.0.0.1 --port $REMOTE_PORT
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

sudo systemctl disable --now cs-flashcards-wiki-sync.timer >/dev/null 2>&1 || true
sudo rm -f /etc/systemd/system/cs-flashcards-wiki-sync.service /etc/systemd/system/cs-flashcards-wiki-sync.timer
rm -f "$REMOTE_DIR/bin/sync_wiki_book.sh"
rm -rf "$REMOTE_DIR/state/wiki_repo"

sudo systemctl daemon-reload
sudo systemctl enable cs-flashcards >/dev/null
sudo systemctl restart cs-flashcards
sleep 1
sudo systemctl --no-pager --full status cs-flashcards | sed -n '1,18p'

write_nginx_http() {
  sudo tee /etc/nginx/sites-available/cs-flashcards >/dev/null <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name $DOMAIN $ORIGIN_DOMAIN;

    client_max_body_size 20m;

    location ^~ /.well-known/acme-challenge/ { root /var/www/html; }

    location / {
        proxy_pass http://127.0.0.1:$REMOTE_PORT;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
    }
}
EOF
}

write_nginx_http
sudo ln -sf /etc/nginx/sites-available/cs-flashcards /etc/nginx/sites-enabled/cs-flashcards
sudo nginx -t
sudo systemctl reload nginx

if command -v certbot >/dev/null 2>&1; then
  # HTTPS 인증서는 발급하되, Lightsail 외부 방화벽에서 443이 닫혀 있을 수 있으므로
  # HTTP를 강제 HTTPS로 리다이렉트하지 않습니다. 443이 열린 환경에서는 HTTPS도 동작합니다.
  # 공개 도메인($DOMAIN)은 Vercel을 가리키므로 이 서버를 가리키는 원본 도메인에 인증서를 발급합니다.
  # Vercel 프록시는 https://$ORIGIN_DOMAIN 으로 요청합니다.
  sudo certbot certonly --webroot -w /var/www/html -d "$ORIGIN_DOMAIN" --cert-name "$ORIGIN_DOMAIN" --non-interactive --agree-tos --register-unsafely-without-email --keep-until-expiring || true
  write_nginx_http
  if sudo test -f "/etc/letsencrypt/live/$ORIGIN_DOMAIN/fullchain.pem" && sudo test -f "/etc/letsencrypt/live/$ORIGIN_DOMAIN/privkey.pem"; then
    sudo tee -a /etc/nginx/sites-available/cs-flashcards >/dev/null <<EOF

server {
    listen 443 ssl;
    listen [::]:443 ssl;
    server_name $DOMAIN $ORIGIN_DOMAIN;

    ssl_certificate /etc/letsencrypt/live/$ORIGIN_DOMAIN/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/$ORIGIN_DOMAIN/privkey.pem;
    include /etc/letsencrypt/options-ssl-nginx.conf;
    ssl_dhparam /etc/letsencrypt/ssl-dhparams.pem;

    client_max_body_size 20m;

    location / {
        proxy_pass http://127.0.0.1:$REMOTE_PORT;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
    }
}
EOF
  fi
  sudo nginx -t && sudo systemctl reload nginx
fi

RUNTIME_BASIC_AUTH_HEADER="$(python3 - <<'PY' "$RUNTIME_ENV_PATH"
import ast
import base64
import sys
from pathlib import Path

env_path = Path(sys.argv[1])
values: dict[str, str] = {}
for raw_line in env_path.read_text(encoding='utf-8').splitlines():
    line = raw_line.strip()
    if not line or line.startswith('#') or '=' not in line:
        continue
    key, raw_value = line.split('=', 1)
    key = key.strip()
    raw_value = raw_value.strip()
    if raw_value.startswith('"') and raw_value.endswith('"'):
        value = ast.literal_eval(raw_value)
    else:
        value = raw_value
    values[key] = value
pair = f"{values['CS_FLASHCARDS_USERNAME']}:{values['CS_FLASHCARDS_PASSWORD']}".encode()
print(base64.b64encode(pair).decode())
PY
)"
curl --fail --show-error --silent \
  -H "Authorization: Basic $RUNTIME_BASIC_AUTH_HEADER" \
  "http://127.0.0.1:$REMOTE_PORT/api/health"
REMOTE

echo
echo "✅ Lightsail 배포 완료"
echo "주소: http://$DOMAIN"
echo "HTTPS: https://$DOMAIN (Lightsail 네트워크 방화벽 443 개방 시)"
echo "아이디: $USERNAME"
