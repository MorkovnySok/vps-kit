#!/usr/bin/env bash
# vps-kit: self-contained VPS bootstrap. Files embedded below by build.sh.
set -Eeuo pipefail
umask 022

PUBLIC_IP=''
SSH_PORT=''
while (($#)); do
  case "$1" in
    --ip) PUBLIC_IP="${2:?missing IP}"; shift 2 ;;
    --ssh-port) SSH_PORT="${2:?missing SSH port}"; shift 2 ;;
    -h|--help)
      cat <<'HELP'
vps-kit — подготовка Ubuntu/Debian VPS для Docker Compose-приложений.

Использование: sudo bash install.sh [--ip PUBLIC_IPV4] [--ssh-port PORT]

  --ip IPV4        Публичный IPv4 для SSH и адресов sslip.io.
                   По умолчанию: сохранённый IP, иначе автоопределение.
  --ssh-port PORT  Уже настроенный порт sshd. Скрипт не меняет SSH-порт.
                   По умолчанию: сохранённый порт, иначе 22.
  -h, --help       Показать эту справку.

Примеры:
  sudo bash install.sh --ip PUBLIC_IPV4
  sudo bash install.sh --ip PUBLIC_IPV4 --ssh-port 2222
  sudo bash install.sh   # повторная установка с сохранёнными IP/портом

Устанавливает Docker/Compose, Caddy, gh, Python и vpsctl; добавляет пользователя deploy.
Дополняет Caddyfile импортом управляемых сайтов; firewall и sshd_config не меняет.
После установки: sudo vpsctl — главное меню; sudo vpsctl project add — мастер.
Личная VPN для телефона и ПК: sudo vpsctl vpn setup (Headscale + собственный DERP).
HELP
      exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done

if [[ "$EUID" -ne 0 ]]; then
  echo 'Run as root: sudo bash install.sh --ip YOUR_PUBLIC_IP' >&2
  exit 1
fi

# Preserve explicitly configured connection settings on subsequent installs.
SAVED_IP='-'
SAVED_PORT='22'
if [[ -f /etc/vps-kit/config.json ]]; then
  read -r SAVED_IP SAVED_PORT < <(python3 - <<'PY'
import json
from pathlib import Path
p = Path('/etc/vps-kit/config.json')
config = json.loads(p.read_text()) if p.exists() else {}
print(config.get('public_ip') or '-', config.get('ssh_port') or 22)
PY
)
fi
if [[ -z "$PUBLIC_IP" && "$SAVED_IP" != '-' ]]; then PUBLIC_IP="$SAVED_IP"; fi
SSH_PORT="${SSH_PORT:-$SAVED_PORT}"

. /etc/os-release
if [[ "${ID:-}" != ubuntu && "${ID:-}" != debian ]]; then
  echo "Only Ubuntu and Debian are supported (detected ${ID:-unknown})." >&2
  exit 1
fi
command -v systemctl >/dev/null || { echo 'Requires systemd VPS (not an unprivileged container).' >&2; exit 1; }

export DEBIAN_FRONTEND=noninteractive
log() { printf '\n\033[1;34m[vps-kit]\033[0m %s\n' "$*"; }
log 'Installing dependencies'
apt-get update -y
apt-get install -y ca-certificates curl gnupg python3 python3-cryptography python3-dotenv git jq openssh-client openssh-server util-linux apt-transport-https

if [[ -z "$PUBLIC_IP" ]]; then
  PUBLIC_IP="$(curl -4fsSL --max-time 7 https://api.ipify.org || true)"
fi
if [[ -n "$PUBLIC_IP" ]]; then
  python3 - "$PUBLIC_IP" <<'PY'
import ipaddress,sys
try:
    ip = ipaddress.ip_address(sys.argv[1]); assert ip.version == 4 and ip.is_global
except (ValueError, AssertionError):
    sys.exit('Please pass a public IPv4 using --ip')
PY
else
  log 'Public IP not detected. Pass --ip when re-running to use sslip.io domains.'
fi
if ! [[ "$SSH_PORT" =~ ^[0-9]+$ ]] || ((SSH_PORT < 1 || SSH_PORT > 65535)); then
  echo 'Invalid --ssh-port' >&2; exit 1
fi

if ! command -v docker >/dev/null || ! docker compose version >/dev/null 2>&1; then
  log 'Setting up official Docker APT repository'
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL "https://download.docker.com/linux/$ID/gpg" -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  cat > /etc/apt/sources.list.d/docker.sources <<EOF
Types: deb
URIs: https://download.docker.com/linux/$ID
Suites: ${UBUNTU_CODENAME:-$VERSION_CODENAME}
Components: stable
Architectures: $(dpkg --print-architecture)
Signed-By: /etc/apt/keyrings/docker.asc
EOF
  apt-get update -y
  apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
else
  log 'Docker Engine and Compose already installed; leaving existing packages intact'
fi
systemctl enable --now docker

if ! command -v caddy >/dev/null; then
  log 'Installing Caddy from the official stable repository'
  apt-get install -y debian-keyring debian-archive-keyring
  curl -fsSL https://dl.cloudsmith.io/public/caddy/stable/gpg.key | gpg --dearmor --yes -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
  curl -fsSL https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt -o /etc/apt/sources.list.d/caddy-stable.list
  chmod a+r /usr/share/keyrings/caddy-stable-archive-keyring.gpg /etc/apt/sources.list.d/caddy-stable.list
  apt-get update -y
  apt-get install -y caddy
else
  log 'Caddy already installed'
fi

if ! command -v gh >/dev/null; then
  log 'Installing GitHub CLI for optional GitHub secret provisioning'
  apt-get install -y gh
fi

if ! id deploy >/dev/null 2>&1; then
  log 'Creating deploy user'
  useradd --create-home --shell /bin/bash deploy
fi
usermod -aG docker deploy
install -d -m 700 -o deploy -g deploy /home/deploy/.ssh
if [[ ! -f /home/deploy/.ssh/authorized_keys ]]; then
  install -m 600 -o deploy -g deploy /dev/null /home/deploy/.ssh/authorized_keys
fi
install -d -m 755 /opt/apps /etc/vps-kit/projects /etc/caddy/vps-kit /usr/local/libexec/vps-kit
install -d -m 700 /root/.local/share/vps-kit/pending-keys

log 'Writing server configuration'
python3 - "$PUBLIC_IP" "$SSH_PORT" <<'PY'
import json, sys
from pathlib import Path
p = Path('/etc/vps-kit/config.json')
config = json.loads(p.read_text()) if p.exists() else {}
if sys.argv[1]: config['public_ip'] = sys.argv[1]
config['ssh_port'] = int(sys.argv[2])
p.write_text(json.dumps(config, indent=2) + '\n')
p.chmod(0o644)
PY

log 'Ensuring Caddy imports managed project sites without replacing existing config'
CADDYFILE=/etc/caddy/Caddyfile
IMPORT_LINE='import /etc/caddy/vps-kit/*.caddy'
if [[ ! -f "$CADDYFILE" ]]; then
  printf '# Managed sites are included below\n%s\n' "$IMPORT_LINE" > "$CADDYFILE"
elif ! grep -Fxq "$IMPORT_LINE" "$CADDYFILE"; then
  cp -p "$CADDYFILE" "$CADDYFILE.vps-kit-backup.$(date +%Y%m%d-%H%M%S)"
  printf '\n# vps-kit managed sites\n%s\n' "$IMPORT_LINE" >> "$CADDYFILE"
fi
caddy validate --config "$CADDYFILE"
systemctl enable --now caddy
systemctl reload caddy

log 'Installing CLI and restricted SSH deployment receiver'
# BEGIN GENERATED BINARIES: build.sh inserts transparent source below.
cat > /usr/local/bin/vpsctl <<'VPSCTL_SCRIPT'
#!/usr/bin/env python3
"""vps-kit: project provisioning for GitHub-hosted CI + SSH deploy."""
import argparse
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import subprocess
import sys

sys.path.append(os.getenv('VPSKIT_LIBEXEC', '/usr/local/libexec/vps-kit'))
import vpskit_vpn

CONFIG = Path(os.getenv('VPSKIT_CONFIG', '/etc/vps-kit/config.json'))
PROJECT_DIR = Path(os.getenv('VPSKIT_PROJECTS', '/etc/vps-kit/projects'))
APPS_DIR = Path(os.getenv('VPSKIT_APPS', '/opt/apps'))
CADDY_DIR = Path(os.getenv('VPSKIT_CADDY_DIR', '/etc/caddy/vps-kit'))
AUTH_KEYS = Path(os.getenv('VPSKIT_AUTH_KEYS', '/home/deploy/.ssh/authorized_keys'))
KEY_DIR = Path(os.getenv('VPSKIT_KEY_DIR', '/root/.local/share/vps-kit/pending-keys'))
RECEIVER = os.getenv('VPSKIT_RECEIVER', '/usr/local/libexec/vps-kit/receive-deploy')
HOST_KEY = Path(os.getenv('VPSKIT_HOST_KEY', '/etc/ssh/ssh_host_ed25519_key.pub'))
VALID_SLUG = re.compile(r'^[a-z][a-z0-9-]{1,38}$')
VALID_REPO = re.compile(r'^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$')
VALID_PATH = re.compile(r'^(?!/)(?!.*(?:^|/)\.\.(?:/|$))[a-zA-Z0-9_./-]+$')
VALID_BRANCH = re.compile(r'^[A-Za-z0-9._/-]+$')
VALID_HOST = re.compile(r'^[a-zA-Z0-9][a-zA-Z0-9.-]{0,251}[a-zA-Z0-9]$')


def error(msg):
    raise SystemExit(f'Ошибка: {msg}')


def run(*args, input=None, check=True):
    return subprocess.run(args, check=check, input=input, text=True)


def needs_root():
    if os.geteuid() != 0 and os.getenv('VPSKIT_ALLOW_NONROOT') != '1':
        error('для этой команды нужны права root. Повтори её с sudo.')


def load_json(path):
    if not path.exists():
        error(f'не найден {path}. Сначала установи vps-kit: sudo bash install.sh --ip PUBLIC_IPV4')
    try:
        return json.loads(path.read_text())
    except json.JSONDecodeError:
        error(f'не удалось прочитать JSON в {path}. Проверь файл перед повторным запуском.')


def projects():
    return [load_json(f) for f in sorted(PROJECT_DIR.glob('*.json'))]


def read_project(slug):
    if not VALID_SLUG.fullmatch(slug):
        error('некорректное имя проекта. Посмотри имена: vpsctl status')
    f = PROJECT_DIR / f'{slug}.json'
    if not f.exists():
        error(f'проект {slug!r} не найден. Посмотри имена: vpsctl status')
    return load_json(f)


class WizardCancelled(Exception):
    pass


def is_interactive():
    return sys.stdin.isatty() and sys.stdout.isatty()


def require_terminal():
    if not is_interactive():
        error('мастеру нужен интерактивный терминал. Подключись по SSH или используй параметры из vpsctl project add --help.')


