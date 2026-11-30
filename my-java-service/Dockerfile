# ---- Этап 1: сборка ----
FROM eclipse-temurin:21-jdk-alpine AS build

WORKDIR /build

RUN apk add --no-cache curl

# Единственная внешняя зависимость — JDBC-драйвер PostgreSQL.
RUN curl -fsSL -o postgresql.jar \
    https://repo1.maven.org/maven2/org/postgresql/postgresql/42.7.3/postgresql-42.7.3.jar

# JSON для REST API (/api/v1/*).
RUN curl -fsSL -o gson.jar \
    https://repo1.maven.org/maven2/com/google/code/gson/gson/2.11.0/gson-2.11.0.jar

COPY Server.java .
RUN javac --add-modules jdk.httpserver -encoding UTF-8 -cp postgresql.jar:gson.jar -d classes Server.java

# ---- Этап 2: запуск ----
FROM eclipse-temurin:21-jre-alpine

WORKDIR /app

RUN addgroup -S app && adduser -S -G app app

COPY --from=build /build/classes ./classes
COPY --from=build /build/postgresql.jar ./postgresql.jar
COPY --from=build /build/gson.jar ./gson.jar

USER app
EXPOSE 8000

CMD ["java", "--add-modules", "jdk.httpserver", "-XX:MaxRAMPercentage=75", \
     "-cp", "classes:postgresql.jar:gson.jar", "Server"]
