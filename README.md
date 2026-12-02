<div align="center">

# Docker Migrate

**Миграция Docker-контейнеров «как есть» на другой сервер — с шифрованием и без автозапуска HTTP.**

Образы, тома, bind-монтирования, порты, переменные окружения, сети, Compose и RW-слой контейнера
упаковываются в зашифрованный пакет. Раздача по сети и восстановление — отдельные пункты меню.

[![CI](https://github.com/Demanoed/docker_migrate/actions/workflows/ci.yml/badge.svg)](https://github.com/Demanoed/docker_migrate/actions/workflows/ci.yml)
![Bash 4.0+](https://img.shields.io/badge/bash-4.0%2B-4EAA25?logo=gnubash&logoColor=white)
![Platform](https://img.shields.io/badge/platform-Linux-FCC624?logo=linux&logoColor=black)

[Быстрый старт](#быстрый-старт) · [Меню](#меню) · [Безопасность](#безопасность) · [Сборка](#сборка)

</div>

---

## Быстрый старт

На исходном и новом сервере:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/Demanoed/docker_migrate/master/docker_migrate_perfect.sh)
```

Страница запуска: включите GitHub Pages из каталога `docs/`.

| Шаг | Где | Действие |
|:---:|---|---|
| 1 | Исходный сервер | `1) Создать резервную копию контейнеров` |
| 2 | Исходный сервер | Запомните путь к `.enc` и `.meta` (ключи) |
| 3 | Исходный сервер | При необходимости `2) Запустить сервер раздачи` → скопируйте ссылку |
| 4 | Новый сервер | `4) Восстановление через сеть` и вставьте ссылку **целиком** |
| 5 | Исходный сервер | `3) Остановить сервер раздачи` |
| — | Офлайн | `5) Восстановление из архива (офлайн)` — путь к `.enc` или `.meta` |

> [!WARNING]
> В ссылке (`#secret=…`) и в файле `.meta` лежат ключи расшифровки. Не публикуйте их.
> Права на `.meta` / `serve.state`: `0600`, каталог состояния: `0700`.

## Меню

1. **Создать резервную копию** — только пакет, HTTP не стартует  
2. **Запустить сервер раздачи** — отдельно  
3. **Остановить сервер раздачи** — отдельно  
4. **Восстановление через сеть**  
5. **Восстановление из архива (офлайн)**  
6. **Диагностика**

CLI:

```bash
bash docker_migrate_perfect.sh --backup [--no-stop] [--include=name1,name2]
bash docker_migrate_perfect.sh --serve [путь_к_.enc|.meta]
bash docker_migrate_perfect.sh --serve-stop
bash docker_migrate_perfect.sh --restore=URL
bash docker_migrate_perfect.sh --restore-offline=PATH
bash docker_migrate_perfect.sh --diagnose
```

## Безопасность

Подробности: [docs/SECURITY.md](docs/SECURITY.md).

- AES-256-CTR + HMAC-SHA256  
- После упаковки plaintext удаляется; на диске остаются `.enc` / `.plan` / `.meta`  
- HTTP: python3 или busybox с секретным путём; **netcat-fallback отключён**  
- Allowlist файлов + проверка `realpath` против path escape  
- Остановка раздачи только по `--serve-stop` с проверкой PID  

## Сборка

Исходники в `src/`, релизный однофайловый скрипт:

```bash
./build.sh
./build.sh --check   # CI: соответствие docker_migrate_perfect.sh и src/
```

Тесты:

```bash
bash tests/run.sh
python tools/check_no_cjk.py   # в проекте не должно остаться иероглифов
```

## Переменные окружения

| Переменная | Назначение |
|---|---|
| `PORT` | Порт раздачи (по умолчанию 8080) |
| `ADVERTISE_HOST` | Хост/IP в ссылке |
| `RESTORE_BASE` | Каталог восстановления |
| `DOCKER_MIGRATE_STATE_DIR` | Состояние (`last_package`, `serve.state`), по умолчанию `~/.docker_migrate` |
| `RESTORE_AUTO_RESOLVE=1` | Авторешения префлайта |
| `DOCKER_MIGRATE_KEEP_LOG=1` | Сохранять журнал при успехе |

Форк: [Demanoed/docker_migrate](https://github.com/Demanoed/docker_migrate).  
Основан на upstream [lx969788249/docker_migrate](https://github.com/lx969788249/docker_migrate).
