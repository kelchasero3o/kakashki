import com.google.gson.Gson;
import com.google.gson.JsonElement;
import com.google.gson.JsonObject;
import com.google.gson.JsonParseException;
import com.google.gson.JsonParser;
import com.sun.net.httpserver.HttpExchange;
import com.sun.net.httpserver.HttpServer;

import javax.crypto.SecretKeyFactory;
import javax.crypto.spec.PBEKeySpec;
import java.io.IOException;
import java.io.OutputStream;
import java.net.InetSocketAddress;
import java.net.URLDecoder;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.SecureRandom;
import java.sql.Connection;
import java.sql.DriverManager;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Statement;
import java.time.Duration;
import java.time.Instant;
import java.time.OffsetDateTime;
import java.time.ZoneId;
import java.time.format.DateTimeFormatter;
import java.util.Base64;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Optional;
import java.util.UUID;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.Executors;

/**
 * Учебный веб-сервис: регистрация, вход и личный кабинет.
 *
 * Без фреймворков: HTTP-сервер из JDK (com.sun.net.httpserver), доступ к PostgreSQL
 * через обычный JDBC, пароли — PBKDF2-HMAC-SHA256 со случайной солью.
 * Наружу смотрит Nginx и проксирует запросы на порт 8000.
 */
public class Server {

    static final int PORT = 8000;
    static final String SESSION_COOKIE = "SID";
    static final Duration SESSION_TTL = Duration.ofHours(12);

    static final String DB_URL = env("DB_URL", "jdbc:postgresql://localhost:5432/appdb");
    static final String DB_USER = env("DB_USER", "appuser");
    static final String DB_PASSWORD = env("DB_PASSWORD", "secretpassword");

    static final int PBKDF2_ITERATIONS = 210_000;
    static final int SALT_BYTES = 16;
    static final int KEY_BITS = 256;

    static final SecureRandom RANDOM = new SecureRandom();
    static final Map<String, Session> SESSIONS = new ConcurrentHashMap<>();
    static final DateTimeFormatter DATE_FORMAT =
            DateTimeFormatter.ofPattern("dd.MM.yyyy HH:mm").withZone(ZoneId.systemDefault());

    record Session(String username, String csrf, Instant expiresAt) {}
    record CreatedSession(String id, String csrf) {}
    record UserRow(long id, String username, String passwordHash, Instant createdAt) {}

    static final Gson GSON = new Gson();

    /** Ошибка API, которую нужно отдать клиенту как JSON с конкретным статусом. */
    static final class ApiException extends RuntimeException {
        final int status;
        final String code;

        ApiException(int status, String code, String message) {
            super(message);
            this.status = status;
            this.code = code;
        }
    }

    public static void main(String[] args) throws Exception {
        waitForDatabase();
        initSchema();

        HttpServer server = HttpServer.create(new InetSocketAddress(PORT), 0);
        server.createContext("/", Server::handleRoot);
        server.createContext("/health", Server::handleHealth);
        server.createContext("/api", Server::handleApi);
        server.createContext("/register", Server::handleRegister);
        server.createContext("/login", Server::handleLogin);
        server.createContext("/profile", Server::handleProfile);
        server.createContext("/logout", Server::handleLogout);
        server.setExecutor(Executors.newFixedThreadPool(8));
        server.start();

        System.out.printf("Сервер запущен на порту %d%n", PORT);
    }

    // ------------------------------------------------------------------
    // База данных
    // ------------------------------------------------------------------

    static Connection db() throws SQLException {
        return DriverManager.getConnection(DB_URL, DB_USER, DB_PASSWORD);
    }

    static void waitForDatabase() throws InterruptedException {
        SQLException last = null;
        for (int attempt = 1; attempt <= 30; attempt++) {
            try (Connection ignored = db()) {
                System.out.println("Подключение к PostgreSQL установлено.");
                return;
            } catch (SQLException e) {
                last = e;
                System.out.printf("База данных недоступна (попытка %d/30): %s%n", attempt, e.getMessage());
                Thread.sleep(2000);
            }
        }
        throw new IllegalStateException("Не удалось подключиться к базе данных", last);
    }