def choose(title, options, default=0):
    """Small SSH-friendly menu, with a plain numbered fallback for dumb terminals."""
    print(f'\n{title}')
    terminal = shutil.get_terminal_size()
    if (not is_interactive() or os.name != 'posix' or os.getenv('TERM', '') in ('', 'dumb')
            or terminal.lines < len(options) + 4 or terminal.columns < 60):
        for i, label in enumerate(options, 1):
            print(f'  {i}. {label}')
        while True:
            value = input(f'Номер [Enter = {default + 1}]: ').strip()
            if not value:
                return default
            if value.isascii() and value.isdigit() and 1 <= int(value) <= len(options):
                return int(value) - 1
            print(f'Введи число от 1 до {len(options)}.')

    import select
    import termios
    import tty

    print('↑/↓ — выбор · 1–9 — быстрый выбор · Enter — продолжить · Esc — отмена')
    width = shutil.get_terminal_size().columns
    selected = default

    def draw():
        for i, label in enumerate(options):
            line = f' {">" if i == selected else " "} {i + 1}. {label}'
            print('\r\033[2K' + line[:max(1, width - 1)])
        sys.stdout.flush()

    draw()
    fd = sys.stdin.fileno()
    original = termios.tcgetattr(fd)
    try:
        tty.setcbreak(fd, termios.TCSANOW)
        sys.stdout.write('\033[?25l')
        sys.stdout.flush()
        while True:
            key = os.read(fd, 1)
            if not key:
                raise EOFError
            if key == b'\x03':
                raise KeyboardInterrupt
            if key == b'\x1b':
                sequence = b''
                while len(sequence) < 2 and select.select([fd], [], [], 0.15)[0]:
                    sequence += os.read(fd, 1)
                if sequence in (b'[A', b'OA'):
                    selected = (selected - 1) % len(options)
                elif sequence in (b'[B', b'OB'):
                    selected = (selected + 1) % len(options)
                else:
                    raise WizardCancelled
            elif key in (b'\r', b'\n'):
                print(f'Выбрано: {options[selected]}')
                return selected
            elif key in b'123456789' and int(key) <= len(options):
                selected = int(key) - 1
            else:
                continue
            sys.stdout.write(f'\033[{len(options)}A')
            draw()
    finally:
        termios.tcsetattr(fd, termios.TCSADRAIN, original)
        sys.stdout.write('\033[?25h')
        sys.stdout.flush()


def ask(label, default=None, validate=None):
    while True:
        suffix = f' [{default}]' if default is not None else ''
        value = input(f'{label}{suffix}: ').strip()
        value = value or (str(default) if default is not None else '')
        message = validate(value) if validate else (None if value else 'Ответ не должен быть пустым.')
        if message:
            print(f'  {message}')
        else:
            return value


def normalize_repo(value):
    if value.startswith('https://github.com/'):
        return value.removeprefix('https://github.com/').rstrip('/').removesuffix('.git')
    return value


def slug_problem(value):
    if not VALID_SLUG.fullmatch(value):
        return 'Имя: 2–39 строчных латинских букв, цифр или дефисов; первая — буква.'
    if value == vpskit_vpn.PROJECT:
        return f'Имя {value} зарезервировано для VPN. Выбери другое имя проекта.'
    if (PROJECT_DIR / f'{value}.json').exists():
        return f'Проект {value} уже зарегистрирован. Выбери другое имя.'
    if (KEY_DIR / f'{value}.key').exists() or (KEY_DIR / f'{value}.key.pub').exists():
        return f'Для {value} остался ключ после предыдущей попытки. Проверь {KEY_DIR} или выбери другое имя.'


def repo_problem(value):
    repo = normalize_repo(value)
    if not VALID_REPO.fullmatch(repo) or '..' in repo:
        return 'Укажи OWNER/REPO или ссылку https://github.com/OWNER/REPO.'


def compose_problem(value):
    path = PurePosixPath(value)
    if (not VALID_PATH.fullmatch(value) or path.is_absolute() or '..' in path.parts
            or not path.name or value.endswith('/') or path == PurePosixPath('.')):
        return 'Нужен путь к файлу относительно корня репозитория, например deploy/compose.yaml, без ..'


def branch_problem(value):
    if not VALID_BRANCH.fullmatch(value) or '..' in value or value.startswith(('-', '/')):
        return 'Укажи имя ветки, например main или release/production.'


def port_problem(value):
    if not str(value).isascii() or not str(value).isdigit() or not 1024 <= int(value) <= 65535:
        return 'Порт на VPS должен быть числом от 1024 до 65535.'
    for p in projects():
        if p.get('port') == int(value):
            return f'Порт {value} уже занят проектом {p["slug"]}. Выбери другой.'
    vpn = vpskit_vpn.settings()
    if vpn and vpn['port'] == int(value):
        return f'Порт {value} уже используется Headscale. Выбери другой.'


def domain_problem(value):
    if not VALID_HOST.fullmatch(value) or '..' in value:
        return 'Нужен домен без https:// и пути, например app.example.com.'
    for p in projects():
        if p.get('domain') == value.lower():
            return f'Домен {value} уже используется проектом {p["slug"]}.'
    vpn = vpskit_vpn.settings()
    if vpn and vpn['domain'] == value.lower():
        return f'Домен {value} уже используется Headscale.'


def project_wizard(a):
    require_terminal()
    needs_root()
    settings = load_json(CONFIG)
    print('\nМастер добавления проекта')
    print('Enter принимает значение в скобках. Ctrl+C отменяет ввод.')
    print('Сначала соберём ответы; файлы и ключ будут созданы после подтверждения.')
    while True:
        a.repo = normalize_repo(ask('1/7 Репозиторий GitHub (OWNER/REPO или ссылка)', a.repo, repo_problem))
        suggestion = re.sub(r'[^a-z0-9-]+', '-', a.repo.split('/')[1].lower()).strip('-')[:39]
        if not VALID_SLUG.fullmatch(suggestion):
            suggestion = 'myapp'
        a.slug = ask('2/7 Имя проекта на VPS', a.slug or suggestion, slug_problem)
        print('Compose-файл должен находиться в репозитории приложения.')
        choices = ['compose.yaml', 'docker-compose.yml', 'Другой путь']
        index = choose('3/7 Compose-файл', choices, choices.index(a.compose) if a.compose in choices[:2] else (2 if a.compose else 0))
        a.compose = choices[index] if index < 2 else ask('Путь к Compose-файлу', a.compose, compose_problem)
        a.branch = ask('4/7 Ветка для автодеплоя', a.branch or 'main', branch_problem)
        used = {p['port'] for p in projects()}
        suggested_port = next((port for port in range(8081, 65536) if port not in used), 8081)
        print('Это порт на VPS, а не внутри контейнера. В Compose: 127.0.0.1:ПОРТ:ВНУТРЕННИЙ_ПОРТ.')
        a.port = int(ask('5/7 Порт приложения на VPS', a.port or suggested_port, port_problem))
        domains = ['Свой домен (A-запись должна указывать на VPS)']
        if settings.get('public_ip'):
            domains.insert(0, 'Бесплатный адрес sslip.io по IP сервера')
        auto_domain = f'{a.slug}.{(settings.get("public_ip") or "").replace(".", "-")}.sslip.io'
        index = choose('6/7 Адрес приложения', domains, 1 if len(domains) == 2 and a.domain and a.domain != auto_domain else 0)
        if len(domains) == 2 and index == 0:
            a.domain = auto_domain
            message = domain_problem(a.domain)
            if message:
                print(message)
                continue
        else:
            a.domain = ask('Домен', a.domain, domain_problem).lower()
        a.no_caddy = choose('7/7 Настроить HTTPS через Caddy?', [
            'Создать сайт Caddy для этого проекта',
            'Настрою маршрутизацию сам / сайт уже существует',
        ], int(a.no_caddy)) == 1
        print('\nПроверь перед созданием:')
        for label, value in [('Проект', a.slug), ('Репозиторий', a.repo), ('Ветка', a.branch),
                             ('Compose', a.compose), ('Адрес', f'https://{a.domain}'),
                             ('Порт', f'127.0.0.1:{a.port}'), ('Caddy', 'вручную' if a.no_caddy else 'создать сайт')]:
            print(f'  {label:12} {value}')
        print(f'  Production env: {APPS_DIR / a.slug / "shared/.env"}')
        print('  Будут созданы каталог проекта и отдельный SSH-ключ. Репозиторий GitHub пока не изменится.')
        action = choose('Всё верно?', ['Создать проект', 'Изменить ответы', 'Отмена'])
        if action == 0:
            return a
        if action == 2:
            return None


