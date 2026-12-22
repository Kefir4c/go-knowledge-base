/*
Быстрый поиск подстроки без учёта регистра (pg_trgm + ILIKE)
В таблице товаров products (id, title, price) 2 млн строк. Пользователь
вводит в строку поиска 'смартф'. Нужно быстро найти до 20 товаров,
где эта подстрока встречается в любом месте названия независимо от регистра.
gin_trgm_ops сам приведёт строки к нижнему регистру и ускорит
ILIKE '%...%' без оборачивания колонки в LOWER(title).
В Go перед вызовом стоит экранировать спецсимволы LIKE (%, _, \)
во входной строке $1, чтобы юзер, введя %, не выгреб всю таблицу.
*/
CREATE EXTENSION IF NOT EXISTS pg_trgm;

CREATE INDEX idx_products_title_rtgm
    ON products USING GIN (title gin_trgm_ops);

SELECT
    id,
    title,
    price
FROM products
WHERE title ILIKE '%' || %1 || '%'
ORDER BY price DESC
LIMIT 20;

/*
Поиск названия города с опечатками (% и similarity)
Таблица городов cities (id, name). Юзер ошибся при вводе и прислал 'варонеж' или
'санкт петирбург'. Вернуть топ-5 самых похожих городов, отсортированных по убыванию похожести.
Условие name % $1 задействует GIN-индекс и отбрасывает мусор ниже порога
similarity_threshold (0.3), а similarity(name, $1) ранжирует оставшихся кандидатов.
*/
CREATE INDEX idx_cities_name_trgm
    ON cities USING GIN (name gin_trgm_ops);

SELECT
    id,
    name,
    ROUND(similarity(name, $1)::numeric, 3) AS sim
FROM cities
WHERE name % $1
ORDER BY sim DESC, name ASC
LIMIT 5;

/*
Полнотекстовый поиск по статьям с русским стеммингом (websearch_to_tsquery)
Таблица articles (id, title, body) с индексом по заголовку и тексту. Пользователь
вводит в поиск строку вроде "транзакции в postgres" -mysql (хочет точную фразу и
исключить MySQL). Вернуть подходящие статьи, отсортированные по релевантности.
Выражение внутри to_tsvector(...) в WHERE символ-в-символ совпадает с
выражением в CREATE INDEX — только тогда планировщик подхватит индекс.
websearch_to_tsquery безопасно распарсит кавычки и минус без риска упасть на синтаксисе.
*/
CREATE INDEX idx_articles_fts
    ON atrticles USING GIN (to_tsvector('russian', COALESCE(title, '') || ' ' || COALESCE(body, '')));

SELECT
    id,
    title,
    ts_rank (
        to_tsvector('russian', COALESCE(title, '') || ' ' || COALESCE(body, '')),
        q.query
    ) AS rank
FROM articles,
     websearch_to_tsquery('russian', $1) AS q(query)
WHERE to_tsvector('russian', COALESCE(title, '') || ' ' || COALESCE(body, '')) @@ q.query
ORDER BY rank DESC
LIMIT 20;

/*
Подсветка найденных фрагментов в выдаче (ts_headline)
Для результатов поиска из таблицы articles (id, title, body) вернуть короткий
сниппет текста, в котором найденные слова обёрнуты в теги <mark>...</mark>.
ts_headline заново парсит сырой текст body на лету и является довольно дорогой
операцией. Поэтому мы сначала отбираем финальные LIMIT 10 строк в CTE matched,
и вызываем ts_headline только для 10 строк, а не для тысяч совпадений!
*/
WITH matched AS (
    SELECT
        id,
        title,
        body,
        ts_rank(
                to_tsvector('russian', COALESCE(title, '') || ' ' || COALESCE(body, '')),
                q.query
        ) AS rank
    FROM articles,
         plainto_tsquery('russian', $1) AS q(query)
    WHERE to_tsvector('russian', COALESCE(title, '') || ' ' || COALESCE(body, '')) @@ q.query
    ORDER BY rank DESC
    LIMIT 10
)
SELECT
    id,
    title,
    ts_headline(
            'russian',
            body,
            plainto_tsquery('russian', $1),
            'StartSel=<mark>, StopSel=</mark>, MaxWords=25, MinWords=10, MaxFragments=2'
    ) AS snippet
FROM matched
ORDER BY rank DESC;