    static void initSchema() throws SQLException {
        try (Connection conn = db(); Statement st = conn.createStatement()) {
            st.execute("""
                CREATE TABLE IF NOT EXISTS users (
                    id            BIGSERIAL PRIMARY KEY,
                    username      VARCHAR(64)  NOT NULL UNIQUE,
                    password_hash TEXT         NOT NULL,
                    created_at    TIMESTAMPTZ  NOT NULL DEFAULT now()
                )
                """);
        }
        System.out.println("Схема БД готова (таблица users).");
    }

    // ------------------------------------------------------------------
    // Пароли
    // ------------------------------------------------------------------

    /** Формат: pbkdf2_sha256$<итерации>$<соль base64>$<хеш base64> */
    static String hashPassword(String password) {
        byte[] salt = new byte[SALT_BYTES];
        RANDOM.nextBytes(salt);
        byte[] hash = pbkdf2(password.toCharArray(), salt, PBKDF2_ITERATIONS);
        Base64.Encoder b64 = Base64.getEncoder();
        return "pbkdf2_sha256$" + PBKDF2_ITERATIONS
                + "$" + b64.encodeToString(salt)
                + "$" + b64.encodeToString(hash);
    }

    static boolean verifyPassword(String password, String stored) {
        String[] parts = stored.split("\\$");
        if (parts.length != 4 || !"pbkdf2_sha256".equals(parts[0])) {
            return false;
        }
        try {
            int iterations = Integer.parseInt(parts[1]);
            byte[] salt = Base64.getDecoder().decode(parts[2]);
            byte[] expected = Base64.getDecoder().decode(parts[3]);
            byte[] actual = pbkdf2(password.toCharArray(), salt, iterations);
            return MessageDigest.isEqual(expected, actual);
        } catch (IllegalArgumentException e) {
            return false;
        }
    }

    static byte[] pbkdf2(char[] password, byte[] salt, int iterations) {
        try {
            PBEKeySpec spec = new PBEKeySpec(password, salt, iterations, KEY_BITS);
            try {
                return SecretKeyFactory.getInstance("PBKDF2WithHmacSHA256")
                        .generateSecret(spec)
                        .getEncoded();
            } finally {
                spec.clearPassword();
            }
        } catch (Exception e) {
            throw new IllegalStateException("PBKDF2 недоступен в этой JVM", e);
        }
    }

    // ------------------------------------------------------------------
    // Сессии
    // ------------------------------------------------------------------

    static CreatedSession createSession(String username) {
        Instant now = Instant.now();
        SESSIONS.values().removeIf(s -> s.expiresAt().isBefore(now));

        String id = UUID.randomUUID().toString().replace("-", "");
        String csrf = UUID.randomUUID().toString().replace("-", "");
        SESSIONS.put(id, new Session(username, csrf, now.plus(SESSION_TTL)));
        return new CreatedSession(id, csrf);
    }

    static Optional<String> currentUser(HttpExchange ex) {
        String sid = readCookie(ex, SESSION_COOKIE);
        if (sid == null) {
            return Optional.empty();
        }
        Session session = SESSIONS.get(sid);
        if (session == null) {
            return Optional.empty();
        }
        if (session.expiresAt().isBefore(Instant.now())) {
            SESSIONS.remove(sid);
            return Optional.empty();
        }
        return Optional.of(session.username());
    }

    // ------------------------------------------------------------------
    // Обработчики
    // ------------------------------------------------------------------

    static void handleRoot(HttpExchange ex) throws IOException {
        if (!"/".equals(ex.getRequestURI().getPath())) {
            sendHtml(ex, 404, layout("404", """
                <h1>404</h1>
                <p>Страница не найдена.</p>
                <p><a href="/">На главную</a></p>
                """));
            return;
        }
        redirect(ex, currentUser(ex).isPresent() ? "/profile" : "/login");
    }

    static void handleHealth(HttpExchange ex) throws IOException {
        sendText(ex, 200, "ok");
    }

