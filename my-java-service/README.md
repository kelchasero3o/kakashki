# my-java-service

Учебный веб-сервис: регистрация, вход и личный кабинет.

- **Nginx** — единая точка входа, проксирует запросы в Java.
- **Java 21** — HTTP-сервер из JDK (`com.sun.net.httpserver`), без Spring и других фреймворков.
- **PostgreSQL 16** — логины и хеши паролей.
- **REST API** `/api/v1/*` на Gson — JSON рядом с HTML-страницами.
- Пароли хранятся как **PBKDF2-HMAC-SHA256** (210 000 итераций, случайная соль), в открытом виде — никогда.

## Запуск

```sh
docker compose up -d --build
```

Открыть: <http://localhost:8080>

Проверить статус:

```sh
docker compose ps
curl http://localhost:8080/health
```

## Полезные команды

```sh
docker compose logs -f app          # логи Java-сервера
docker compose exec db psql -U appuser -d appdb -c "SELECT id, username, created_at FROM users;"
docker compose down                 # остановить (данные в томе pgdata сохраняются)
docker compose down -v              # остановить и УДАЛИТЬ базу данных
```

## Структура

```text
my-java-service/
├── docker-compose.yml   # db + app + nginx, healthcheck, лимит логов
├── nginx.conf           # проксирование на app:8000
├── Dockerfile           # сборка: JDK 21 + JDBC-драйвер + Gson -> JRE 21
├── Server.java          # весь бэкенд: HTML-страницы и REST API
├── .env                 # пароль БД и порт (в .gitignore)
└── .dockerignore
```

## Как устроено

1. Браузер → `nginx:80` (наружу проброшен как `8080`).
2. Nginx → `app:8000` по внутренней сети Docker (DNS-имя `app`).
3. Java → `db:5432` через JDBC (DNS-имя `db`).
4. `db` наружу не проброшен: доступен только контейнерам.

Маршруты HTML: `/` → редирект, `/register`, `/login`, `/profile`, `/logout` (POST), `/health`.

Маршруты REST API: `GET /api/v1/health`, `POST /api/v1/users`, `POST /api/v1/sessions`, `GET /api/v1/me`, `DELETE /api/v1/sessions/current` (нужен заголовок `X-CSRF-Token`, который возвращает вход).

## Ограничения первой версии

- Сессии хранятся **в памяти** Java-процесса: после `docker compose restart app` все пользователи разлогинятся, хотя записи в БД останутся.
- Нет CSRF-токена в HTML-формах: защита только за счёт `SameSite=Lax` на cookie сессии (в API токен обязателен).
- Нет rate limiting — пароль можно перебирать без ограничений.
- Соединение с БД открывается на каждый запрос (без пула). Для нагрузки нужен HikariCP.
- Нет HTTPS: для продакшена нужен сертификат (Let's Encrypt) и `Secure` в cookie.