def write_secret(p, data):
    p.parent.mkdir(parents=True, exist_ok=True)
    fd = os.open(str(p), os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
    with os.fdopen(fd, 'w') as out:
        out.write(data)


def vapid_env():
    """current resolves to releases/<sha>. Keep the release's .env symlink intact."""
    cwd = Path.cwd()
    apps = APPS_DIR.resolve()
    if cwd.is_relative_to(apps):
        parts = cwd.relative_to(apps).parts
        if parts and VALID_SLUG.fullmatch(parts[0]) and (PROJECT_DIR / f'{parts[0]}.json').is_file():
            base = apps / parts[0]
            shared = base / 'shared'
            if shared.is_symlink() or not shared.is_dir():
                error(f'проверь каталог {shared}.')
            if cwd in (base, shared) or parts[1:2] == ('releases',):
                return shared / '.env'
    return cwd / '.env'


def vapid_subject(value):
    if re.fullmatch(r'(?:mailto:)?[a-zA-Z0-9_.+%-]+@[a-zA-Z0-9.-]+', value):
        return 'mailto:' + value.removeprefix('mailto:')
    if re.fullmatch(r'https://[a-zA-Z0-9.-]+(?::[0-9]+)?(?:/[a-zA-Z0-9._~/-]*)?', value):
        return value
    error('укажи контактный email или HTTPS-адрес в VAPID_SUBJECT либо через --subject.')


def vapid_content(text, subject):
    import base64
    import io
    try:
        from cryptography.hazmat.primitives.asymmetric import ec
        from cryptography.hazmat.primitives.serialization import Encoding, PublicFormat
        from dotenv.parser import parse_stream
    except ImportError:
        error('для Web Push установи зависимости: sudo apt install python3-cryptography python3-dotenv')

    def encode(data):
        return base64.urlsafe_b64encode(data).decode('ascii').rstrip('=')

    public, private, contact = 'VAPID_PUBLIC_KEY', 'VAPID_PRIVATE_KEY', 'VAPID_SUBJECT'
    values = {}
    lines = []
    positions = {}
    bom = '\ufeff' if text.startswith('\ufeff') else ''
    # Parse without evaluating or interpolating any existing project variables.
    for item in parse_stream(io.StringIO(text[len(bom):])):
        line = item.original.string
        if item.error:
            error(f'не удалось разобрать .env, строка {item.original.line}. Файл не изменён.')
        if item.key in (public, private, contact):
            if item.key in positions:
                error(f'{item.key} встречается в .env несколько раз. Удали дубликаты.')
            positions[item.key] = len(lines)
            if item.value is None:
                error(f'проверь формат {item.key} в .env. Ожидается строка ИМЯ=значение.')
            # python-dotenv treats a comment after an empty assignment as a value.
            if item.value and not re.match(r'[ \t]+#', line.partition('=')[2]):
                values[item.key] = item.value
        lines.append(line)

    if (public in values) != (private in values):
        error('в .env есть только один ключ VAPID. Восстанови полную пару из резервной копии.')
    if public in values:
        try:
            raw = base64.urlsafe_b64decode(values[private] + '=')
            if len(raw) != 32 or encode(raw) != values[private]:
                raise ValueError
            key = ec.derive_private_key(int.from_bytes(raw, 'big'), ec.SECP256R1())
        except ValueError:
            error('некорректный VAPID_PRIVATE_KEY. Файл не изменён.')
    else:
        key = ec.generate_private_key(ec.SECP256R1())
    point = key.public_key().public_bytes(Encoding.X962, PublicFormat.UncompressedPoint)
    if public in values and values[public] != encode(point):
        error('ключи VAPID не совпадают. Файл не изменён.')

    if contact in values:
        if not values[contact].startswith(('mailto:', 'https://')):
            error('добавь префикс mailto: или https:// к VAPID_SUBJECT в .env.')
        if subject is not None and vapid_subject(subject) != values[contact]:
            error('VAPID_SUBJECT уже задан. Для изменения контакта отредактируй .env.')
        subject = values[contact]
    elif subject is None:
        if not is_interactive():
            error('укажи контакт: vpsctl vapid --subject admin@example.com')
        subject = ask('Контакт для Web Push (email или HTTPS-адрес)')
    subject = vapid_subject(subject)
    newline = '\r\n' if '\r\n' in text else '\n'
    additions = []
    secret = encode(key.private_numbers().private_value.to_bytes(32, 'big'))
    for name, value in [(public, encode(point)), (private, secret), (contact, subject)]:
        if name in values:
            continue
        if name in positions:
            i = positions[name]
            prefix, _, tail = lines[i].partition('=')
            tail = re.sub(r"""^([ \t]*)(?:''|"")""", r'\1', tail)
            if tail.startswith('#'):
                tail = ' ' + tail
            lines[i] = prefix + '=' + value + tail
        else:
            additions.append(name + '=' + value + newline)
    result = ''.join(lines)
    if additions and result and not result.endswith('\n'):
        result += newline
    return bom + result + ''.join(additions)


def vapid_generate(a):
    import fcntl
    import stat
    import tempfile

    path = vapid_env()
    # Lock the directory, since replacing .env also replaces its inode.
    directory = os.open(path.parent, os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fcntl.flock(directory, fcntl.LOCK_EX)
        try:
            fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        except FileNotFoundError:
            owner = os.fstat(directory)
            text = ''
            version = None
        else:
            with os.fdopen(fd, encoding='utf-8', newline='') as src:
                owner = os.fstat(fd)
                if not stat.S_ISREG(owner.st_mode):
                    error(f'{path} должен быть обычным файлом.')
                version = (owner.st_ino, owner.st_ctime_ns)
                text = src.read()
        updated = vapid_content(text, a.subject)
        # An editor may have saved .env while the contact prompt was open.
        try:
            current = path.lstat()
            unchanged = version == (current.st_ino, current.st_ctime_ns)
        except FileNotFoundError:
            unchanged = version is None
        if not unchanged:
            error(f'{path} изменился во время ввода. Повтори команду.')
        if updated == text and stat.S_IMODE(owner.st_mode) == 0o600:
            print(f'VAPID уже настроен. Файл {path} не изменён.')
            return
        with tempfile.NamedTemporaryFile(dir=path.parent, prefix='.env.', delete=False) as tmp:
            try:
                tmp.write(updated.encode('utf-8'))
                tmp.flush()
                if os.geteuid() == 0:
                    os.fchown(tmp.fileno(), owner.st_uid, owner.st_gid)
                os.fchmod(tmp.fileno(), 0o600)
                os.fsync(tmp.fileno())
                os.replace(tmp.name, path)
            finally:
                Path(tmp.name).unlink(missing_ok=True)
    except UnicodeDecodeError:
        error(f'проверь кодировку {path}. Ожидается UTF-8.')
    finally:
        os.close(directory)
    print(f'VAPID настроен в {path}. Пересоздай контейнер приложения, чтобы применить изменения.')


def project_add(a):
    needs_root()
    slug, repo = a.slug, normalize_repo(a.repo)
    for validate, value in [(slug_problem, slug), (repo_problem, repo), (compose_problem, a.compose),
                            (branch_problem, a.branch), (port_problem, a.port)]:
        message = validate(value)
        if message:
            error(message)
    settings = load_json(CONFIG)
    if a.domain:
        domain = a.domain.lower()
    else:
        ip = settings.get('public_ip')
        if not ip:
            error('нет публичного IP в настройках. Укажи --domain или повтори установку с --ip.')
        domain = f'{slug}.{ip.replace(".", "-")}.sslip.io'
    message = domain_problem(domain)
    if message:
        error(message)
    # Guard against overriding an existing site in /etc/caddy/Caddyfile.
    caddyfile = Path('/etc/caddy/Caddyfile')
    if not a.no_caddy and not os.getenv('VPSKIT_CADDY_DIR') and caddyfile.exists() and domain in caddyfile.read_text():
        error(f'домен {domain} уже есть в Caddyfile. Используй --no-caddy и настрой маршрут вручную.')
    site = CADDY_DIR / f'{slug}.caddy'
    if not a.no_caddy and site.exists():
        error(f'файл {site} уже существует. Проверь его или используй --no-caddy.')
    KEY_DIR.mkdir(parents=True, exist_ok=True)
    os.chmod(KEY_DIR, 0o700)
    key = KEY_DIR / f'{slug}.key'
    base = APPS_DIR / slug
    shared = base / 'shared'
    releases = base / 'releases'
    env = shared / '.env'
    metadata = PROJECT_DIR / f'{slug}.json'
    created = []
    created_dirs = []
    auth_line = None
    reload_attempted = False
    try:
        # Validate Caddy before generating credentials or registering the project.
        if not a.no_caddy:
            CADDY_DIR.mkdir(parents=True, exist_ok=True)
            write_secret(site, f'{domain} {{\n    reverse_proxy 127.0.0.1:{a.port}\n}}\n')
            created.append(site)
            site.chmod(0o644)
            validation = subprocess.run(['caddy', 'validate', '--config', '/etc/caddy/Caddyfile'], capture_output=True, text=True)
            if validation.returncode:
                error(f'Caddy отклонил конфигурацию: {validation.stderr.strip()}')
        created.extend([key, key.with_suffix('.key.pub')])
        run('ssh-keygen', '-q', '-t', 'ed25519', '-N', '', '-C', f'vps-kit-{slug}', '-f', str(key))
        os.chmod(key, 0o600)
        pub = key.with_suffix('.key.pub').read_text().strip()
        AUTH_KEYS.parent.mkdir(parents=True, exist_ok=True)
        auth_line = f'command="{RECEIVER} {slug}",restrict {pub}\n'
        with AUTH_KEYS.open('a') as f:
            f.write(auth_line)
        os.chmod(AUTH_KEYS.parent, 0o700)
        os.chmod(AUTH_KEYS, 0o600)
        if os.getenv('VPSKIT_ALLOW_NONROOT') != '1':
            run('chown', '-R', 'deploy:deploy', str(AUTH_KEYS.parent))
        for directory in [base, releases, shared]:
            if not directory.exists():
                directory.mkdir(parents=True)
                created_dirs.append(directory)
        if not env.exists():
            write_secret(env, '')
            created.append(env)
        os.chmod(env, 0o600)
        if os.getenv('VPSKIT_ALLOW_NONROOT') != '1':
            run('chown', '-R', 'deploy:deploy', str(base))
        project = dict(slug=slug, repo=repo, port=a.port, compose=a.compose, branch=a.branch, domain=domain, caddy=not a.no_caddy)
        write_secret(metadata, json.dumps(project, indent=2) + '\n')
        created.append(metadata)
        metadata.chmod(0o644)
        if not a.no_caddy:
            reload_attempted = True
            run('systemctl', 'reload', 'caddy')
    except (Exception, SystemExit, KeyboardInterrupt):
        # Only remove artifacts from this attempt; retain pre-existing app data.
        if auth_line and AUTH_KEYS.exists():
            lines = AUTH_KEYS.read_text().splitlines(keepends=True)
            AUTH_KEYS.write_text(''.join(line for line in lines if line != auth_line))
        for path in reversed(created):
            path.unlink(missing_ok=True)
        for directory in reversed(created_dirs):
            try:
                directory.rmdir()
            except OSError:
                pass  # Never remove pre-existing/nonempty directories recursively.
        if reload_attempted:
            subprocess.run(['systemctl', 'reload', 'caddy'], check=False)
        raise
    print(f'\nПроект создан: {slug} ({repo})')
    print(f'Адрес: https://{domain}')
    print('До первого успешного деплоя сайт может отвечать 502.')
    if a.no_caddy:
        print(f'Caddy не изменён. Настрой маршрут на 127.0.0.1:{a.port} самостоятельно.')
    print(f'В Compose укажи порт: "127.0.0.1:{a.port}:ВНУТРЕННИЙ_ПОРТ"')
    print('\nОсталось выполнить на VPS:')
    print(f'  1. sudo nano {env}  # production-переменные')
    print('  2. sudo gh auth login --web')
    print(f'  3. sudo vpsctl github configure {slug}')
    print('  4. sudo vpsctl registry login YOUR_GITHUB_LOGIN  # для приватных GHCR-образов')
    print(f'  5. vpsctl workflow {slug} --output deploy-{slug}.yml')
    print(f'Затем скопируй deploy-{slug}.yml в репозиторий приложения как .github/workflows/deploy.yml, сделай commit/push.')


def workflow_text(p):
    slug = p['slug']
    branch = p['branch']
    compose = p['compose']
    # Values are validated at project creation (never shell-sourced).
    return f'''# Generated by vps-kit. GitHub-hosted build -> GHCR -> restricted SSH deploy.
name: Deploy {slug}
on:
  push:
    branches: ['{branch}']
  workflow_dispatch:

permissions:
  contents: read
  packages: write

concurrency:
  group: deploy-{slug}
  cancel-in-progress: false

jobs:
  deploy:
    runs-on: ubuntu-latest
    timeout-minutes: 45
    steps:
      - uses: actions/checkout@v6
      - uses: docker/setup-buildx-action@v3
      - uses: docker/login-action@v3
        with:
          registry: ghcr.io
          username: ${{{{ github.actor }}}}
          password: ${{{{ secrets.GITHUB_TOKEN }}}}

      - name: Build and publish Compose services
        env:
          COMPOSE_FILE_PATH: '{compose}'
        shell: bash
        run: |
          set -euo pipefail
          # A placeholder .env avoids missing env_file for build-only CI.
          mkdir -p "$(dirname "$COMPOSE_FILE_PATH")"
          touch "$(dirname "$COMPOSE_FILE_PATH")/.env"
          touch .env
          # Optional non-secret build placeholders can go into .env.ci.
          if [[ -f .env.ci ]]; then set -a; source .env.ci; set +a; fi
          echo 'services: {{}}' > .vpskit.images.yaml
          compose_json=$(docker compose -f "$COMPOSE_FILE_PATH" config --no-interpolate --no-env-resolution --format json)
          mapfile -t build_services < <(printf '%s\\n' "$compose_json" | jq -r '.services | to_entries[] | select(.value.build != null) | .key')
          if [[ ${{#build_services[@]}} -eq 0 ]]; then
            echo 'No build: services in Compose: nothing to publish to GHCR.'
          else
            repo="${{GITHUB_REPOSITORY,,}}"
            echo 'services:' > .vpskit.images.yaml
            for svc in "${{build_services[@]}}"; do
              safe_svc="${{svc,,}}"
              printf '  %s:\\n    image: ghcr.io/%s-%s:sha-%s\\n' "$svc" "$repo" "$safe_svc" "$GITHUB_SHA" >> .vpskit.images.yaml
            done
            docker compose -f "$COMPOSE_FILE_PATH" -f .vpskit.images.yaml build "${{build_services[@]}}"
            docker compose -f "$COMPOSE_FILE_PATH" -f .vpskit.images.yaml push "${{build_services[@]}}"
          fi

      - name: Send deployment to VPS
        env:
          DEPLOY_HOST: ${{{{ secrets.DEPLOY_HOST }}}}
          DEPLOY_PORT: ${{{{ secrets.DEPLOY_PORT }}}}
          DEPLOY_SSH_KEY: ${{{{ secrets.DEPLOY_SSH_KEY }}}}
          DEPLOY_KNOWN_HOSTS: ${{{{ secrets.DEPLOY_KNOWN_HOSTS }}}}
        shell: bash
        run: |
          set -euo pipefail
          test -n "$DEPLOY_HOST" && test -n "$DEPLOY_SSH_KEY" && test -n "$DEPLOY_KNOWN_HOSTS"
          mkdir -p ~/.ssh
          chmod 700 ~/.ssh
          printf '%s\\n' "$DEPLOY_SSH_KEY" > ~/.ssh/vpskit_deploy
          printf '%s\\n' "$DEPLOY_KNOWN_HOSTS" > ~/.ssh/known_hosts
          chmod 600 ~/.ssh/vpskit_deploy ~/.ssh/known_hosts
          tar --exclude='./.git' --exclude='./.env' --exclude='*/.env' \\
              --exclude='./.env.*' --exclude='*/.env.*' --exclude='*/node_modules' \\
              --exclude='*/bin' --exclude='*/obj' -czf "$RUNNER_TEMP/deploy.tgz" .
          ssh -T -i ~/.ssh/vpskit_deploy -p "${{DEPLOY_PORT:-22}}" \\
              -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes \\
              -o ServerAliveInterval=30 -o ServerAliveCountMax=6 \\
              "deploy@$DEPLOY_HOST" "deploy $GITHUB_SHA" < "$RUNNER_TEMP/deploy.tgz"
'''


def project_rm(a):
    needs_root()
    p = read_project(a.slug)
    slug = p['slug']

    if not a.no_confirm:
        confirm = choose(f'Удалить проект {slug} ({p["repo"]})?', ['Удалить', 'Отмена'])
        if confirm == 1:
            print('Отменено.')
            return 0

    caddy = p.get('caddy', True)
    key = KEY_DIR / f'{slug}.key'
    pub = key.with_suffix('.key.pub')
    site = CADDY_DIR / f'{slug}.caddy'
    metadata = PROJECT_DIR / f'{slug}.json'
    auth_line_pattern = f'command="{RECEIVER} {slug}",restrict '
    base = APPS_DIR / slug
    env = base / 'shared' / '.env'
    caddy_reloaded = False

    # Remove authorized_keys entry
    if AUTH_KEYS.exists():
        try:
            lines = AUTH_KEYS.read_text().splitlines(keepends=True)
            filtered = [l for l in lines if auth_line_pattern not in l]
            if len(filtered) != len(lines):
                AUTH_KEYS.write_text(''.join(filtered))
            else:
                print(f'  строка с ключом {slug} в authorized_keys не найдена.')
        except OSError as e:
            print(f'  предупреждение: не удалось обновить authorized_keys: {e}', file=sys.stderr)

    # Remove SSH key pair
    for k in [key, pub]:
        if k.exists():
            k.unlink()
            print(f'  удалён ключ: {k}')

    # Remove Caddy site file
    if caddy and site.exists():
        site.unlink()
        print(f'  удалён сайт Caddy: {site}')
        caddy_reloaded = True

    # Remove metadata
    if metadata.exists():
        metadata.unlink()
        print(f'  удалён метаданные: {metadata}')

    # Remove app directory (base + all contents)
    if base.exists():
        try:
            shutil.rmtree(str(base))
            print(f'  удалён каталог приложения: {base}')
        except OSError as e:
            print(f'  предупреждение: не удалось удалить {base}: {e}', file=sys.stderr)

    # Reload Caddy if needed
    if caddy_reloaded:
        try:
            run('systemctl', 'reload', 'caddy')
            print('  Caddy перезапущен.')
        except subprocess.CalledProcessError as e:
            print(f'  предупреждение: не удалось перезагрузить Caddy: {e}', file=sys.stderr)

    print(f'\nПроект {slug} удалён.')


def project_workflow(a):
    p = read_project(a.slug)
    text = workflow_text(p)
    if getattr(a, 'output', None):
        output = Path(a.output).expanduser()
        try:
            with output.open('x') as f:
                f.write(text)
        except FileExistsError:
            error(f'{output} уже существует. Выбери другой --output; существующий файл не перезаписан.')
        print(f'Workflow сохранён: {output.resolve()}')
        print('Скопируй его в репозиторий приложения: .github/workflows/deploy.yml, затем сделай commit/push.')
    else:
        # stdout must remain pure YAML for existing redirect/automation users.
        sys.stdout.write(text)


def github_configure(a):
    needs_root()
    p = read_project(a.slug)
    key = KEY_DIR / f'{a.slug}.key'
    if not key.exists():
        error(f'временный ключ {key} не найден. Возможно, Secrets уже настроены; повторная загрузка ключа недоступна.')
    if shutil.which('gh') is None:
        error('GitHub CLI (gh) не установлен. Повтори установку vps-kit.')
    if subprocess.run(['gh', 'auth', 'status'], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode:
        error('GitHub CLI не авторизован для root. Выполни: sudo gh auth login --web')
    cfg = load_json(CONFIG)
    host = cfg.get('public_ip')
    if not host:
        error('в настройках нет public_ip. Повтори установку с --ip PUBLIC_IPV4.')
    if not HOST_KEY.exists():
        error('не найден публичный ED25519 host key сервера. Проверь установку sshd.')
    host_key = HOST_KEY.read_text().strip().split()
    if len(host_key) < 2 or host_key[0] != 'ssh-ed25519':
        error('некорректный ED25519 host key сервера.')
    port = int(cfg.get('ssh_port', 22))
    host_entry = host if port == 22 else f'[{host}]:{port}'
    known_hosts = f'{host_entry} {host_key[0]} {host_key[1]}\n'
    secrets = {
        'DEPLOY_HOST': host,
        'DEPLOY_PORT': str(port),
        'DEPLOY_KNOWN_HOSTS': known_hosts,
        'DEPLOY_SSH_KEY': key.read_text(),
    }
    for name, value in secrets.items():
        print(f'Загрузка Secret {name} в {p["repo"]} ...')
        run('gh', 'secret', 'set', name, '--repo', p['repo'], input=value)
    # Key remains only in GitHub Actions secrets and authorized_keys on the VPS.
    key.unlink()
    pub = key.with_suffix('.key.pub')
    if pub.exists(): pub.unlink()
    print('Secrets настроены. Временный приватный ключ удалён с VPS.')
    print(f'Создай workflow: vpsctl workflow {a.slug} --output deploy-{a.slug}.yml')
    print('Для приватных GHCR-образов нужен вход на VPS: sudo vpsctl registry login YOUR_GITHUB_LOGIN')


def registry_login(a):
    needs_root()
    print('Введи GitHub PAT (classic) с read:packages на запрос Docker Password.')
    print('Docker сохранит токен для пользователя deploy на VPS. Не вводи токен в аргументы команды.')
    run('runuser', '-u', 'deploy', '--', 'docker', 'login', 'ghcr.io', '-u', a.user)


def show_status(_):
    registered = projects()
    if not registered:
        print('Проектов пока нет. Добавь первый: sudo vpsctl project add')
    for p in registered:
        print(f'{p["slug"]:20} {p["repo"]:35} {p["domain"]}  -> 127.0.0.1:{p["port"]}')
    if shutil.which('docker'):
        result = subprocess.run(['docker', 'ps', '--format', 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'], capture_output=True, text=True)
        if result.returncode:
            print(result.stderr.strip(), file=sys.stderr)
            print('Не удалось получить контейнеры. Проверь Docker и повтори: sudo vpsctl status', file=sys.stderr)
            return 1
        print(result.stdout, end='')


UPDATE_URL = 'https://raw.githubusercontent.com/MorkovnySok/vps-kit/master/install.sh'
INSTALL_PREFIX = Path('/usr/local')
# Only replace known programs. Install the CLI last, after its dependencies.
UPDATE_FILES = {
    'EXTRACTOR_SCRIPT': ('libexec/vps-kit/extract-bundle.py', 0o755),
    'RECEIVER_SCRIPT': ('libexec/vps-kit/receive-deploy', 0o755),
    'VPN_SCRIPT': ('libexec/vps-kit/vpskit_vpn.py', 0o644),
    'VPSCTL_SCRIPT': ('bin/vpsctl', 0o755),
}


def download_update():
    result = subprocess.run(
        ['curl', '-q', '--fail', '--silent', '--show-error', '--proto', '=https',
         '--connect-timeout', '10', '--max-time', '60', '--max-filesize', '2097152', UPDATE_URL],
        stdout=subprocess.PIPE)
    if result.returncode:
        error('не удалось скачать обновление vps-kit с GitHub. Проверь подключение к сети.')
    return result.stdout


def update_files(bundle):
    """Read the generated heredocs as data. Never execute the downloaded installer."""
    import hashlib

    # HTTPS authenticates the source. The build checksum detects truncated or corrupt data.
    body, marker, digest = bundle.rpartition(b'# vps-kit-update-v1 ')
    if not marker:
        error('в master пока нет совместимого установщика vps-kit. Файлы не изменены.')
    if hashlib.sha256(body).hexdigest().encode() != digest.strip():
        error('контрольная сумма установщика не совпадает. Файлы не изменены.')

    files = {}
    for delimiter, (relative, mode) in UPDATE_FILES.items():
        header = f"\ncat > /usr/local/{relative} <<'{delimiter}'\n".encode()
        end = f'\n{delimiter}\n'.encode()
        if body.count(header) != 1 or body.count(end) != 1:
            error(f'неверный формат обновления для {relative}.')
        data, found, _ = body.partition(header)[2].partition(end)
        if not found or not data.strip():
            error(f'пустой или неполный файл {relative}.')
        data += b'\n'  # Match the final newline written by the installer heredoc.
        if delimiter == 'RECEIVER_SCRIPT':
            if subprocess.run(['bash', '-n'], input=data, stderr=subprocess.DEVNULL).returncode:
                error(f'синтаксическая ошибка в {relative}.')
        else:
            try:
                compile(data, relative, 'exec')
            except (SyntaxError, ValueError):
                error(f'не удалось проверить {relative}. Проверь версию Python.')
        files[INSTALL_PREFIX / relative] = (data, mode)
    return files


def replace_programs(changes):
    from contextlib import ExitStack
    from tempfile import TemporaryDirectory

    # Stage on the same filesystem as each destination. Hard links keep the original
    # files (including permissions) available for rollback until all renames succeed.
    with ExitStack() as stack:
        staged = []
        for path, (data, mode) in changes.items():
            temp = Path(stack.enter_context(TemporaryDirectory(prefix='.vpskit-', dir=path.parent)))
            new = temp / 'new'
            new.write_bytes(data)
            new.chmod(mode)
            old = temp / 'old'
            os.link(path, old)
            staged.append((path, new, old))
        replaced = []
        try:
            for path, new, old in staged:
                os.replace(new, path)
                replaced.append((path, old))
        except (OSError, KeyboardInterrupt):
            for path, old in reversed(replaced):
                os.replace(old, path)
            raise


def self_update(a):
    import fcntl
    import stat

    if not a.check:
        needs_root()
    lib = INSTALL_PREFIX / 'libexec/vps-kit'
    if not lib.is_dir():
        error('установи vps-kit через install.sh перед обновлением.')
    lock = os.open(lib, os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            error('другое обновление vps-kit уже выполняется.')
        files = update_files(download_update())
        changes = {}
        for path, (data, mode) in files.items():
            if path.is_symlink() or not path.is_file():
                error(f'проверь установку vps-kit: ожидался обычный файл {path}.')
            if path.read_bytes() != data or stat.S_IMODE(path.stat().st_mode) != mode:
                changes[path] = (data, mode)
        if not changes:
            print('Уже установлена актуальная версия vps-kit.')
            return
        print('Изменённые файлы: ' + ', '.join(path.name for path in changes))
        if a.check:
            print('Доступно обновление. Установить: sudo vpsctl update')
            return
        replace_programs(changes)
        print('vps-kit обновлён из master. Проекты и настройки сохранены.')
    finally:
        os.close(lock)


def doctor(_):
    failed = False
    for name, cmd in [('Docker', ['docker', 'info', '--format', '{{.ServerVersion}}']),
                      ('Compose', ['docker', 'compose', 'version']),
                      ('Caddy', ['systemctl', 'is-active', 'caddy'])]:
        result = subprocess.run(cmd, capture_output=True, text=True)
        failed |= result.returncode != 0
        print(f'[{"OK" if result.returncode == 0 else "ОШИБКА"}] {name}: {(result.stdout or result.stderr).strip()}')
    if shutil.which('curl'):
        result = subprocess.run(['curl', '-LsS', '--max-time', '10', '-o', '/dev/null', '-w', '%{http_code}', 'https://ghcr.io/v2/'], capture_output=True, text=True)
        reachable = result.returncode == 0 and result.stdout.strip() in ('200', '401')
        failed |= not reachable
        print(f'[{"OK" if reachable else "ОШИБКА"}] GHCR: HTTP {result.stdout.strip() or "000"} {result.stderr.strip()}')
        print('HTTP 401 от GHCR ожидаем: это проверка доступности, а не входа в реестр.')
    else:
        failed = True
        print('[ОШИБКА] curl не установлен; доступность GHCR не проверена.')
    print('Проверка не подтверждает права на GHCR-пакеты, DNS, сертификат или готовность приложения.')
    return 1 if failed else 0


def select_project():
    require_terminal()
    registered = projects()
    if not registered:
        error('проектов пока нет. Сначала выполни: sudo vpsctl project add')
    index = choose('Выбери проект', [f'{p["slug"]} — {p["repo"]}' for p in registered])
    return registered[index]['slug']


def build_parser():
    formatter = argparse.RawDescriptionHelpFormatter
    ap = argparse.ArgumentParser(
        prog='vpsctl', formatter_class=formatter,
        description='Приложения и личная VPN на VPS. Docker Compose, GitHub Actions и Headscale.',
        epilog='''Начни здесь:
  sudo vpsctl                         Главное меню: выбор стрелками и Enter
  sudo vpsctl project add             Мастер добавления проекта
  vpsctl help project add             Подробная справка по добавлению
  sudo vpsctl vpn setup               Личная VPN для телефона и ПК
  sudo vpsctl update                  Обновить vps-kit из master

После добавления проекта на VPS:
  1. sudo nano /opt/apps/myapp/shared/.env
  2. sudo gh auth login --web
  3. sudo vpsctl github configure myapp
  4. sudo vpsctl registry login YOUR_GITHUB_LOGIN   (для приватных образов)
  5. vpsctl workflow myapp --output deploy-myapp.yml
Скопируй workflow в репозиторий приложения как .github/workflows/deploy.yml.

Права root: update (кроме --check), project add/rm, github configure, registry login, vpn. Для doctor рекомендуется sudo.
Любая команда: --help или vpsctl help <команда>. Ctrl+C отменяет интерактивный ввод.
Без терминала команды не задают вопросов; укажи все обязательные параметры.''')
    sub = ap.add_subparsers(dest='command', title='Команды', metavar='КОМАНДА')
    topics = {(): ap}

    def parser(parent, name, title, description, examples, path):
        p = parent.add_parser(name, help=title, description=description, epilog=examples, formatter_class=formatter)
        topics[path] = p
        p.set_defaults(fn=lambda _: p.print_help())
        return p

    proj = parser(sub, 'project', 'Добавление проектов', 'Создай отдельное приложение на VPS.',
                  'sudo vpsctl project add   — мастер\nvpsctl project add --help — все параметры', ('project',))
    ps = proj.add_subparsers(dest='action', title='Действия', metavar='ДЕЙСТВИЕ')
    add = parser(ps, 'add', 'Добавить проект: мастер или параметры',
                 'Создаёт production .env, SSH-ключ и, по выбору, сайт Caddy. Нужен sudo.\nБез обязательных параметров в терминале запускает мастер; существующие проекты не перезаписывает.',
                 '''Примеры:
  sudo vpsctl project add
  sudo vpsctl project add myapp --interactive
  sudo vpsctl project add myapp --repo OWNER/REPO --port 8081
  sudo vpsctl project add myapp --repo OWNER/REPO --port 8081 --domain app.example.com
  sudo vpsctl project add myapp --repo OWNER/REPO --port 8081 --compose deploy/compose.yaml --no-caddy

Мастер: стрелки ↑/↓ или номер и Enter; в простом терминале — номер и Enter.
Перед созданием можно проверить ответы, изменить их или отменить добавление.
Порт в Compose: "127.0.0.1:8081:ВНУТРЕННИЙ_ПОРТ". Production env: /opt/apps/myapp/shared/.env.
Регистрация сама не запускает приложение, не меняет репозиторий и не настраивает DNS/firewall.''', ('project', 'add'))
    add.add_argument('slug', nargs='?', help='имя на VPS: 2–39 строчных латинских букв, цифр/дефисов; первая — буква')
    add.add_argument('--repo', metavar='OWNER/REPO', help='репозиторий приложения; также принимает https://github.com/OWNER/REPO')
    add.add_argument('--port', type=int, metavar='ПОРТ', help='порт на VPS (1024–65535), совпадающий с loopback-портом в Compose')
    add.add_argument('--compose', metavar='ПУТЬ', help='Compose-файл относительно корня репозитория (по умолчанию compose.yaml)')
    add.add_argument('--branch', metavar='ВЕТКА', help='ветка для push-деплоя (по умолчанию main)')
    add.add_argument('--domain', metavar='ДОМЕН', help='свой домен без https://; по умолчанию <slug>.<IP-с-дефисами>.sslip.io')
    add.add_argument('--no-caddy', action='store_true', help='не создавать сайт Caddy; маршрутизацию настроить вручную')
    add.add_argument('-i', '--interactive', action='store_true', help='открыть мастер даже при указанных параметрах; они станут начальными ответами')
    add.set_defaults(fn=project_add)
    rm = parser(ps, 'rm', 'Удалить проект', 'Удаляет все артефакты проекта: метаданные, SSH-ключ, сайт Caddy, каталог приложения. Нужен sudo.',
                 '''Примеры:
sudo vpsctl project rm myapp
sudo vpsctl project rm myapp --no-confirm

Удаляет:
  - /etc/vps-kit/projects/<slug>.json
  - /etc/caddy/vps-kit/<slug>.caddy (если был создан)
  - SSH-ключ из authorized_keys и пару в pending-keys
  - /opt/apps/<slug>/ (с env и RELEASES)
Перед удалением запрашивается подтверждение. С --no-confirm — без запроса.''', ('project', 'rm'))
    rm.add_argument('slug', help='имя проекта на VPS')
    rm.add_argument('--no-confirm', action='store_true', help='удалить без запроса подтверждения')
    rm.set_defaults(fn=project_rm)
    update = parser(sub, 'update', 'Обновить vps-kit из master',
                    'Загружает файлы утилиты из MorkovnySok/vps-kit на GitHub.\n'
                    'Сохраняет проекты, .env и настройки сервера. Не перезапускает контейнеры.',
                    'vpsctl update --check\nsudo vpsctl update', ('update',))
    update.add_argument('--check', action='store_true', help='проверить наличие изменений без установки и sudo')
    update.set_defaults(fn=self_update)
    vapid = parser(sub, 'vapid', 'Записать ключи Web Push в .env проекта',
                   'Запусти из каталога проекта. Для приложений vps-kit используется shared/.env.\n'
                   'Существующие ключи сохраняются. Без контакта в .env команда спросит его в терминале.',
                   '''cd /opt/apps/myapp
sudo vpsctl vapid
vpsctl vapid --subject admin@example.com''', ('vapid',))
    vapid.add_argument('--subject', metavar='КОНТАКТ', help='email, mailto: или HTTPS-адрес для VAPID_SUBJECT')
    vapid.set_defaults(fn=vapid_generate)
    wf = parser(sub, 'workflow', 'Сгенерировать GitHub Actions workflow',
                'Генерирует YAML для репозитория приложения. С именем проекта без --output выводит только YAML в stdout.\nБез имени в терминале предлагает выбрать проект. Сам не делает commit/push и не запускает деплой.',
                '''Примеры:
  vpsctl workflow myapp --output deploy-myapp.yml
  vpsctl workflow myapp > deploy.yml
Скопируй результат в репозиторий приложения как .github/workflows/deploy.yml.
--output не перезаписывает существующие файлы. Символ > подчиняется правилам твоего shell.''', ('workflow',))
    wf.add_argument('slug', nargs='?', help='имя зарегистрированного проекта')
    wf.add_argument('-o', '--output', metavar='ФАЙЛ', help='сохранить YAML в новый файл вместо stdout')
    wf.set_defaults(fn=project_workflow)
    github = parser(sub, 'github', 'Настройка GitHub Secrets', 'Подключение репозитория приложения к VPS.',
                    'sudo gh auth login --web\nsudo vpsctl github configure myapp', ('github',))
    gs = github.add_subparsers(dest='action', title='Действия', metavar='ДЕЙСТВИЕ')
    gc = parser(gs, 'configure', 'Загрузить четыре deployment Secrets',
                'Загружает DEPLOY_HOST, DEPLOY_PORT, DEPLOY_SSH_KEY и DEPLOY_KNOWN_HOSTS. Нужен sudo.\nПредварительно выполни sudo gh auth login --web с правами на Secrets репозитория.',
                '''sudo vpsctl github configure myapp
Без имени в терминале предлагает выбрать проект.
После успешной загрузки временный приватный ключ удаляется с VPS.
При ошибке ключ сохраняется: устрани причину и повтори команду.
После успеха можно выполнить sudo gh auth logout. Вход в GHCR настраивается отдельно.''', ('github', 'configure'))
    gc.add_argument('slug', nargs='?', help='имя зарегистрированного проекта с ещё не загруженным ключом')
    gc.set_defaults(fn=github_configure)
    registry = parser(sub, 'registry', 'Вход VPS в GHCR', 'Доступ VPS к приватным Docker-образам.',
                      'sudo vpsctl registry login YOUR_GITHUB_LOGIN', ('registry',))
    rs = registry.add_subparsers(dest='action', title='Действия', metavar='ДЕЙСТВИЕ')
    lg = parser(rs, 'login', 'Войти в ghcr.io для пользователя deploy',
                'Выполняет Docker login для системного пользователя deploy. Нужен sudo.\nТокен вводится на запрос Password, а не в аргументы команды.',
                '''sudo vpsctl registry login YOUR_GITHUB_LOGIN
Без логина в терминале спрашивает его. Обычно нужен GitHub PAT (classic) с read:packages
и доступом к пакетам приложения; для организации может потребоваться SSO.
Docker хранит токен в конфигурации пользователя deploy без встроенного менеджера секретов.
Для публичных образов анонимный pull может работать без входа.''', ('registry', 'login'))
    lg.add_argument('user', nargs='?', help='логин GitHub, которому принадлежит read:packages токен')
    lg.set_defaults(fn=registry_login)
    vpn = parser(sub, 'vpn', 'Личная VPN: Headscale + свой DERP',
                 'Своя сеть для телефона и ПК с официальными клиентами Tailscale. Нужен sudo.',
                 'sudo vpsctl vpn setup\nsudo vpsctl vpn status\nvpsctl help vpn setup', ('vpn',))
    vs = vpn.add_subparsers(dest='action', title='Действия', metavar='ДЕЙСТВИЕ')
    setup = parser(vs, 'setup', 'Настроить VPN: мастер или параметры',
                   'Запускает Headscale с собственным DERP и HTTPS через существующий Caddy.\n'
                   'Повторный запуск сохраняет конфигурацию, ключи и базу. Firewall и DNS настраиваются отдельно.',
                   '''sudo vpsctl vpn setup
sudo vpsctl vpn setup --domain vpn.example.com
sudo vpsctl vpn setup --domain vpn.example.com --public-ip PUBLIC_IPV4 --user owner --port 18080

Нужны DNS A-запись на VPS, TCP 80/443 и UDP 3478 в host/cloud firewall.
Вместо своего домена можно указать vpn.IP-С-ДЕФИСАМИ.sslip.io.
Без --domain в терминале открывается мастер. С параметрами вопросов нет.
После установки: sudo vpsctl vpn connect — инструкции для телефона и ПК.
При неуспешной проверке HTTPS возвращает код 1, сохраняя запущенный сервер и данные.''', ('vpn', 'setup'))
    setup.add_argument('--domain', help='публичный DNS-домен без https:// и пути')
    setup.add_argument('--public-ip', help='публичный IPv4 VPS; по умолчанию IP из install.sh')
    setup.add_argument('--user', help='имя владельца устройств (по умолчанию owner)')
    setup.add_argument('--port', type=int, help='локальный TCP-порт Headscale (по умолчанию 18080)')
    setup.add_argument('-i', '--interactive', action='store_true', help='открыть мастер с указанными начальными ответами')
    setup.set_defaults(fn=lambda a: vpskit_vpn.setup(a, sys.modules[__name__]))
    for name, title, examples in [
        ('status', 'Контейнер, устройства, VPN-адреса и HTTPS', 'sudo vpsctl vpn status'),
        ('key', 'Создать одноразовый ключ на 1 час', 'sudo vpsctl vpn key'),
        ('register', 'Подтвердить устройство по Auth ID', 'sudo vpsctl vpn register AUTH_ID'),
        ('connect', 'Инструкции для Windows, Android и iPhone', 'sudo vpsctl vpn connect'),
        ('logs', 'Последние 100 строк журнала Headscale', 'sudo vpsctl vpn logs'),
    ]:
        vp = parser(vs, name, title, title + '. Нужен sudo.', examples, ('vpn', name))
        if name == 'register':
            vp.add_argument('auth_id', help='Auth ID со страницы регистрации устройства')
        vp.set_defaults(fn=lambda a, name=name: getattr(vpskit_vpn, name)(a, sys.modules[__name__]))
    st = parser(sub, 'status', 'Показать проекты и запущенные контейнеры',
                'Показывает зарегистрированные приложения: репозиторий, домен и порт; затем docker ps.',
                'vpsctl status\nsudo vpsctl status   # если текущий пользователь не имеет доступа к Docker', ('status',))
    st.set_defaults(fn=show_status)
    doc = parser(sub, 'doctor', 'Проверить Docker, Compose, Caddy и доступность GHCR',
                 'Проверяет инфраструктуру VPS. Рекомендуется sudo; код выхода 1 означает проблему проверки.',
                 '''sudo vpsctl doctor
HTTP 401 от GHCR ожидаем и означает доступность реестра.
Проверка не подтверждает права на конкретный пакет, DNS, TLS или готовность HTTP-приложения.''', ('doctor',))
    doc.set_defaults(fn=doctor)
    hp = parser(sub, 'help', 'Подробная справка по любой команде', 'Справка без выполнения команд.',
                'vpsctl help\nvpsctl help project add\nvpsctl help github configure', ('help',))
    hp.add_argument('topic', nargs='*', metavar='КОМАНДА', help='например project add или registry login')

    def help_topic(a):
        topic = tuple(a.topic)
        if topic not in topics:
            hp.error('неизвестная команда. Посмотри список: vpsctl help')
        topics[topic].print_help()

    hp.set_defaults(fn=help_topic)
    return ap


def main_menu(ap):
    require_terminal()
    print('vps-kit — приложения на твоём VPS')
    while True:
        action = choose('Что сделать?', ['Добавить проект', 'Настроить GitHub Secrets', 'Сохранить workflow',
                                         'Войти в GHCR', 'Показать состояние', 'Проверить VPS', 'Справка', 'Удалить проект',
                                         'Настроить личную VPN (Headscale)', 'Выход'])
        if action == 9:
            return 0
        try:
            if action == 0:
                a = argparse.Namespace(slug=None, repo=None, port=None, compose=None, branch=None, domain=None, no_caddy=False)
                if project_wizard(a):
                    project_add(a)
                else:
                    print('Добавление отменено. Ничего не создано.')
            elif action == 1:
                needs_root()
                slug = select_project()
                if choose(f'Загрузить deployment Secrets в {read_project(slug)["repo"]}?', ['Загрузить Secrets', 'Отмена']) == 0:
                    github_configure(argparse.Namespace(slug=slug))
            elif action == 2:
                slug = select_project()
                output = ask('Куда сохранить workflow?', f'deploy-{slug}.yml')
                project_workflow(argparse.Namespace(slug=slug, output=output))
            elif action == 3:
                needs_root()
                registry_login(argparse.Namespace(user=ask('Логин GitHub')))
            elif action == 4:
                show_status(None)
            elif action == 5:
                doctor(None)
            elif action == 6:
                ap.print_help()
            elif action == 7:
                slug = select_project()
                project_rm(argparse.Namespace(slug=slug, no_confirm=False))
            elif action == 8:
                vpskit_vpn.setup(argparse.Namespace(domain=None, public_ip=None, user=None, port=None, interactive=True),
                                 sys.modules[__name__])
        except SystemExit as e:
            print(e, file=sys.stderr)
        except (WizardCancelled, EOFError, KeyboardInterrupt):
            print('\nОтменено.')
        except (OSError, subprocess.CalledProcessError) as e:
            print(f'Ошибка выполнения: {e}', file=sys.stderr)
        input('\nEnter — вернуться в меню...')


def main():
    ap = build_parser()
    args = ap.parse_args()
    try:
        if not args.command:
            if is_interactive():
                return main_menu(ap)
            ap.print_help()
            return 0
        if args.command == 'project' and args.action == 'add':
            missing = not args.slug or not args.repo or args.port is None
            if args.interactive or (missing and is_interactive()):
                if not project_wizard(args):
                    print('Добавление отменено. Ничего не создано.')
                    return 0
            elif missing:
                ap.error('нужны имя проекта, --repo и --port. Для мастера в терминале: sudo vpsctl project add')
            args.compose = args.compose or 'compose.yaml'
            args.branch = args.branch or 'main'
        elif args.command == 'project' and args.action == 'rm':
            if args.slug is None:
                if not is_interactive():
                    ap.error('укажи имя проекта. Список: vpsctl status')
                args.slug = select_project()
        elif args.command == 'workflow' or (args.command == 'github' and args.action == 'configure'):
            if args.slug is None:
                if not is_interactive():
                    ap.error('укажи имя проекта. Список: vpsctl status')
                args.slug = select_project()
        elif args.command == 'registry' and args.action == 'login' and args.user is None:
            if not is_interactive():
                ap.error('укажи логин GitHub: sudo vpsctl registry login YOUR_GITHUB_LOGIN')
            args.user = ask('Логин GitHub')
        return args.fn(args) or 0
    except WizardCancelled:
        print('\nОтменено.', file=sys.stderr)
        return 0
    except (EOFError, KeyboardInterrupt):
        print('\nВвод отменён.', file=sys.stderr)
        return 130
    except (OSError, subprocess.CalledProcessError) as e:
        error(f'не удалось выполнить команду: {e}')


if __name__ == '__main__':
    sys.exit(main())

VPSCTL_SCRIPT
cat > /usr/local/libexec/vps-kit/receive-deploy <<'RECEIVER_SCRIPT'
#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

slug="${1:?missing project slug}"
[[ "$slug" =~ ^[a-z][a-z0-9-]{1,38}$ ]] || exit 1
# Force-command SSH key: the caller may only submit `deploy <40-char commit SHA>`.
if [[ "${SSH_ORIGINAL_COMMAND:-}" =~ ^deploy\ ([0-9a-f]{40})$ ]]; then
  sha="${BASH_REMATCH[1]}"
else
  echo 'Only deploy <commit SHA> is allowed for this SSH key' >&2
  exit 1
fi

config="/etc/vps-kit/projects/${slug}.json"
[[ -r "$config" ]] || { echo "Project is not registered: $slug" >&2; exit 1; }
compose_rel="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["compose"])' "$config")"
base="/opt/apps/${slug}"
mkdir -p "$base/releases"
exec 9>"$base/.deploy.lock"
flock -w 300 9 || { echo 'Deploy lock timeout' >&2; exit 1; }

stage="$(mktemp -d "$base/releases/.incoming-XXXXXXXX")"
trap 'if [[ -n "$stage" && -d "$stage" ]]; then rm -rf -- "$stage"; fi' EXIT
python3 /usr/local/libexec/vps-kit/extract-bundle.py "$stage"
[[ -f "$stage/$compose_rel" ]] || { echo "Missing $compose_rel in deployment bundle" >&2; exit 1; }
[[ -f "$stage/.vpskit.images.yaml" ]] || { echo 'Missing .vpskit.images.yaml' >&2; exit 1; }

# Keep the production .env private and stable across deployments.
mkdir -p "$(dirname "$stage/$compose_rel")"
ln -s "$base/shared/.env" "$stage/.env"
if [[ "$(dirname "$compose_rel")" != '.' ]]; then
  ln -s "$base/shared/.env" "$stage/$(dirname "$compose_rel")/.env"
fi

# A stable project name preserves Docker-managed named volumes and network names.
compose=(docker compose -p "$slug" -f "$stage/$compose_rel" -f "$stage/.vpskit.images.yaml")
"${compose[@]}" config --quiet
# Fail closed: Caddy is the only intended public entry point for Compose apps.
"${compose[@]}" config --format json | python3 -c '
import json,sys
config=json.load(sys.stdin)
for service,definition in config.get("services",{}).items():
    if definition.get("network_mode") == "host":
        sys.exit(f"Refusing host networking on {service}; use a bridge network and loopback ports")
    for port in definition.get("ports",[]):
        host=port.get("host_ip") or "0.0.0.0"
        if host not in ("127.0.0.1", "::1"):
            sys.exit(f"Refusing publicly published port on {service}: host={host}; use 127.0.0.1:PORT:PORT")
'
"${compose[@]}" pull

previous=''
[[ ! -L "$base/current" ]] || previous="$(readlink -f "$base/current")"
release="$base/releases/$sha"
if [[ -e "$release" ]]; then
  # Same SHA redeployed, keep prior release content rather than writing over it.
  release="$base/releases/$sha-$(date +%s)"
fi
mv -- "$stage" "$release"
stage=''
compose=(docker compose -p "$slug" -f "$release/$compose_rel" -f "$release/.vpskit.images.yaml")
if ! "${compose[@]}" up -d --no-build --pull never --remove-orphans --wait --wait-timeout 180; then
  echo 'Deployment failed; attempting rollback to previous release...' >&2
  if [[ -n "$previous" && -d "$previous" ]]; then
    docker compose -p "$slug" -f "$previous/$compose_rel" -f "$previous/.vpskit.images.yaml" up -d --no-build --pull never --remove-orphans --wait --wait-timeout 180 || true
  fi
  exit 1
fi
ln -sfn "$release" "$base/.current-new"
mv -Tf "$base/.current-new" "$base/current"
printf 'DEPLOYED project=%s sha=%s release=%s\n' "$slug" "$sha" "$release"

RECEIVER_SCRIPT
cat > /usr/local/libexec/vps-kit/extract-bundle.py <<'EXTRACTOR_SCRIPT'
#!/usr/bin/env python3
"""Safe streaming extraction of a CI bundle; compatible with Python >= 3.10."""
from pathlib import Path, PurePosixPath
import shutil
import sys
import tarfile

if len(sys.argv) != 2:
    raise SystemExit('usage: extract-bundle.py DESTINATION')
root = Path(sys.argv[1]).resolve()
root.mkdir(parents=True, exist_ok=True)
MAX_FILES = 25000
MAX_TOTAL = 2 * 1024 * 1024 * 1024
count = total = 0
directory_modes = {}


def make_directories(path):
    # The receiver uses umask 077. Record implicit parents too, so bind-mounted
    # directories remain traversable by container users after extraction.
    for parent in [*reversed(path.parents), path]:
        if parent != root and parent.is_relative_to(root) and not parent.exists():
            parent.mkdir()
            directory_modes[parent] = 0o755

with tarfile.open(fileobj=sys.stdin.buffer, mode='r|gz') as archive:
    for item in archive:
        name = PurePosixPath(item.name)
        parts = name.parts
        if (name.is_absolute() or '..' in parts or
                any(part in ('.git', '.ssh') or part == '.env' or part.startswith('.env.') for part in parts)):
            raise SystemExit(f'unsafe archive path: {item.name!r}')
        if not (item.isfile() or item.isdir()):
            raise SystemExit(f'unsupported archive entry (symlinks and devices rejected): {item.name!r}')
        count += 1
        total += item.size
        if count > MAX_FILES or total > MAX_TOTAL:
            raise SystemExit('bundle exceeds safety limit')
        dest = root.joinpath(*parts).resolve()
        if not dest.is_relative_to(root):
            raise SystemExit(f'archive path escapes extraction root: {item.name!r}')
        if item.isdir():
            make_directories(dest)
            if dest != root:
                directory_modes[dest] = item.mode & 0o777
        else:
            make_directories(dest.parent)
            source = archive.extractfile(item)
            if source is None:
                raise SystemExit(f'could not extract {item.name!r}')
            with source, dest.open('xb') as output:
                shutil.copyfileobj(source, output, length=1024*1024)
            dest.chmod(item.mode & 0o777)  # executable bits are useful for Docker builds
for directory in sorted(directory_modes, key=lambda p: len(p.parts), reverse=True):
    directory.chmod(directory_modes[directory])
print(f'extracted {count} entries, {total} bytes', file=sys.stderr)

EXTRACTOR_SCRIPT
cat > /usr/local/libexec/vps-kit/vpskit_vpn.py <<'VPN_SCRIPT'
"""Personal Headscale deployment, using vps-kit's existing Docker and Caddy."""
import ipaddress
import json
import os
from pathlib import Path
import re
import shutil
import socket
import subprocess
import tempfile

VERSION = '0.29.7'
PROJECT = 'vps-kit-headscale'
VPN_DIR = Path(os.getenv('VPSKIT_VPN_DIR', '/opt/vps-kit/headscale'))
CADDYFILE = Path(os.getenv('VPSKIT_CADDYFILE', '/etc/caddy/Caddyfile'))
SITE_NAME = 'vps-kit-headscale.caddy'


def fail(message):
    raise SystemExit(f'Ошибка: {message}')


def settings():
    path = VPN_DIR / 'settings.json'
    if not path.exists():
        return None
    try:
        s = json.loads(path.read_text())
        if (not isinstance(s, dict) or not all(isinstance(s.get(key), str)
                for key in ('domain', 'public_ip', 'user', 'version'))
                or type(s.get('port')) is not int):
            raise ValueError('missing settings')
        return s
    except (ValueError, TypeError):
        fail(f'не удалось прочитать {path}. Восстанови настройки из резервной копии.')


def domain_problem(value):
    if len(value) > 253 or '.' not in value or any(
            not re.fullmatch(r'[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?', part)
            for part in value.lower().split('.')):
        return 'Нужен полный DNS-домен без https://, порта и пути.'
    try:
        ipaddress.ip_address(value)
    except ValueError:
        return None
    return 'Укажи DNS-домен, а не IP: клиентам нужен HTTPS-сертификат.'


def ip_problem(value):
    try:
        ip = ipaddress.ip_address(value)
        if ip.version == 4 and ip.is_global:
            return None
    except ValueError:
        pass
    return 'Нужен публичный IPv4 VPS.'


def user_problem(value):
    if not re.fullmatch(r'[a-z][a-z0-9-]{0,31}', value):
        return 'Имя пользователя: 1–32 строчных латинских букв, цифр или дефисов; первая — буква.'


def port_problem(value):
    if not str(value).isascii() or not str(value).isdigit() or not 1024 <= int(value) <= 65535:
        return 'Порт должен быть числом от 1024 до 65535.'


def config_text(s):
    # JSON is also valid YAML and avoids an additional runtime dependency.
    return json.dumps({
        'server_url': f'https://{s["domain"]}',
        'listen_addr': '0.0.0.0:8080',
        'metrics_listen_addr': '127.0.0.1:9090',
        'grpc_listen_addr': '127.0.0.1:50443',
        'noise': {'private_key_path': '/var/lib/headscale/noise_private.key'},
        'prefixes': {'v4': '100.64.0.0/10', 'v6': 'fd7a:115c:a1e0::/48'},
        'derp': {
            'server': {
                'enabled': True, 'region_id': 999, 'region_code': 'vps',
                'region_name': 'My VPS', 'verify_clients': True,
                'stun_listen_addr': '0.0.0.0:3478',
                'private_key_path': '/var/lib/headscale/derp_server_private.key',
                'automatically_add_embedded_derp_region': True,
                'ipv4': s['public_ip'],
            },
            'urls': [], 'paths': [], 'auto_update_enabled': False,
        },
        'disable_check_updates': True,
        'database': {'type': 'sqlite', 'sqlite': {
            'path': '/var/lib/headscale/db.sqlite', 'write_ahead_log': True,
        }},
        'dns': {'magic_dns': True, 'base_domain': 'tailnet.internal',
                'override_local_dns': False, 'nameservers': {'global': [], 'split': {}}},
        'unix_socket': '/var/run/headscale/headscale.sock',
        'unix_socket_permission': '0770',
        'logtail': {'enabled': False},
    }, indent=2) + '\n'


def compose_text(s):
    return json.dumps({'services': {'headscale': {
        'image': f'ghcr.io/juanfont/headscale:{VERSION}',
        'command': ['serve'], 'restart': 'unless-stopped', 'read_only': True,
        'tmpfs': ['/var/run/headscale'],
        'volumes': ['./config:/etc/headscale:ro', './data:/var/lib/headscale'],
        'ports': [f'127.0.0.1:{s["port"]}:8080', '3478:3478/udp'],
        'healthcheck': {'test': ['CMD', 'headscale', 'health'], 'interval': '3s',
                        'timeout': '3s', 'retries': 10, 'start_period': '5s'},
        'logging': {'driver': 'json-file', 'options': {'max-size': '10m', 'max-file': '3'}},
    }}}, indent=2) + '\n'


def site_text(s):
    return (f'http://{s["domain"]} {{\n'
            '    handle /generate_204 {\n        respond 204\n    }\n'
            '    handle {\n        redir https://{host}{uri}\n    }\n}\n'
            f'{s["domain"]} {{\n    reverse_proxy 127.0.0.1:{s["port"]}\n}}\n')


def command(*args, capture=False, check=True):
    result = subprocess.run(args, text=True, capture_output=capture, check=False)
    if check and result.returncode:
        if capture:
            fail((result.stderr or result.stdout).strip() or f'команда {args[0]} завершилась с ошибкой')
        raise subprocess.CalledProcessError(result.returncode, args)
    return result


def compose(*args, **kwargs):
    return command('docker', 'compose', '--project-name', PROJECT,
                   '--file', str(VPN_DIR / 'compose.yaml'), *args, **kwargs)


def headscale(*args, **kwargs):
    return compose('exec', '-T', 'headscale', 'headscale', *args, **kwargs)


def ensure_user(s):
    users = json.loads(headscale('users', 'list', '--output', 'json', capture=True).stdout)
    for user in users or []:
        if user['name'] == s['user']:
            return user['id']
    user = json.loads(headscale('users', 'create', s['user'], '--output', 'json', capture=True).stdout)
    return user['id']


def check_ports(port):
    for kind, address, label in [(socket.SOCK_STREAM, ('127.0.0.1', port), f'TCP {port}'),
                                 (socket.SOCK_DGRAM, ('0.0.0.0', 3478), 'UDP 3478')]:
        with socket.socket(socket.AF_INET, kind) as listener:
            try:
                listener.bind(address)
            except OSError:
                fail(f'{label} уже занят. Освободи порт перед установкой VPN.')


def check_site(s, caddy_dir):
    if not CADDYFILE.is_file() or f'import {caddy_dir}/*.caddy' not in CADDYFILE.read_text():
        fail('Caddyfile не импортирует сайты vps-kit. Сначала повтори установку install.sh.')
    site = caddy_dir / SITE_NAME
    expected = site_text(s)
    if site.exists() and site.read_text() != expected:
        fail(f'{site} уже существует с другой конфигурацией; файл не перезаписан.')
    domain = re.compile(r'(?<![a-zA-Z0-9.-])' + re.escape(s['domain']) + r'(?![a-zA-Z0-9.-])')
    for path in [CADDYFILE, *caddy_dir.glob('*.caddy')]:
        if path != site and domain.search(path.read_text()):
            fail(f'домен {s["domain"]} уже встречается в {path}. Выбери отдельный поддомен.')
    return site


def validate(s, cli):
    for validator, value in [(domain_problem, s['domain']), (ip_problem, s['public_ip']),
                              (user_problem, s['user']), (port_problem, s['port'])]:
        message = validator(value)
        if message:
            fail(message)
    if s['domain'] == 'tailnet.internal':
        fail('tailnet.internal зарезервирован для имён устройств. Выбери публичный домен.')
    for p in cli.projects():
        if p['slug'] == PROJECT or p.get('domain') == s['domain'] or p.get('port') == s['port']:
            fail(f'имя Compose-проекта, домен или порт уже используется проектом {p["slug"]}.')


def wizard(a, cli, previous):
    cli.require_terminal()
    server = cli.load_json(cli.CONFIG)
    print('\nНастройка личной VPN: Headscale + свой DERP + HTTPS через Caddy.')
    print('Enter принимает значение в скобках. До подтверждения файлы не создаются.')
    defaults = previous or {}
    while True:
        a.public_ip = cli.ask('Публичный IPv4 VPS', a.public_ip or defaults.get('public_ip') or server.get('public_ip'), ip_problem)
        a.domain = cli.ask('Домен VPN (DNS A-запись на VPS)', a.domain or defaults.get('domain') or
                           f'vpn.{a.public_ip.replace(".", "-")}.sslip.io', domain_problem).lower()
        a.user = cli.ask('Имя владельца VPN', a.user or defaults.get('user') or 'owner', user_problem)
        a.port = int(cli.ask('Локальный порт Headscale', a.port or defaults.get('port') or 18080, port_problem))
        print(f'\nАдрес: https://{a.domain}; IPv4: {a.public_ip}; пользователь: {a.user}')
        print(f'Headscale: 127.0.0.1:{a.port}; свой DERP/STUN: TCP 443 и UDP 3478.')
        print('Открой TCP 80/443 и UDP 3478 в firewall VPS/провайдера; DNS должен указывать на VPS.')
        choice = cli.choose('Применить настройки?', ['Настроить VPN', 'Изменить ответы', 'Отмена'])
        if choice == 0:
            return True
        if choice == 2:
            return False


def setup(a, cli):
    cli.needs_root()
    previous = settings()
    if a.interactive or (not a.domain and cli.is_interactive() and not previous):
        if not wizard(a, cli, previous):
            print('Настройка VPN отменена. Ничего не создано.')
            return
    if previous:
        for key in ('domain', 'public_ip', 'port', 'user'):
            given = getattr(a, key)
            if key == 'domain' and given:
                given = given.lower()
            if given is not None and given != previous[key]:
                fail(f'VPN уже настроена с {key}={previous[key]}. Настройки и база не перезаписаны.')
        s = previous
        for name in ('compose.yaml', 'config/config.yaml', 'data'):
            if not (VPN_DIR / name).exists():
                fail(f'отсутствует {VPN_DIR / name}. Восстанови файл из резервной копии.')
    else:
        server = cli.load_json(cli.CONFIG)
        s = {'domain': (a.domain or '').lower(), 'public_ip': a.public_ip or server.get('public_ip') or '',
             'port': a.port if a.port is not None else 18080, 'user': a.user if a.user is not None else 'owner', 'version': VERSION}
        if not s['domain']:
            fail('укажи --domain vpn.example.com или запусти sudo vpsctl vpn setup в терминале.')
    validate(s, cli)
    for tool in ('docker', 'caddy', 'systemctl', 'curl'):
        if not shutil.which(tool):
            fail(f'не найден {tool}. Сначала установи vps-kit через install.sh.')
    command('docker', 'info', capture=True)
    command('docker', 'compose', 'version', capture=True)
    site = check_site(s, cli.CADDY_DIR)
    if not previous:
        if VPN_DIR.exists():
            fail(f'{VPN_DIR} уже существует без settings.json; проверь каталог вручную.')
        containers = command('docker', 'ps', '-aq', '--filter', f'label=com.docker.compose.project={PROJECT}', capture=True)
        if containers.stdout.strip():
            fail(f'Compose-проект {PROJECT} уже существует без метаданных vps-kit.')
        check_ports(s['port'])
        VPN_DIR.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(prefix='.headscale-', dir=VPN_DIR.parent) as tmp:
            stage = Path(tmp) / 'headscale'
            stage.mkdir(mode=0o700)
            (stage / 'config').mkdir(mode=0o755)
            (stage / 'data').mkdir(mode=0o700)
            for name, data in [('settings.json', json.dumps(s, indent=2) + '\n'),
                                ('compose.yaml', compose_text(s)), ('config/config.yaml', config_text(s))]:
                path = stage / name
                path.write_text(data)
                path.chmod(0o600)
            stage.rename(VPN_DIR)
    created_site = False
    reload_attempted = False
    try:
        if not site.exists():
            cli.CADDY_DIR.mkdir(parents=True, exist_ok=True)
            cli.write_secret(site, site_text(s))
            created_site = True
            site.chmod(0o644)
        command('caddy', 'validate', '--config', str(CADDYFILE), capture=True)
        print('Проверка и запуск Headscale…', flush=True)
        compose('pull')
        compose('run', '--rm', '--no-deps', 'headscale', 'configtest')
        compose('up', '-d', '--wait', '--wait-timeout', '45')
        ensure_user(s)
        reload_attempted = True
        command('systemctl', 'reload', 'caddy')
    except (Exception, SystemExit, KeyboardInterrupt):
        if created_site:
            site.unlink(missing_ok=True)
            if reload_attempted:
                command('systemctl', 'reload', 'caddy', check=False)
        print(f'Конфигурация и данные сохранены в {VPN_DIR}. Устрани ошибку и повтори: sudo vpsctl vpn setup', flush=True)
        raise
    print('\nHeadscale запущен. Проверяю публичный HTTPS…', flush=True)
    result = command('curl', '--fail', '--silent', '--show-error', '--max-time', '15',
                     f'https://{s["domain"]}/health', capture=True, check=False)
    instructions(s)
    if result.returncode:
        print(f'HTTPS пока не подтверждён: {result.stderr.strip()}')
        print('Проверь DNS, выпуск сертификата и firewall. Повтори: sudo vpsctl vpn status')
        return 1
    print('Публичный HTTPS /health: OK. Связь телефон ↔ ПК проверяется после регистрации устройств.')


def instructions(s):
    print(f'\nСервер VPN: https://{s["domain"]}')
    print('На VPS нужны TCP 80/443 и UDP 3478 в host/cloud firewall; DNS A-запись должна указывать на VPS.')
    print('Установи Tailscale на ПК и телефон (Android/iOS).')
    print(f'На Windows/Linux: tailscale login --login-server https://{s["domain"]}')
    print('На Windows включи Preferences → Run unattended для доступа до входа пользователя.')
    print('Android: Settings → Accounts → ⋮ → Use an alternate server.')
    print('iPhone: Log in… → меню → Use custom coordination server.')
    print('В приложении укажи адрес сервера выше. После входа откроется страница регистрации.')
    print('Скопируй Auth ID с этой страницы и подтверди каждое устройство на VPS:')
    print('  sudo vpsctl vpn register AUTH_ID')
    print('Или создай отдельный одноразовый ключ на 1 час для каждого устройства:')
    print('  sudo vpsctl vpn key')
    print('Список устройств и их VPN-адреса: sudo vpsctl vpn status')
    print('Проверка с ПК: tailscale status; tailscale ping ИМЯ_ИЛИ_VPN_IP')
    print('Для экрана ПК настрой RDP/другой сервер удалённого рабочего стола и клиент на телефоне.')
    print('Подключайся к VPN-IP ПК; разреши нужный сервис в firewall ПК для VPN-сети.')
    print('ПК должен быть включён и не спать. VPN не включает удалённый рабочий стол автоматически.')


def installed(cli):
    cli.needs_root()
    s = settings()
    if not s:
        fail('VPN ещё не настроена. Запусти: sudo vpsctl vpn setup')
    return s


def register(a, cli):
    s = installed(cli)
    if not re.fullmatch(r'[A-Za-z0-9_-]{1,256}', a.auth_id):
        fail('некорректный Auth ID; скопируй его со страницы регистрации.')
    headscale('auth', 'register', '--user', s['user'], '--auth-id', a.auth_id)


def key(_, cli):
    s = installed(cli)
    uid = ensure_user(s)
    print('Одноразовый ключ, действителен 1 час. Используй для одного устройства:', flush=True)
    headscale('preauthkeys', 'create', '--user', str(uid), '--expiration', '1h')


def status(_, cli):
    s = installed(cli)
    failed = False
    for args in [('ps',), ('exec', '-T', 'headscale', 'headscale', 'nodes', 'list')]:
        failed |= compose(*args, check=False).returncode != 0
    result = command('curl', '--fail', '--silent', '--show-error', '--max-time', '15',
                     f'https://{s["domain"]}/health', capture=True, check=False)
    print(f'HTTPS /health: {"OK" if result.returncode == 0 else result.stderr.strip()}')
    print('STUN UDP 3478, прямое соединение и DERP проверяй на устройствах через tailscale netcheck/ping.')
    return int(failed or result.returncode != 0)


def logs(_, cli):
    installed(cli)
    compose('logs', '--tail', '100', 'headscale')


def connect(_, cli):
    instructions(installed(cli))

VPN_SCRIPT

chmod 755 /usr/local/bin/vpsctl /usr/local/libexec/vps-kit/receive-deploy /usr/local/libexec/vps-kit/extract-bundle.py
chmod 644 /usr/local/libexec/vps-kit/vpskit_vpn.py
log 'Done. No existing application containers, Docker volumes, .env files or GitHub runners were changed.'
log 'Next: sudo vpsctl — главное меню; sudo vpsctl project add — мастер добавления проекта'
log 'Help: vpsctl --help; vpsctl help project add'
log 'Updates: vpsctl update --check; sudo vpsctl update'
log 'Personal VPN: sudo vpsctl vpn setup — Headscale + HTTPS + own DERP for phone/PC'
log 'Then: sudo gh auth login --web && sudo vpsctl github configure app'
log 'Firewall: TCP 80/443 and your SSH port; personal VPN additionally needs UDP 3478. Configure host/cloud rules yourself.'
log 'Warning: deploy user has Docker access (effectively root-level). Protect GitHub deployment secrets.'
# vps-kit-update-v1 0494703b03b0f6394365fa913daee541094489336f39d757b74caa93fa0e3359