    static void handleRegister(HttpExchange ex) throws IOException {
        if ("GET".equals(ex.getRequestMethod())) {
            sendHtml(ex, 200, registerPage("", null));
            return;
        }
        if (!"POST".equals(ex.getRequestMethod())) {
            sendText(ex, 405, "Method Not Allowed");
            return;
        }

        Map<String, String> form = parseForm(ex);
        String username = form.getOrDefault("username", "").trim();
        String password = form.getOrDefault("password", "");

        String error = validate(username, password);
        if (error != null) {
            sendHtml(ex, 400, registerPage(username, error));
            return;
        }

        try (Connection conn = db();
             PreparedStatement ps = conn.prepareStatement(
                     "INSERT INTO users (username, password_hash) VALUES (?, ?)")) {
            ps.setString(1, username);
            ps.setString(2, hashPassword(password));
            ps.executeUpdate();
            System.out.println("Зарегистрирован пользователь: " + username);
            redirect(ex, "/login?registered=1");
        } catch (SQLException e) {
            if ("23505".equals(e.getSQLState())) {
                sendHtml(ex, 409, registerPage(username, "Такой логин уже занят."));
            } else {
                System.err.println("Ошибка регистрации: " + e.getMessage());
                sendHtml(ex, 500, registerPage(username, "Внутренняя ошибка сервера. Попробуйте позже."));
            }
        }
    }

    static void handleLogin(HttpExchange ex) throws IOException {
        if ("GET".equals(ex.getRequestMethod())) {
            String notice = null;
            if ("1".equals(queryParam(ex, "registered"))) {
                notice = "Регистрация прошла успешно. Теперь войдите.";
            } else if ("1".equals(queryParam(ex, "logout"))) {
                notice = "Вы вышли из аккаунта.";
            }
            sendHtml(ex, 200, loginPage("", null, notice));
            return;
        }
        if (!"POST".equals(ex.getRequestMethod())) {
            sendText(ex, 405, "Method Not Allowed");
            return;
        }

        Map<String, String> form = parseForm(ex);
        String username = form.getOrDefault("username", "").trim();
        String password = form.getOrDefault("password", "");

        boolean ok = false;
        try (Connection conn = db();
             PreparedStatement ps = conn.prepareStatement(
                     "SELECT password_hash FROM users WHERE username = ?")) {
            ps.setString(1, username);
            try (ResultSet rs = ps.executeQuery()) {
                if (rs.next()) {
                    ok = verifyPassword(password, rs.getString("password_hash"));
                }
            }
        } catch (SQLException e) {
            System.err.println("Ошибка входа: " + e.getMessage());
            sendHtml(ex, 500, loginPage(username, "Внутренняя ошибка сервера. Попробуйте позже.", null));
            return;
        }

        if (!ok) {
            sendHtml(ex, 401, loginPage(username, "Неверный логин или пароль.", null));
            return;
        }

        CreatedSession session = createSession(username);
        setSessionCookie(ex, session.id());
        System.out.println("Вход выполнен: " + username);
        redirect(ex, "/profile");
    }

    static void handleProfile(HttpExchange ex) throws IOException {
        if (!"GET".equals(ex.getRequestMethod())) {
            sendText(ex, 405, "Method Not Allowed");
            return;
        }
        Optional<String> user = currentUser(ex);
        if (user.isEmpty()) {
            redirect(ex, "/login");
            return;
        }

        Optional<Instant> createdAt;
        try {
            createdAt = createdAt(user.get());
        } catch (SQLException e) {
            System.err.println("Ошибка чтения профиля: " + e.getMessage());
            sendHtml(ex, 500, layout("Ошибка", "<h1>Ошибка</h1><p>Не удалось прочитать профиль.</p>"));
            return;
        }

        if (createdAt.isPresent()) {
            sendHtml(ex, 200, profilePage(user.get(), createdAt.get()));
            return;
        }

        // Пользователя удалили из БД — сессия больше не действительна.
        String sid = readCookie(ex, SESSION_COOKIE);
        if (sid != null) {
            SESSIONS.remove(sid);
        }
        clearSessionCookie(ex);
        redirect(ex, "/login");
    }

    static void handleLogout(HttpExchange ex) throws IOException {
        if (!"POST".equals(ex.getRequestMethod())) {
            sendText(ex, 405, "Method Not Allowed");
            return;
        }
        String sid = readCookie(ex, SESSION_COOKIE);
        if (sid != null) {
            SESSIONS.remove(sid);
        }
        clearSessionCookie(ex);
        redirect(ex, "/login?logout=1");
    }

