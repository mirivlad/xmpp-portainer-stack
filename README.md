# XMPP Portainer Stack

[![Угостить разработчика кофе / Buy me a coffee](https://img.shields.io/badge/Support-Buy%20me%20a%20coffee-7055a5?style=flat-square&logo=buymeacoffee&logoColor=white)](https://mirv.top/support/)

Готовый самостоятельный XMPP-сервер на **Prosody 13 + PostgreSQL + Caddy + coturn**. Устанавливается как Docker Compose или Git stack в Portainer. Основной вариант не требует отдельно установленного Nginx, Certbot, ручного копирования сертификатов или файлов на Docker-хост.

- XMPP для клиентов и серверов (5222/5269);
- регистрация через красивую русскоязычную HTML-форму с CAPTCHA;
- история MAM, группы MUC, OMEMO в совместимых клиентах, WebSocket и BOSH;
- HTTP-загрузка файлов, TURN для звонков;
- веб-администрирование /admin за HTTP Basic Auth;
- **В автономном режиме Caddy автоматически получает и продлевает сертификаты**, а Prosody импортирует их и подхватывает обновления;
- PostgreSQL и TURN получают случайные секреты из persistent Docker volume.

## 1. Что подготовить

Нужен Linux-сервер с Docker Engine и Docker Compose v2 (либо Portainer с Docker endpoint), публичный домен и доступный извне IP.

Для примера используем основной XMPP-домен `xmpp.example.org`. Создайте DNS-записи:

| Запись | Тип | Значение |
|---|---|---|
| `xmpp.example.org` | A | публичный IPv4 сервера |
| `share.xmpp.example.org` | A | тот же IPv4 |
| `conference.xmpp.example.org` | A | тот же IPv4 |
| `turn.xmpp.example.org` | A | тот же IPv4 |

Если есть публичный IPv6, добавьте AAAA **только когда он действительно доступен на сервере**. При использовании NAT перенаправьте порты с роутера.

Открыть на сервере/роутере: **TCP 80, 443, 5222, 5269, 3478**, **UDP 443, 3478, 49160–49200**. TCP/UDP 443 используются Caddy; UDP 3478 и relay-диапазон используются TURN. В первую очередь проверьте TCP 80/443 — без них автоматическая выдача сертификатов может не состояться.

**Важно:** стандартный стек занимает 80/443. Если там уже работает Nginx, Caddy или другой сервис, используйте другой сервер либо режим [за существующим Nginx](#6-если-nginx-уже-есть).

## 2. Docker Compose — установка за несколько команд

```bash
git clone --branch stable https://github.com/mirivlad/xmpp-portainer-stack.git
cd xmpp-portainer-stack
cp .env.example .env
${EDITOR:-nano} .env
docker compose up -d
docker compose ps
```

В `.env` достаточно указать три значения:

```dotenv
XMPP_DOMAIN=xmpp.example.org
ACME_EMAIL=admin@example.org
XMPP_ADMIN_PASSWORD=ПРИДУМАЙТЕ_НАДЁЖНЫЙ_ПАРОЛЬ
```

`XMPP_ADMIN_USER` и `ADMIN_HTTP_USER` по умолчанию равны `admin`. Пароль нужен и для входа администратора XMPP, и для предварительной HTTP Basic Auth на `/admin`. Секреты PostgreSQL и TURN создаются автоматически, сохраняются в отдельном Docker volume и **не пересоздаются при обычном перезапуске**.

При первом старте `bootstrap` копирует HTML-шаблоны, лендинг и Caddyfile из готового версионированного образа в Docker volumes. Его версия совпадает с версией Compose, а сам контейнер работает без сети. Затем Caddy запросит сертификаты Let's Encrypt; Prosody дождётся их появления и запустится. Первый запуск требует доступа к реестрам образов, репозиторию модулей Prosody, DNS и ACME. Вручную выбирать SHA или тег ресурсов не нужно.

### Проверка

```bash
docker compose ps
docker compose logs --tail=100 bootstrap caddy prosody
curl -IL https://xmpp.example.org/register/
curl -L https://xmpp.example.org/register/ | grep 'name="username"'
```

Проверьте, что форма открывается, и создайте тестовый аккаунт. Статус `healthy` у Prosody включает HTTP-проверку регистрации, а не только открытый порт 5222.

Адреса:
- главная: `https://xmpp.example.org/`;
- регистрация: `https://xmpp.example.org/register/`;
- администрирование: `https://xmpp.example.org/admin/`;
- HTTP upload: `https://share.xmpp.example.org/`;
- WebSocket: `wss://xmpp.example.org/xmpp-websocket`;
- BOSH: `https://xmpp.example.org/http-bind`.

В клиенте используйте JID `user@xmpp.example.org`; обычно клиент сам находит порт 5222. При необходимости настройте SRV-записи для делегирования XMPP, если JID-домен отличается от сетевого имени.

## 3. Portainer Community Edition — установка из GitHub

В Portainer откройте **Stacks → Add stack → Repository** и укажите:

- Repository URL: `https://github.com/mirivlad/xmpp-portainer-stack`
- Repository reference: `refs/heads/stable` (рекомендовано)
- Compose path: `docker-compose.yml`

Добавьте Environment variables: `XMPP_DOMAIN`, `ACME_EMAIL`, `XMPP_ADMIN_PASSWORD` (и необязательные дополнительные параметры). Нажмите **Deploy the stack**.

**Не нужно** настраивать относительные bind mounts, самостоятельно копировать HTML или указывать ASSETS_REF. Ветка stable содержит только опубликованные релизы. Compose ссылается на точную версию готового bootstrap-образа, который переносит ресурсы в **именованные Docker volumes**. Развёртывание не зависит от расположения временного Git checkout в Portainer.

### Обновление в один клик

Откройте существующий Git stack → **Pull and redeploy**. При необходимости включите Re-pull image, чтобы обновить также официальные базовые образы в пределах указанных тегов. Новая версия Compose сама определит правильный bootstrap-образ; Caddy, Prosody и coturn применят релизную конфигурацию при пересоздании. Возможен краткий перерыв соединений. База данных, сертификаты и секреты остаются в томах.

Для Docker Compose:

```bash
git pull --ff-only
docker compose pull
docker compose up -d
docker compose ps
```

Не используйте `down -v` для обновления. Перед обновлением сохраните дамп БД и резервную копию постоянных томов. Проверяйте заметки релиза: переход между основными версиями PostgreSQL может потребовать отдельной миграции.

### Выбор версии и откат

Стабильный канал — `refs/heads/stable`. Для установки строго определённого выпуска выберите `refs/tags/v1.0.0` (или другой опубликованный тег). Для отката верните Compose и соответствующий образ предыдущего релиза, сохранив имя проекта, переменные и тома. Откат приложения не является откатом схемы БД: при несовместимых изменениях следуйте заметкам релиза.

### Переход с прежнего Web Editor или ASSETS_REF

Если стек был создан в Web Editor, обычный Re-pull не обновляет Compose. Для первого перехода используйте файл `docker-compose.yml` из GitHub Releases (не main), сохранив имя текущего стека и все существующие переменные. Удалите устаревшую переменную `ASSETS_REF`; она больше не используется. Не удаляйте существующие контейнеры или тома ради подключения Git.

Для дальнейших обновлений в один клик предпочтительна установка из Git-репозитория. Если ваша версия Portainer не поддерживает привязку существующего Web Editor stack к Git, переход требует отдельной спланированной миграции с сохранением томов и имени проекта; не создавайте параллельный стек с той же базой данных.

### Выпуск релизов (для сопровождающих)

Выполните `python3 scripts/bump-version.py X.Y.Z`, проверьте тесты, слейте изменения в main и создайте тег vX.Y.Z. Workflow проверяет точное соответствие версии, прогоняет интеграционные тесты, публикует образ для amd64/arm64 в GHCR и только после проверки публичного доступа публикует GitHub Release и продвигает stable. Если первый пакет GHCR приватный, сделайте его публичным в настройках пакета и перезапустите workflow. Ветка main предназначена для разработки; не используйте её как канал стабильных обновлений.

## 4. Сертификаты — без ручного Certbot

Caddy сам проводит ACME-проверку для трёх HTTPS-имён (основной домен, `share.` и `conference.`), сохраняет ключи в volume `caddy_data` и продлевает сертификаты. Prosody **не использует самоподписанные сертификаты для публичного сервиса**: при старте ожидает действующие сертификаты Caddy, проверяет доменное имя и срок действия, затем копирует ключи в свой том. Проверка обновлений — раз в 30 минут с командой `prosodyctl reload`.

**Не удаляйте `caddy_data`, `xmpp_certs` и `runtime_secrets`** — эти тома входят в восстановление после сбоя. Для доменов с некорректным DNS Caddy не сможет получить сертификат; причина будет видна в `docker compose logs caddy`.

## 5. Звонки / TURN за NAT

coturn по умолчанию использует host networking на Linux. На сервере с собственным публичным IPv4 дополнительных IP-параметров не требуется. За NAT иногда необходимо указать:

```dotenv
TURN_EXTERNAL_IP=203.0.113.10
TURN_RELAY_IP=192.168.1.20
```

Первый — внешний адрес, второй — реальный локальный адрес сервера, а также необходимо пробросить UDP relay-диапазон 49160–49200. Для работы аудио/видеозвонков проверьте TURN извне, а не только локальный healthcheck. Компоненты браузерного HTTP/TURN не заменяют поддержку звонков со стороны XMPP-клиента.

## 6. Если Nginx уже есть

Используйте тот же `docker-compose.yml`, но включите режим внешнего reverse proxy. В этом режиме Caddy обслуживает HTML, favicon, регистрацию, администрирование и все HTTP-маршруты внутри стека, не запрашивая сертификаты ACME. Внешний Nginx завершает HTTPS.

Пример переменных для установки на одном хосте:

```dotenv
BEHIND_REVERSE_PROXY=true
CADDY_HTTP_BIND=127.0.0.1:18092
CADDY_HTTPS_BIND=127.0.0.1:18443
EXTERNAL_CERTS_SOURCE=/etc/letsencrypt
EXTERNAL_CERT_LINEAGE=live/xmpp.example.org
# Пример: замените точным адресом шлюза сети Docker, с которого приходит Nginx.
TRUSTED_PROXY_CIDRS=172.26.0.1/32
```

Второй порт зарезервирован для общей конфигурации Compose, но Caddy в proxy-режиме не слушает HTTPS. Не публикуйте backend в Интернет. Укажите точный адрес доверенного прокси, не всю локальную сеть. Адрес шлюза можно узнать из `docker inspect` контейнера Caddy после его запуска. Nginx должен заменять клиентские заголовки X-Forwarded-For и X-Forwarded-Proto, а не доверять значениям, присланным извне.

Сохраняйте существующие HTTPS virtual hosts и настройки Certbot. В соответствующих блоках Nginx для основного домена и share/conference направьте HTTP-запросы на Caddy. Например (внутри существующего HTTPS server):

```nginx
location / {
    proxy_pass http://127.0.0.1:18092;
    proxy_http_version 1.1;
    proxy_set_header Host $host;
    proxy_set_header X-Forwarded-For $remote_addr;
    proxy_set_header X-Forwarded-Proto https;
    proxy_set_header Upgrade $http_upgrade;
    proxy_set_header Connection $connection_upgrade;
    proxy_request_buffering off;
    proxy_buffering off;
    proxy_read_timeout 3600s;
    client_max_body_size 110M;
}
```

Переменную `$connection_upgrade` определите в контексте `http` через `map $http_upgrade $connection_upgrade { default upgrade; '' close; }`, если такой map ещё нет. Сохраните прежние ограничения доступа, аутентификацию и ACME location. Нативный XMPP (5222/5269) и TURN остаются на своих портах и не проходят через HTTP-прокси.

Prosody читает `fullchain.pem` и `privkey.pem` из указанного источника в read-only mount. Сертификат должен покрывать основной XMPP-домен, share и conference. Для Certbot монтируйте каталог, содержащий и `live`, и `archive`, иначе симлинки не разрешатся. При продлении Prosody проверяет имена, срок действия и соответствие ключа, копирует обновлённые файлы и выполняет reload. Для proxy-режима ACME_EMAIL не обязателен. TURN TLS настраивается отдельно; для существующего TURN без TLS укажите `TURN_DISABLE_TLS=true`.

### Миграция старого host-nginx стека

Не создавайте новый проект поверх существующих данных. Перед обновлением сделайте проверенный дамп PostgreSQL, резервную копию данных Prosody, конфигураций, секретов и прежнего Compose. Запишите точные имена volumes и проверьте, что при новом Compose имена `xmpp_db`, `xmpp_data` и `xmpp_certs` совпадают с текущими. Сохраните имя проекта Portainer; не включайте удаление томов. Если требуется сохранить существующую Docker-сеть и адрес её шлюза, укажите XMPP_NETWORK_NAME и XMPP_NETWORK_EXTERNAL=true.

- Укажите прежние `POSTGRES_PASSWORD` и `TURN_SECRET`: bootstrap импортирует их только при отсутствии файлов секретов и откажется перезаписывать несовпадающие существующие значения.
- Сохраните XMPP_DOMAIN, XMPP_ADMIN_USER и XMPP_ADMIN_PASSWORD, параметры TURN и версию образов. Для прежних имён контейнеров используйте DB_CONTAINER_NAME, PROSODY_CONTAINER_NAME и TURN_CONTAINER_NAME. Существующий том coturn подключается через TURN_DATA_VOLUME и TURN_DATA_VOLUME_EXTERNAL=true.
- Если HTTP Basic Auth отличался от XMPP-пароля, сохраните его имя и bcrypt-хеш через ADMIN_HTTP_USER и ADMIN_BASIC_HASH_OVERRIDE. Для несовместимых хешей (например APR1) можно оставить Basic Auth на внешнем Nginx: укажите `ADMIN_AUTH_MODE=external` и случайный `ADMIN_PROXY_TOKEN` (64 строчных шестнадцатеричных символа, `openssl rand -hex 32`). В существующем защищённом location /admin/ добавьте `proxy_set_header X-XMPP-Admin-Token <тот же токен>;` после настройки auth_basic. Nginx должен заменять этот заголовок, а не передавать клиентское значение. Caddy разрешает /admin/* только при совпадении токена и адреса непосредственного доверенного прокси. Храните токен как секрет, публикуйте Caddy только на loopback, оставьте Basic Auth на Nginx. Режим external запрещён в автономном режиме. Без токена или с неверным токеном Caddy возвращает 403. Не отключайте прежнюю защиту до проверки новой.
- Проверьте конфигурацию Compose и работу Caddy на свободном loopback-порту до переключения Nginx. После обновления проверьте PostgreSQL, XMPP TLS, регистрацию, авторизацию, WebSocket/BOSH, загрузку файлов и TURN. Проверьте Nginx через `nginx -t` перед reload.
- При отказе верните предыдущий Compose и настройки Nginx, подключив те же тома и секреты. Не восстанавливайте старый дамп поверх новых сообщений без отдельного решения.

Прежний комплект `deploy/host-nginx` и скрипты оставлены только для совместимости и отката. Он не получает новую веб-панель и содержит устаревший admin_web2; для новых установок и обновлений используйте основной Compose.

## 7. Обслуживание и ограничения

- `docker compose up -d` — запуск / обновление сервисов;
- `docker compose logs -f caddy prosody` — диагностика ACME и регистрации;
- `docker compose exec prosody prosodyctl check config` — проверка Prosody;
- обязательно делайте резервные копии **Docker volumes**: `xmpp_db`, `xmpp_data`, `xmpp_certs`, `caddy_data`, `runtime_secrets` (а также шаблоны, если они изменялись вручную);
- HTML в `web/` и `register-templates/` версионируется в репозитории;
- базовые параметры регистрации и частоты создания учётных записей находятся в Compose.

Стек рассчитан на один Linux Docker host. Для Docker Swarm, Kubernetes и уже существующей БД требуется отдельная конфигурация. Реальную выдачу публичного сертификата можно проверить только на домене с рабочими DNS и внешним доступом к портам ACME.

## Лицензия

См. `LICENSE`.

## Поддержать разработчика / Support development

Если проект оказался полезен, вы можете добровольно поддержать его развитие. / If this project is useful to you, you can voluntarily support its development.

[Страница поддержки / Support page](https://mirv.top/support/)

### XMPP Control — панель управления

Начиная с 1.1.0, по адресу `/admin/` работает собственная адаптивная панель без jQuery, Bootstrap и старого модуля `admin_web2`. Caddy отдаёт версионированные локальные ресурсы; Strophe.js 6.0.0 подключается по XMPP WebSocket. После HTTP Basic Auth войдите под локальным JID оператора (например, `admin@xmpp.example.org`). Пароль не записывается в localStorage/sessionStorage, одна попытка входа за раз, тайм-аут 20 секунд.

Доступны обзор, аккаунты (создание, пароль, отключение, включение, завершение сессий, удаление), клиентские и федеративные соединения, конференции (просмотр и удаление), загруженные модули и диагностические команды Prosody. Аккаунты администраторов/операторов защищены от изменения через панель. Удаление аккаунта удаляет его данные; удаление комнаты необратимо. Конфигурация и загрузка/выгрузка модулей пока управляются через Compose/Prosody CLI, а не через веб-интерфейс.

Модуль `stack_admin` использует IQ с namespace `urn:xmpp-stack:admin:1` и штатную модель ролей Prosody 13; все операции требуют защищённую локальную клиентскую сессию с правом оператора. HTTP Basic Auth и проверка доверенного прокси сохранены. BOSH (`/http-bind` и `/http-bind/`) и WebSocket для обычных XMPP-клиентов остаются доступными. Старый модуль больше не включён, имеющиеся файлы на томах не удаляются. Не нужно переустанавливать базу или очищать тома.

В CI проверяются оба режима запуска, а также настоящий браузерный вход, операции над тестовыми аккаунтами и отказ обычным пользователям в Chromium и Firefox. Node.js и Playwright используются только для сборки/тестирования; в рабочем стеке новых сервисов нет.


### Единый визуальный стиль и исходный код

Лендинг и XMPP Control используют общие локальные ресурсы `web/theme.css` и `web/theme.js` (логотип, цветовая схема, типографика, элементы управления). Тёмная тема выбрана по умолчанию, светлая включается кнопкой; сохраняется только предпочтение оформления. Панель показывает снимок реальных данных Prosody, обновляемый вручную; схема на лендинге иллюстративная. В обоих футерах есть версия стека и прямая ссылка на открытый репозиторий GitHub. Шрифты и ресурсы не загружаются с внешних CDN.

### Почта и личный кабинет (1.3.0)

`ALLOW_EMAIL_NOTIFY=0` — без почты, `1` — исходящий Postfix с DKIM, `2` — внешний SMTP. Настройки, тестовое письмо, DNS-инструкция и политики — во вкладке «Почта» XMPP Control. Личный кабинет — `/account/`. См. [руководство](docs/email.md).
