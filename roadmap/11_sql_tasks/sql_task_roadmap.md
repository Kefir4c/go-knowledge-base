# SQL-ЗАДАЧИ (POSTGRESQL + GO)

## TIER 1: ЗАПРОСЫ И ТРАНЗАКЦИИ (ПРАКТИКА)

- [ ] **JOIN-ы и поиск пропусков** — `LEFT JOIN ... WHERE right.id IS NULL` vs `NOT EXISTS` (и почему `NOT IN` ломается на `NULL`)
- [ ] **Группировка и фильтрация** — `GROUP BY` + `HAVING` + `FILTER (WHERE ...)` (несколько метрик за один проход)
- [ ] **Оконные функции** — `ROW_NUMBER()`, `DENSE_RANK()`, `LAG()` / `LEAD()`, `SUM() OVER (...)` (топ-N в группе и динамика)
- [ ] **Борьба с N+1 и Upsert** — замена N+1 на `JOIN` / `WHERE id = ANY($1)`, `INSERT ... ON CONFLICT DO UPDATE`, `RETURNING`
- [ ] **Безопасное списание баланса** — пессимистичная (`SELECT ... FOR UPDATE`) vs оптимистичная блокировка (`version`)
- [ ] **Очередь воркеров на БД** — `SELECT ... FOR UPDATE SKIP LOCKED`

## TIER 2: ОПТИМИЗАЦИЯ И ПРОДАКШН-ПАТТЕРНЫ

- [ ] **Индексы на практике** — составные (правило левого префикса), покрывающие (`INCLUDE`), частичные (`WHERE`) и `GIN` под `JSONB`
- [ ] **Разбор `EXPLAIN ANALYZE`** — поиск узких мест в плане (`Seq Scan`, `Index Only Scan`, `Bitmap Heap Scan`, `Rows Removed by Filter`, `Buffers`)
- [ ] **Keyset / Cursor пагинация** — замена медленного `OFFSET` на `WHERE (created_at, id) < ($1, $2)`
- [ ] **Transactional Outbox** — атомарная запись бизнес-данных и события для брокера в одной транзакции Postgres
- [ ] **Zero-Downtime миграции и `pgxpool`** — `CREATE INDEX CONCURRENTLY` (без блокировки записи) + лимиты пула коннектов в Go

## TIER 3: GOTCHAS И ЛОВУШКИ (ЗНАТЬ НАИЗУСТЬ)

- [ ] **Ловушки `NULL` и `LEFT JOIN`** — `NULL = NULL` дает `UNKNOWN`, условие в `ON` vs `WHERE` при `LEFT JOIN`, `COUNT(*)` vs `COUNT(col)`
- [ ] **Убийцы индексов и типы данных** — функции над колонкой (`LOWER(email)`), `LIKE '%text'`, деньги в `BIGINT`/`NUMERIC` (не `FLOAT`)
- [ ] **Go + SQL (`pgx/v5`)** — SQL-инъекции (почему `$1` не работает в `ORDER BY`), сканирование `NULL` (`*string` / `pgtype`), забытый `defer tx.Rollback(ctx)`
- [ ] **Deadlock (Взаимная блокировка)** — как две транзакции вешают друг друга и как лечить единым порядком блокировки строк

## TIER 4: ТЕОРИЯ (ПРОЧИТАТЬ)

- [ ] **Порядок выполнения SQL-запроса** — `FROM` -> `JOIN` -> `WHERE` -> `GROUP BY` -> `HAVING` -> `SELECT` -> `ORDER BY` -> `LIMIT`
- [ ] **Уровни изоляции и аномалии** — `Read Committed`, `Repeatable Read`, `Serializable` (Dirty Read, Phantom Read, Write Skew)
- [ ] **MVCC, VACUUM и Репликация** — как работают `xmin`/`xmax`, мертвые кортежи (`dead tuples`), `AUTOVACUUM`, `table bloat` и `Replication Lag`
---
## ТОП-10 SQL-ЗАДАЧ
1. **Оконные функции (`ROW_NUMBER` / `DENSE_RANK`)** — почти всегда
2. **Безопасное списание баланса (`FOR UPDATE` vs `version`)** — очень часто
3. **Разбор `EXPLAIN ANALYZE` и подбор индексов** — очень часто
4. **`LEFT JOIN` + `NULL` ловушки (`NOT IN` vs `NOT EXISTS`)** — очень часто
5. **Борьба с N+1 (`ANY($1)`) и `INSERT ... ON CONFLICT`** — очень часто
6. **Очередь задач на БД (`FOR UPDATE SKIP LOCKED`)** — часто
7. **Keyset-пагинация вместо `OFFSET`** — часто
8. **Уровни изоляции и аномалия Write Skew** — часто
9. **Transactional Outbox (Postgres + Go)** — часто
10. **Zero-downtime миграции (`CREATE INDEX CONCURRENTLY`)** — иногда