    static Optional<Instant> createdAt(String username) throws SQLException {
        try (Connection conn = db();
             PreparedStatement ps = conn.prepareStatement(
                     "SELECT created_at FROM users WHERE username = ?")) {
            ps.setString(1, username);
            try (ResultSet rs = ps.executeQuery()) {
                if (rs.next()) {
                    OffsetDateTime odt = rs.getObject("created_at", OffsetDateTime.class);
                    return Optional.of(odt.toInstant());
                }
            }
        }
        return Optional.empty();
    }

    // ------------------------------------------------------------------
    // REST API (JSON): /api/v1/*
    // ------------------------------------------------------------------

    static void handleApi(HttpExchange ex) {
        try {
            routeApi(ex);
        } catch (ApiException e) {
            try {
                sendApiError(ex, e.status, e.code, e.getMessage());
            } catch (IOException ignored) {
                // Ответ уже частично отправлен — писать больше нельзя.
            }
        } catch (Exception e) {
            System.err.println("Ошибка API: " + e);
            try {
                sendApiError(ex, 500, "INTERNAL_ERROR", "Внутренняя ошибка сервера.");
            } catch (IOException ignored) {
                // Ответ уже частично отправлен — писать больше нельзя.
            }
        } finally {
            ex.close();
        }
    }

    static void routeApi(HttpExchange ex) throws Exception {
        String path = ex.getRequestURI().getPath();

        switch (path) {
            case "/api/v1/health" -> {
                requireMethod(ex, "GET");
                sendJson(ex, 200, Map.of("status", "ok"));
            }
            case "/api/v1/users" -> {
                requireMethod(ex, "POST");
                apiRegister(ex);
            }
            case "/api/v1/sessions" -> {
                requireMethod(ex, "POST");
                apiLogin(ex);
            }
            case "/api/v1/sessions/current" -> {
                requireMethod(ex, "DELETE");
                apiLogout(ex);
            }
            case "/api/v1/me" -> {
                requireMethod(ex, "GET");
                apiMe(ex);
            }
            default -> throw new ApiException(404, "NOT_FOUND", "Ресурс не найден.");
        }
    }

    /** POST /api/v1/users — регистрация. */
    static void apiRegister(HttpExchange ex) throws Exception {
        JsonObject json = readJson(ex);
        String username = stringField(json, "username").trim();
        String password = stringField(json, "password");

        String error = validate(username, password);
        if (error != null) {
            throw new ApiException(400, "VALIDATION_ERROR", error);
        }

        try (Connection conn = db();
             PreparedStatement ps = conn.prepareStatement(
                     "INSERT INTO users (username, password_hash) VALUES (?, ?)")) {
            ps.setString(1, username);
            ps.setString(2, hashPassword(password));
            ps.executeUpdate();
        } catch (SQLException e) {
            if ("23505".equals(e.getSQLState())) {
                throw new ApiException(409, "USERNAME_TAKEN", "Такой логин уже занят.");
            }
            throw e;
        }

        UserRow user = findUser(username)
                .orElseThrow(() -> new IllegalStateException("Пользователь не найден после вставки"));
        System.out.println("API: зарегистрирован пользователь " + username);
        ex.getResponseHeaders().set("Location", "/api/v1/me");
        sendJson(ex, 201, userJson(user));
    }

    /** POST /api/v1/sessions — вход, создание сессии. */
    static void apiLogin(HttpExchange ex) throws Exception {
        JsonObject json = readJson(ex);
        String username = stringField(json, "username").trim();
        String password = stringField(json, "password");

        Optional<UserRow> user = findUser(username);
        boolean ok = user.isPresent() && verifyPassword(password, user.get().passwordHash());
        if (!ok) {
            throw new ApiException(401, "INVALID_CREDENTIALS", "Неверный логин или пароль.");
        }

        CreatedSession session = createSession(username);
        setSessionCookie(ex, session.id());
        System.out.println("API: вход выполнен " + username);

        Map<String, Object> body = new LinkedHashMap<>();
        body.put("username", username);
        body.put("csrfToken", session.csrf());
        ex.getResponseHeaders().set("Location", "/api/v1/sessions/current");
        sendJson(ex, 201, body);
    }

    /** GET /api/v1/me — данные текущего пользователя. */
    static void apiMe(HttpExchange ex) throws Exception {
        Optional<String> username = currentUser(ex);
        if (username.isEmpty()) {
            throw new ApiException(401, "UNAUTHORIZED", "Требуется авторизация.");
        }

        UserRow user = findUser(username.get())
                .orElseThrow(() -> new ApiException(401, "UNAUTHORIZED", "Пользователь не найден."));
        sendJson(ex, 200, userJson(user));
    }