/*
Весовой FTS с генерируемой колонкой (setweight + GENERATED ALWAYS AS)
Задача: Совпадение поискового слова в заголовке title должно весить заметно
больше, чем в основном тексте body, а теги или SKU должны иметь максимальный
приоритет. Плюс нельзя пересчитывать to_tsvector на каждом SELECT.
Для артикулов sku использован словарь 'simple' (он не режет окончания и не
выкидывает токены), а для русского текста — 'russian'.
Веса 'A', 'B', 'C', 'D' по умолчанию имеют множители 1.0, 0.4, 0.2, 0.1,
а колонка STORED автоматически обновляется при INSERT/UPDATE.
*/
ALTER TABLE products
    ADD COLUMN search_tsv tsvector GENERATED ALWAYS AS (
        setweight(to_tsvector('simple', COALESCE(sku, '')), 'A') ||
        setweight(to_tsvector('russian', COALESCE(title, '')), 'B') ||
        setweight(to_tsvector('russian', COALESCE(description, '')), 'C')
        ) STORED;

CREATE INDEX idx_products_search_tsv ON products USING GIN (search_tsv);

SELECT
    id,
    sku,
    title,
    ts_rank_cd(search_tsv, q.query) AS rank
FROM products,
     websearch_to_tsquery('russian', $1) AS q(query)
WHERE search_tsv @@ q.query
ORDER BY rank DESC
LIMIT 20;

/*
Поиск одного слова с опечаткой внутри длинного названия (<% и word_similarity)
В каталоге длинные названия вроде 'Беспроводные наушники Sony WH-1000XM5 чёрные'. Юзер
ищет 'наушнеки' (одна опечатка). Обычный оператор % вернёт FALSE, потому что общая
схожесть короткого слова со всей строкой ниже 0.3. Нужно найти товар через индекс.
Порядок операндов критичен: слева запрос ($1), справа колонка (title)! Оператор $1 <% title
проверяет, есть ли в длинной строке title подстрока, похожая на $1, а $1 <<-> title в
ORDER BY позволяет GiST-индексу отдать топ-15 ближайших совпадений без сортировки всей выборки.
*/
CREATE INDEX idx_products_title_trgm_gist ON products USING GIST (title gist_trgm_ops);

SELECT
    id,
    title,
    ROUND(word_similarity($1, title)::numeric, 3) AS word_sim
FROM products
WHERE  $1 <% title
ORDER BY $1 <<-> title ASC
LIMIT 15;

/*
Живое автодополнение (Search-as-you-type) с префиксным to_tsquery
Пользователь печатает в поисковой строке 'голанг конку' (второе слово ещё
не дописано). plainto_tsquery будет искать целую лексему 'конку' и ничего
не найдёт. Нужно безопасно собрать префиксный запрос вида 'голанг:*
& конку:*' прямо в SQL без риска SQL-инъекции или синтаксической ошибки.
Регулярка [^\p{L}\p{N}\s]+ вычищает всё, кроме букв (включая кириллицу),
цифр и пробелов, поэтому to_tsquery гарантированно не упадёт на
пользовательских спецсимволах вроде |, &, : или скобках, а оператор :
* мгновенно матчит недописанное слово по GIN-индексу.
*/
WITH tokens AS (
    SELECT
        STRING_AGG(lexeme || ':*', ' & ') AS prefix_query
    FROM UNNEST(string_to_array(TRIM(regexp_replace($1, '[^\p{L}\p{N}\s]+', ' ', 'g')), ' ')) AS lexeme
    WHERE lexeme <> ''
)
SELECT
    a.id,
    a.title,
    ts_rank(a.search_tsv, to_tsquery('russian', t.prefix_query)) AS rank
FROM tokens t
         JOIN articles a
              ON t.prefix_query IS NOT NULL
                  AND a.search_tsv @@ to_tsquery('russian', t.prefix_query)
ORDER BY rank DESC
LIMIT 10;

/*
Гибридный каскад FTS + триграммный fallback (как в реальном e-commerce)
Сначала хотим отдавать точные морфологические совпадения через FTS (быстро
и релевантно), а если юзер опечатался и FTS вернул 0 строк — автоматически
подхватывать похожие товары через pg_trgm за один SQL-запрос.
Условие WHERE NOT EXISTS (SELECT 1 FROM fts_hits) работает как короткое
замыкание (InitPlan): когда FTS нашёл хотя бы один товар, ветка
trgm_fallback вообще не сканирует триграммный индекс.
*/
WITH fts_hits AS (
    SELECT
        id,
        title,
        1 AS source_priority,
        ts_rank(search_tsv, websearch_to_tsquery('russian', $1)) AS score
    FROM products
    WHERE search_tsv @@ websearch_to_tsquery('russian', $1)
    ORDER BY score DESC
    LIMIT 20
),
     trgm_fallback AS (
         SELECT
             p.id,
             p.title,
             2 AS source_priority,
             word_similarity($1, p.title) AS score
         FROM products p
         WHERE NOT EXISTS (SELECT 1 FROM fts_hits)
           AND $1 <% p.title
         ORDER BY score DESC
         LIMIT 20
     )
SELECT id, title, source_priority, score
FROM fts_hits
UNION ALL
SELECT id, title, source_priority, score
FROM trgm_fallback
ORDER BY source_priority ASC, score DESC;