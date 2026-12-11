# SQL-ЗАДАЧИ (POSTGRESQL + GO) — ПОЛНЫЙ РОАДМАП (ПРАКТИКА + ТЕОРИЯ)

## TIER 1: ЧИСТЫЙ SQL И АНАЛИТИКА (ПРАКТИКА)
- [x] **JOIN-ы и поиск пропусков** — `LEFT JOIN ... WHERE right.id IS NULL` vs `NOT EXISTS`, двусторонняя сверка (`FULL OUTER JOIN` + `IS DISTINCT FROM`) *(ТОП #4)*
- [x] **Группировка и фильтрация** — `GROUP BY` + `HAVING` + `FILTER (WHERE ...)`, защита от размножения строк (Fan-out) через `WITH ... AS`
- [x] **Оконные функции (База)** — `ROW_NUMBER()`, `RANK()`, `DENSE_RANK()` — поиск топ-N записей в каждой группе и удаление дублей *(ТОП #1)*
- [x] **Оконные функции (Динамика)** — `LAG()` / `LEAD()`, нарастающий итог `SUM() OVER (...)`, скользящее среднее и поиск разрывов (Gaps & Islands) *(ТОП #1)*
- [x] **Сложные CTE и Рекурсия** — поэтапные пайплайны `WITH ... AS`, обход деревьев (категории, рефералы) через `WITH RECURSIVE`
- [ ] **Продвинутые JOIN-ы (`LATERAL` и `SELF JOIN`)** — быстрая выборка топ-N записей на каждую строку через индекс вместо тяжёлых окон, сравнение строк внутри одной таблицы
- [ ] **Многомерные итоги (`GROUPING SETS`, `ROLLUP`, `CUBE`)** — расчёт подытогов и общего тотала за один проход без `UNION ALL` + разворот в столбцы (Pivot)
- [ ] **Работа с JSONB и Массивами** — операторы `@>`, `->>`, распаковка через `jsonb_array_elements` и `UNNEST`, сборка в массив через `ARRAY_AGG`
- [ ] **Поиск по тексту (`pg_trgm` и FTS)** — триграммный поиск для ускорения `LIKE '%text%'` с опечатками и базовый полнотекстовый поиск (`to_tsvector` / `to_tsquery`)

## TIER 2: КОНКУРЕНТНОСТЬ И ТРАНЗАКЦИИ (SQL + GO `pgx`)
- [ ] **Борьба с N+1 и Массовые операции** — выборка через `WHERE id = ANY($1)`, `INSERT ... ON CONFLICT DO UPDATE` (Upsert) с `RETURNING`, батчинг `pgx.Batch` и `pgx.CopyFrom` 
- [ ] **Безопасное списание баланса и Deadlock** — пессимистичная блокировка (`SELECT ... FOR UPDATE`), оптимистичная (`version = version + 1`), защита от взаимной блокировки единым порядком сортировки `ID` 
- [ ] **Очередь воркеров на БД** — реализация конкурентного пула воркеров в Go на базе `SELECT ... FOR UPDATE SKIP LOCKED`
- [ ] **Transactional Outbox (Паттерн)** — атомарная запись заказа и события в таблицу `outbox` в одной транзакции + фоновый воркер отправки в Kafka 
- [ ] **Практика уровней изоляции** — воспроизведение и починка аномалии **Write Skew** (двойное бронирование / уход баланса в минус) на `Repeatable Read` и `Serializable`

## TIER 3: ПРОДАКШН, ИНДЕКСЫ И ОПТИМИЗАЦИЯ (ПРАКТИКА)
- [ ] **Разбор `EXPLAIN ANALYZE` и Индексы** — чтение плана (`Seq Scan`, `Index Only Scan`, `Bitmap Heap Scan`, `Buffers`), подбор составных индексов (правило левого префикса), покрывающих (`INCLUDE`) и частичных (`WHERE`) 
- [ ] **Keyset / Cursor пагинация** — замена медленного `OFFSET` на выборку по кортежу `WHERE (created_at, id) < ($1, $2)` + реализация API в Go 
- [ ] **Zero-Downtime миграции и Тюнинг Go** — создание индексов без блокировки прода (`CREATE INDEX CONCURRENTLY`), безопасное добавление колонок, настройка `pgxpool` и `statement_timeout` 
- [ ] **Партиционирование (Секционирование)** — разбиение огромной таблицы логов/транзакций по датам (`PARTITION BY RANGE`), проверка отсечения партиций в `EXPLAIN`

## TIER 4: ФУНДАМЕНТАЛЬНАЯ ТЕОРИЯ И ЛОВУШКИ (ПРОЧИТАТЬ И ПОНЯТЬ)
- [ ] **Порядок выполнения SQL-запроса** — `FROM` -> `JOIN` -> `WHERE` -> `GROUP BY` -> `HAVING` -> `SELECT` -> `DISTINCT` -> `ORDER BY` -> `LIMIT`
- [ ] **Уровни изоляции и аномалии (Теория)** — `Read Uncommitted`, `Read Committed`, `Repeatable Read`, `Serializable`; разбор аномалий (`Dirty Read`, `Non-Repeatable Read`, `Phantom Read`, `Write Skew`) и как это устроено в Postgres (MVCC-снапшоты)
- [ ] **MVCC, VACUUM, WAL и Репликация** — как работают `xmin`/`xmax`, мёртвые кортежи (`dead tuples`), `AUTOVACUUM`, `table bloat`, журнал предзаписи (`WAL`), синхронная/асинхронная репликация и `Replication Lag`
- [ ] **Ловушки `NULL`, Убийцы индексов и Типы данных** — `NULL = NULL` даёт `UNKNOWN`, почему `NOT IN` умирает на `NULL`, функции над колонкой (`LOWER(email)`), `LIKE '%text'` (и спасение через `pg_trgm`), деньги в `BIGINT`/`NUMERIC` (не `FLOAT`)
- [ ] **Грабли `pgx/v5` в Go** — SQL-инъекции (почему `$1` не работает в `ORDER BY` и именах таблиц), сканирование `NULL` (`pgtype` / указатели), забытый `defer tx.Rollback(ctx)`

---
## ТОП-10 SQL-ЗАДАЧ (КАРТА ПОКРЫТИЯ)
1. **Оконные функции (`ROW_NUMBER` / `DENSE_RANK`)** — почти всегда -> *Tier 1 (п. 3, 4)*
2. **Безопасное списание баланса (`FOR UPDATE` vs `version`)** — очень часто -> *Tier 2 (п. 2)*
3. **Разбор `EXPLAIN ANALYZE` и подбор индексов** — очень часто -> *Tier 3 (п. 1)*
4. **`LEFT JOIN` + `NULL` ловушки (`NOT IN` vs `NOT EXISTS`)** — очень часто -> *Tier 1 (п. 1), Tier 4 (п. 4)*
5. **Борьба с N+1 (`ANY($1)`) и `INSERT ... ON CONFLICT`** — очень часто -> *Tier 2 (п. 1)*
6. **Очередь задач на БД (`FOR UPDATE SKIP LOCKED`)** — часто -> *Tier 2 (п. 3)*
7. **Keyset-пагинация вместо `OFFSET`** — часто -> *Tier 3 (п. 2)*
8. **Уровни изоляции и аномалия Write Skew** — часто -> *Tier 2 (п. 5), Tier 4 (п. 2)*
9. **Transactional Outbox (Postgres + Go)** — часто -> *Tier 2 (п. 4)*
10. **Zero-downtime миграции (`CREATE INDEX CONCURRENTLY`)** — иногда -> *Tier 3 (п. 3)*