    /** DELETE /api/v1/sessions/current — выход. Требует X-CSRF-Token. */
    static void apiLogout(HttpExchange ex) throws Exception {
        String sid = readCookie(ex, SESSION_COOKIE);
        Session session = sid == null ? null : SESSIONS.get(sid);
        if (session == null || session.expiresAt().isBefore(Instant.now())) {
            if (sid != null) {
                SESSIONS.remove(sid);
            }
            throw new ApiException(401, "UNAUTHORIZED", "Требуется авторизация.");
        }

        String token = ex.getRequestHeaders().getFirst("X-CSRF-Token");
        if (!session.csrf().equals(token)) {
            throw new ApiException(403, "CSRF_TOKEN_INVALID",
                    "Отсутствует или неверен заголовок X-CSRF-Token.");
        }

        SESSIONS.remove(sid);
        clearSessionCookie(ex);
        System.out.println("API: выход выполнен " + session.username());
        sendNoContent(ex);
    }

    static void requireMethod(HttpExchange ex, String allowed) {
        if (!allowed.equals(ex.getRequestMethod())) {
            ex.getResponseHeaders().set("Allow", allowed);
            throw new ApiException(405, "METHOD_NOT_ALLOWED",
                    "Метод " + ex.getRequestMethod() + " не поддерживается. Разрешён: " + allowed + ".");
        }
    }

    static JsonObject readJson(HttpExchange ex) throws IOException {
        String contentType = ex.getRequestHeaders().getFirst("Content-Type");
        if (contentType != null
                && !contentType.toLowerCase(Locale.ROOT).startsWith("application/json")) {
            throw new ApiException(415, "UNSUPPORTED_MEDIA_TYPE",
                    "Ожидается Content-Type: application/json.");
        }

        byte[] raw = ex.getRequestBody().readNBytes(64 * 1024);
        if (raw.length == 0) {
            throw new ApiException(400, "EMPTY_BODY", "Тело запроса пустое.");
        }

        try {
            JsonElement parsed = JsonParser.parseString(new String(raw, StandardCharsets.UTF_8));
            if (!parsed.isJsonObject()) {
                throw new ApiException(400, "INVALID_JSON", "Ожидается JSON-объект.");
            }
            return parsed.getAsJsonObject();
        } catch (JsonParseException e) {
            throw new ApiException(400, "INVALID_JSON", "Некорректный JSON.");
        }
    }

    static String stringField(JsonObject json, String name) {
        JsonElement value = json.get(name);
        if (value == null || !value.isJsonPrimitive() || !value.getAsJsonPrimitive().isString()) {
            throw new ApiException(400, "VALIDATION_ERROR",
                    "Поле '" + name + "' обязательно и должно быть строкой.");
        }
        return value.getAsString();
    }

    static Optional<UserRow> findUser(String username) throws SQLException {
        try (Connection conn = db();
             PreparedStatement ps = conn.prepareStatement(
                     "SELECT id, username, password_hash, created_at FROM users WHERE username = ?")) {
            ps.setString(1, username);
            try (ResultSet rs = ps.executeQuery()) {
                if (!rs.next()) {
                    return Optional.empty();
                }
                OffsetDateTime createdAt = rs.getObject("created_at", OffsetDateTime.class);
                return Optional.of(new UserRow(
                        rs.getLong("id"),
                        rs.getString("username"),
                        rs.getString("password_hash"),
                        createdAt.toInstant()));
            }
        }
    }

    static Map<String, Object> userJson(UserRow user) {
        Map<String, Object> json = new LinkedHashMap<>();
        json.put("id", user.id());
        json.put("username", user.username());
        json.put("createdAt", user.createdAt().toString());
        return json;
    }

    static void sendJson(HttpExchange ex, int status, Object body) throws IOException {
        byte[] bytes = GSON.toJson(body).getBytes(StandardCharsets.UTF_8);
        ex.getResponseHeaders().set("Content-Type", "application/json; charset=UTF-8");
        ex.getResponseHeaders().set("X-Content-Type-Options", "nosniff");
        ex.getResponseHeaders().set("Cache-Control", "no-store");
        ex.sendResponseHeaders(status, bytes.length);
        try (OutputStream os = ex.getResponseBody()) {
            os.write(bytes);
        }
    }

