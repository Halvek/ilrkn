# ilrkn

Переносимый установщик для **srvbot** — Telegram-бота, который отдаёт состояние
сервера и проверяет, не заблокирован ли узел Роскомнадзором.

Один самодостаточный `install.sh` (Python-код, systemd-юниты и конфиги встроены
внутрь). Поддерживается Ubuntu 20.04 / 22.04 / 24.04, systemd, root.

## Быстрый старт

```bash
git clone https://github.com/Halvek/ilrkn.git
cd ilrkn
sudo ./install.sh --bot --token=123456:AA... --chat=123456789
```

Токен берётся у [@BotFather](https://t.me/BotFather). `chat_id` можно узнать,
написав боту `/id`. Если `ALLOWED_CHAT_IDS` пуст, бот открыт всем — задайте
список в `/etc/srvbot/bot.env`.

Проверить без запуска:

```bash
sudo ./install.sh --dry-run --bot --token=... --chat=...
```

## Мастер настройки

На терминале без флагов запускается интерактивный мастер:

```bash
sudo ./install.sh
```

Он спрашивает сценарий (только бот / edge через Cloudflare Tunnel / прямой
TLS / свой набор модулей / обновление / удаление), домен, email, токены и
chat_id, затем показывает сводку с **замаскированными** секретами и только
после подтверждения начинает установку.

- секреты вводятся скрыто (`read -s`);
- в логах и сводке видны только маски (`1234…abcd`);
- токены не передаются через аргументы процессов и не пишутся в лог;
- `Ctrl+C` отменяет без изменений.

Принудительно: `sudo ./install.sh --wizard`. В неинтерактивном режиме (без
TTY) используйте флаги — иначе скрипт завершится с подсказкой.

## Команды бота

| Команда | Что показывает |
|---|---|
| `/menu` | кнопочное меню — не нужно помнить команды |
| `/status` | load, RAM/swap, диск, uptime, статус служб |
| `/cpu` | модель CPU, load, топ-3 процесса |
| `/mem` | память, swap, топ-3 по памяти |
| `/disk` | занятость разделов |
| `/net` | IP, интерфейс, rx/tx |
| `/services` | статус `xray`, `cloudflared`, `nginx`, `sshd` |
| `/uptime` | аптайм и время загрузки |
| `/all` | всё сразу |
| `/rkn` | проверка блокировки РКН |
| `/id` | ваш chat_id |
| `/help` | справка |

`/start` и `/menu` показывают кнопочное меню: статус, CPU, память, диск, сеть,
службы, аптайм, «всё» и РКН. Под каждым экраном есть «🔄 Обновить» и
«⬅️ Меню». Команды также зарегистрированы в нативном меню Telegram (кнопка «/»).

## Проверка РКН

Блокировка применяется на стороне российских провайдеров, поэтому с самого
сервера её не увидеть. Используются два независимых сигнала:

1. **Реестр** — зеркало [antifilter.download](https://antifilter.download/)
   (`domains.lst`, `ip.lst`, `allyouneed.lst`), обновляется раз в сутки.
2. **Живая проба из РФ** — [check-host.net](https://check-host.net/) запрашивает
   `https://<домен>/health` и TCP `:443` с четырёх узлов (Москва/СПб). Одиночный
   сбой узла не считается блокировкой — вердикт выносится по большинству.

Вердикт:

| Вердикт | Значение |
|---|---|
| ✅ нет признаков | нет в реестре, проба проходит |
| ❌ в реестре | домен/IP найден в списках |
| ❌ проба не проходит | все узлы из РФ не отвечают |
| ⚠️ неоднозначно | проходят не все проверки (не единичный сбой — см. ниже) |
| ⚠️ не удалось | check-host недоступен, ложных алертов нет |

Авто-проверка идёт каждые 6 часов (`srvbot-rkn.timer`) и присылает сообщение
**только при смене вердикта**. История пишется в
`/var/lib/srvbot/rkn.jsonl`, результат кешируется на 60 секунд.

Ограничения: зеркало отстаёт от официального реестра до суток, а ответ из
датацентра не гарантирует поведение у всех мобильных операторов (ТСПУ, SNI,
QUIC, throttling).

## Edge-стек

```bash
sudo ./install.sh --all \
  --domain=edge.example.com \
  --tunnel-token=<cloudflared-token> \
  --token=123456:AA... --chat=123456789 \
  --rkn-ip=203.0.113.10
```

`--all` = bot + xray + cloudflared + nginx + ufw + fail2ban. TLS не включается:
при туннеле TLS терминируется на edge Cloudflare.

Что поднимается:

- **xray** — VLESS + xhttp на `127.0.0.1:8080`, path генерируется;
- **cloudflared** — туннель; ingress настраивается в дашборде (для токена) или
  в `/etc/cloudflared/config.yml` (для `--tunnel-id` + `--credentials`);
- **nginx** — decoy-сайт на `127.0.0.1:8081`, `/health`, ACME webroot;
- **ufw** — deny incoming, SSH разрешается **до** включения;
- **fail2ban** — jail для sshd.

Прямой TLS без туннеля:

```bash
sudo ./install.sh --nginx --tls --domain=example.com --email=me@example.com \
  --xray --token=... --chat=...
```

nginx на 443 терминирует TLS и проксирует xhttp-path в xray, остальное — в decoy.

### Флаги

| Флаг | Действие |
|---|---|
| `--bot` | Telegram-бот |
| `--xray` | Xray VLESS+xhttp inbound |
| `--tunnel` | cloudflared tunnel |
| `--nginx` | decoy, `/health`, ACME |
| `--tls` | сертификат Let's Encrypt (нужен `--domain`) |
| `--ufw` | файрвол |
| `--fail2ban` | jail для sshd |
| `--mtg` | MTProto-прокси (опционально, экспериментально) |
| `--all` | bot + xray + tunnel + nginx + ufw + fail2ban |
| `--update` | обновить файлы бота и перезапустить |
| `--wizard`, `-w` | мастер настройки (по умолчанию без флагов) |
| `--uninstall` | удалить файлы приложения (пакеты остаются) |
| `--dry-run` | показать действия, ничего не менять |
| `--force` | перезаписать существующий `bot.env` |
| `--yes` | без подтверждений |

Параметры: `--token`, `--chat`, `--domain`, `--email`, `--ssh-port`, `--uuid`,
`--path`, `--tunnel-token`, `--tunnel-id`, `--credentials`, `--rkn-domain`,
`--rkn-ip`, `--services`, `--decoy-port`, `--xray-port`, `--mtg-port`.
Любой параметр можно задать переменной окружения.

## Обновление

```bash
sudo ./install.sh --bot --update
```

Обновляет `bot.py`, `rkn.py` и systemd-юниты, сохраняя `bot.env`, затем
перезапускает сервис.

## Файлы

| Путь | Назначение |
|---|---|
| `/opt/srvbot/bot.py`, `rkn.py` | код |
| `/etc/srvbot/bot.env` | конфиг (0640, `root:srvbot`) |
| `/etc/systemd/system/srvbot*.{service,timer}` | юниты |
| `/var/cache/srvbot/` | списки реестра и кеш |
| `/var/lib/srvbot/` | состояние и `rkn.jsonl` |
| `/var/log/ilrkn-deploy-*.log` | лог установки |
| `/root/backup-*` | бэкапы заменённых файлов |

## Безопасность

- Токен хранится только в `/etc/srvbot/bot.env` с правами `0640`.
- Бот работает под отдельным пользователем `srvbot` с
  `NoNewPrivileges`, `ProtectSystem=strict`, `ProtectHome`.
- Разрешённые `chat_id` — белый список; остальным бот отвечает отказом.
- Внешние команды вызываются без shell, только фиксированные аргументы.
- `ufw` сначала разрешает SSH-порт, потом включается.
- В репозитории есть `.gitignore` для `bot.env`, `credentials*.json` и ключей,
  чтобы секреты не попали в коммит.

## Диагностика

```bash
systemctl status srvbot
journalctl -u srvbot -f
systemctl list-timers 'srvbot*'
sudo -u srvbot /usr/bin/python3 /opt/srvbot/bot.py --selftest
sudo -u srvbot /usr/bin/python3 /opt/srvbot/rkn.py --check
```
