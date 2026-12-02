# Чеклист миграции на реальных VPS

CI на одном Ubuntu runner с одним Docker имитирует «два сервера» и не покрывает реальную сеть,
фаервол, разные дистрибутивы и версии Docker. Перед релизом пройдите этот чеклист на двух **тестовых VPS, которые можно переустановить**.

> Не выполняйте проверку на продакшене. Исходный сервер (A) и новый (B) лучше на разных дистрибутивах,
> например A = Debian 12, B = Rocky 9 или Ubuntu 24.04; по возможности выберите для B машину только с IPv6.

## 1. Подготовка контейнеров на A

```bash
docker network create --subnet 172.28.0.0/24 testnet
docker volume create testvol
mkdir -p /srv/test/cfg /srv/test/data && echo cfg >/srv/test/cfg/app.conf && echo data >/srv/test/data/a.txt
ln -s /srv/test/data /srv/test-link

# Типовые параметры: ro-монтирование, /etc/localtime, порты, лимиты, своя сеть и статический IP
docker run -d --name web --restart unless-stopped -p 8081:80 \
  -v /etc/localtime:/etc/localtime:ro -v /srv/test/cfg:/etc/nginx/conf.d:ro \
  --memory 128m --cpus 0.5 --network testnet --ip 172.28.0.10 nginx:alpine

# БД: том + healthcheck
docker run -d --name db -e MYSQL_ROOT_PASSWORD=test -v testvol:/var/lib/mysql \
  --health-cmd 'mysqladmin ping -ptest' --health-interval 5s mysql:8

# Общий сетевой namespace (sidecar) + bind по симлинку
docker run -d --name side --network container:web -v /srv/test-link:/data alpine sleep 1d

# Изменения внутри контейнера без монтирования (снимок RW-слоя)
docker exec web sh -c 'echo inside >/usr/share/nginx/html/inside.txt'

# Небольшой многоконтейнерный Compose-проект
mkdir -p /srv/compose-demo && cd /srv/compose-demo && cat >compose.yml <<'EOF'
services:
  app:
    image: nginx:alpine
    ports: ["8082:80"]
    volumes: ["./html:/usr/share/nginx/html:ro", "/etc/localtime:/etc/localtime:ro"]
  cache:
    image: redis:7-alpine
    volumes: ["redisdata:/data"]
volumes:
  redisdata:
EOF
mkdir -p html && echo compose >html/index.html && docker compose up -d
docker exec db mysql -ptest -e 'create database migrated; create table migrated.t(v int); insert into migrated.t values (42);'
docker pause side 2>/dev/null || true   # пауза должна сохраниться после миграции
```

Сохраните состояние до миграции для сравнения:

```bash
for c in web db side; do docker inspect "$c" >/root/before-$c.json; done
```

## 2. Резервное копирование (на A)

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/Demanoed/docker_migrate/master/docker_migrate_perfect.sh)
```

Выберите `1`, Enter — все контейнеры, остановка `Y`, скопируйте ссылку. Проверьте вывод:

- [ ] `/etc/localtime` — `[SKIP] системный путь хоста…`
- [ ] `/srv/test-link` — bind указывает на симлинк, копируется реальный каталог
- [ ] `web` — `[SNAPSHOT]… есть изменения RW-слоя`, остальные — «использовать исходный образ»
- [ ] Под ссылкой указан порт для открытия в фаерволе
- [ ] Во время бэкапа бизнес-контейнеры в `docker ps` останавливаются и снова запускаются после появления ссылки

## 3. Восстановление (на B)

Откройте порт скачивания на A в фаерволе и security group на B, та же команда, пункт `2`, вставьте ссылку.

- [ ] Итог `✅ восстановление успешно`, число контейнеров верно (1 на паузе)
- [ ] `curl localhost:8081/inside.txt` → `inside` (изменения RW-слоя перенесены)
- [ ] `curl localhost:8082` → `compose`
- [ ] `docker exec db mysql -ptest -e 'select * from migrated.t'` → 42
- [ ] `docker inspect -f '{{.HostConfig.NetworkMode}}' side` указывает на новый ID `web`
- [ ] `ls -l /srv/test-link` — симлинк на `/srv/test/data`
- [ ] `/etc/localtime` на B не подменён часовым поясом A: `ls -l /etc/localtime`
- [ ] `docker inspect web`: порты, память, CPU, IP как в `/root/before-web.json` на A
- [ ] `nginx:alpine`, `mysql:8` под прежними именами образов, можно `docker pull` (кроме `web` со снимком)

## 4. Возврат на A

- [ ] После Enter: `задача на исходном сервере завершена безопасно`, `docker ps` как до миграции
- [ ] В рабочей директории нет остатков `bundle/`

## 5. Сценарии сбоя (опционально)

- На B занять порт 8081 (`python3 -m http.server 8081`) до восстановления: конфликт порта и **безопасный откат**, службы на B не затронуты.
- Ctrl+C в середине восстановления: сообщение о безопасном откате.
- Неверная ссылка (один символ в `secret=`): отказ до распаковки.

При проблемах приложите к issue финальные сводки «Результат миграции Docker», `docker version` и дистрибутив с обеих сторон.