    static void sendNoContent(HttpExchange ex) throws IOException {
        ex.sendResponseHeaders(204, -1);
        ex.close();
    }

    static void sendApiError(HttpExchange ex, int status, String code, String message) throws IOException {
        Map<String, Object> error = new LinkedHashMap<>();
        error.put("code", code);
        error.put("message", message);
        sendJson(ex, status, Map.of("error", error));
    }

    // ------------------------------------------------------------------
    // HTML-страницы
    // ------------------------------------------------------------------

    static String layout(String title, String body) {
        return """
            <!DOCTYPE html>
            <html lang="ru">
            <head>
              <meta charset="UTF-8">
              <meta name="viewport" content="width=device-width, initial-scale=1">
              <title>%s</title>
              <style>
                :root { color-scheme: light dark; }
                * { box-sizing: border-box; }
                body { font-family: system-ui, -apple-system, "Segoe UI", sans-serif;
                       max-width: 420px; margin: 56px auto; padding: 0 20px; line-height: 1.5; }
                h1 { font-size: 1.4rem; margin-bottom: 1.2rem; }
                label { display: block; margin: .9rem 0 .25rem; font-size: .95rem; }
                input { width: 100%%; padding: .55rem .65rem; font: inherit;
                        border: 1px solid #8888; border-radius: 6px; background: transparent; }
                button { width: 100%%; margin-top: 1.2rem; padding: .6rem; font: inherit;
                         border: 0; border-radius: 6px; background: #3b6ef5; color: #fff; cursor: pointer; }
                button:hover { background: #2f5cd8; }
                .error { color: #d64545; margin: .75rem 0; }
                .notice { color: #2e9e5b; margin: .75rem 0; }
                .muted { opacity: .7; font-size: .9rem; margin-top: 1.5rem; }
                a { color: #3b6ef5; }
              </style>
            </head>
            <body>
            %s
            </body>
            </html>
            """.formatted(title, body);
    }

    static String registerPage(String username, String error) {
        String message = error == null ? "" : "<p class=\"error\">" + esc(error) + "</p>";
        String body = """
            <h1>Регистрация</h1>
            %s
            <form method="post" action="/register">
              <label for="username">Логин</label>
              <input id="username" name="username" type="text" required
                     minlength="3" maxlength="32" pattern="[A-Za-z0-9_]{3,32}"
                     autocomplete="username" value="%s">
              <label for="password">Пароль</label>
              <input id="password" name="password" type="password" required minlength="8"
                     autocomplete="new-password">
              <button type="submit">Зарегистрироваться</button>
            </form>
            <p class="muted">Уже есть аккаунт? <a href="/login">Войти</a></p>
            """.formatted(message, esc(username));
        return layout("Регистрация", body);
    }

    static String loginPage(String username, String error, String notice) {
        StringBuilder messages = new StringBuilder();
        if (error != null) {
            messages.append("<p class=\"error\">").append(esc(error)).append("</p>\n");
        }
        if (notice != null) {
            messages.append("<p class=\"notice\">").append(esc(notice)).append("</p>\n");
        }
        String body = """
            <h1>Вход</h1>
            %s
            <form method="post" action="/login">
              <label for="username">Логин</label>
              <input id="username" name="username" type="text" required
                     maxlength="32" autocomplete="username" value="%s">
              <label for="password">Пароль</label>
              <input id="password" name="password" type="password" required
                     autocomplete="current-password">
              <button type="submit">Войти</button>
            </form>
            <p class="muted">Нет аккаунта? <a href="/register">Зарегистрироваться</a></p>
            """.formatted(messages.toString(), esc(username));
        return layout("Вход", body);
    }

    static String profilePage(String username, Instant createdAt) {
        String body = """
            <h1>Личный кабинет</h1>
            <p>Вы вошли как <b>%s</b>.</p>
            <p class="muted">Аккаунт создан: %s</p>
            <form method="post" action="/logout">
              <button type="submit">Выйти</button>
            </form>
            <p class="muted">Страница отдана через Nginx, данные прочитаны из PostgreSQL.</p>
            """.formatted(esc(username), DATE_FORMAT.format(createdAt));
        return layout("Личный кабинет", body);
    }

    // ------------------------------------------------------------------
    // Вспомогательные методы
    // ------------------------------------------------------------------

    static String validate(String username, String password) {
        if (!username.matches("[A-Za-z0-9_]{3,32}")) {
            return "Логин: 3–32 символа, латиница, цифры и подчёркивание.";
        }
        if (password.length() < 8) {
            return "Пароль должен содержать минимум 8 символов.";
        }
        if (password.length() > 200) {
            return "Пароль слишком длинный (максимум 200 символов).";
        }
        return null;
    }

    static Map<String, String> parseForm(HttpExchange ex) throws IOException {
        byte[] raw = ex.getRequestBody().readNBytes(64 * 1024);
        String body = new String(raw, StandardCharsets.UTF_8);
        Map<String, String> form = new LinkedHashMap<>();
        for (String pair : body.split("&")) {
            if (pair.isEmpty()) {
                continue;
            }
            int eq = pair.indexOf('=');
            String key = eq >= 0 ? pair.substring(0, eq) : pair;
            String value = eq >= 0 ? pair.substring(eq + 1) : "";
            form.put(URLDecoder.decode(key, StandardCharsets.UTF_8),
                    URLDecoder.decode(value, StandardCharsets.UTF_8));
        }
        return form;
    }

    static String queryParam(HttpExchange ex, String name) {
        String query = ex.getRequestURI().getRawQuery();
        if (query == null) {
            return null;
        }
        for (String pair : query.split("&")) {
            int eq = pair.indexOf('=');
            if (eq > 0 && pair.substring(0, eq).equals(name)) {
                return URLDecoder.decode(pair.substring(eq + 1), StandardCharsets.UTF_8);
            }
        }
        return null;
    }

    static String readCookie(HttpExchange ex, String name) {
        List<String> headers = ex.getRequestHeaders().get("Cookie");
        if (headers == null) {
            return null;
        }
        for (String header : headers) {
            for (String part : header.split(";")) {
                int eq = part.indexOf('=');
                if (eq > 0 && part.substring(0, eq).trim().equals(name)) {
                    return part.substring(eq + 1).trim();
                }
            }
        }
        return null;
    }

    static void setSessionCookie(HttpExchange ex, String sessionId) {
        ex.getResponseHeaders().add("Set-Cookie", SESSION_COOKIE + "=" + sessionId
                + "; HttpOnly; Path=/; SameSite=Lax; Max-Age=" + SESSION_TTL.toSeconds());
    }

    static void clearSessionCookie(HttpExchange ex) {
        ex.getResponseHeaders().add("Set-Cookie",
                SESSION_COOKIE + "=; HttpOnly; Path=/; SameSite=Lax; Max-Age=0");
    }

    static void sendHtml(HttpExchange ex, int status, String html) throws IOException {
        byte[] bytes = html.getBytes(StandardCharsets.UTF_8);
        ex.getResponseHeaders().set("Content-Type", "text/html; charset=UTF-8");
        ex.getResponseHeaders().set("X-Content-Type-Options", "nosniff");
        ex.getResponseHeaders().set("Referrer-Policy", "same-origin");
        ex.sendResponseHeaders(status, bytes.length);
        try (OutputStream os = ex.getResponseBody()) {
            os.write(bytes);
        }
    }

    static void sendText(HttpExchange ex, int status, String text) throws IOException {
        byte[] bytes = text.getBytes(StandardCharsets.UTF_8);
        ex.getResponseHeaders().set("Content-Type", "text/plain; charset=UTF-8");
        ex.getResponseHeaders().set("X-Content-Type-Options", "nosniff");
        ex.sendResponseHeaders(status, bytes.length);
        try (OutputStream os = ex.getResponseBody()) {
            os.write(bytes);
        }
    }

    static void redirect(HttpExchange ex, String location) throws IOException {
        ex.getResponseHeaders().set("Location", location);
        ex.sendResponseHeaders(302, -1);
        ex.close();
    }

    static String esc(String value) {
        return value.replace("&", "&amp;")
                .replace("<", "&lt;")
                .replace(">", "&gt;")
                .replace("\"", "&quot;");
    }

    static String env(String name, String fallback) {
        String value = System.getenv(name);
        return value == null || value.isBlank() ? fallback : value;
    }
}
