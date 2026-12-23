/*
Быстрый поиск по вложенному JSONB через индекс (@> и ->>)
Таблица вебхуков от платёжного шлюза payment_webhooks (id, payload jsonb,
 created_at). Найти все вебхуки, где событие — успешная оплата в рублях
 ({"event": "payment.succeeded", "object": {"currency": "RUB"}}), и
 вывести id вебхука и сумму платежа числом (object.amount).
Фильтрацию мы делаем через @> (а не через payload->>'event' = ...),
 чтобы Postgres мгновенно отработал по GIN-индексу.
А уже для отфильтрованных строк вытаскиваем текст через #>> и приводим к numeric.
*/
SELECT
    id,
    (payload #>> '{object,amount}')::numeric AS amount,
    created_at
FROM payment_webhooks
WHERE payload @> '{"event": "payment.succeeded", "object": {"currency": "RUB"}}'::jsonb
ORDER BY created_at DESC;

/*
Распаковка JSON-массива позиций заказа (jsonb_array_elements)
В таблице orders (id, user_id, items jsonb) список товаров лежит прямо в JSON-массиве
 вида [{"sku": "A-1", "qty": 2, "price": 500}, {"sku": "B-2", "qty": 1, "price": 1200}].
Посчитать общую выручку и количество проданных штук по каждому sku.
 jsonb_array_elements(o.items) разворачивает массив объектов в отдельные строки item типа
 jsonb, после чего мы достаём поля через ->>, кастим к числам и спокойно группируем по sku.
*/
SELECT
    item->>'sku' AS sku,
    SUM((item->>'qty')::int) AS total_qty,
    SUM((item->>'qty')::int * (item->>'price')::numeric) AS total_revenue
FROM orders o
CROSS JOIN LATERAL jsonb_array_elements(o.items) AS item
GROUP BY item->>'sku'
ORDER BY total_revenue DESC;

/*
Сборка тегов статьи в массив без NULL (ARRAY_AGG + FILTER)
Есть таблицы articles (id, title), article_tags (article_id, tag_id) и tags (id, slug).
Вывести все статьи (даже без тегов) и для каждой вернуть отсортированный по алфавиту массив
 слагов text[] (если тегов нет — пустой массив {}, а не NULL и не {NULL}).
В pgx/v5 такой запрос напрямую сканируется в Tags []string без единого nil-элемента внутри слайса.
*/
SELECT
    a.id,
    a.title,
    COALESCE(ARRAY_AGG(t.slug ORDER BY t.slug ASC) FILTER ( WHERE t.slug IS NOT NULL),'{}'::text[]) AS tags
FROM articles a
LEFT JOIN article_tags at ON at.article_id = a.id
LEFT JOIN tags t ON t.id = at.tag_id
GROUP BY a.id, a.title;

/*
Массовая вставка пар из двух массивов (UNNEST двух аргументов)
Из Go-сервиса приходят два параллельных слайса одинаковой длины: productIDs []int64
($1) и quantities []int32 ($2). Нужно за один SQL-запрос вставить их в таблицу
cart_items (cart_id, product_id, qty) (или обновить количество при конфликте).
Передача нескольких массивов в один UNNEST($2, $3) склеивает их поэлементно
(как zip в Python) и занимает всего 3 параметра запроса вместо тысяч
плейсхолдеров ($1, $2), ($3, $4)....
*/
INSERT INTO cart_items (cart_id, product_id, qty)
SELECT
    $1::bigint AS card_id,
    u.product_id,
    u.qty
FROM UNNEST($2::bigint[], $3::bigint[]) AS u(product_id, qty)
ON CONFLICT (cart_id, product_id)
DO UPDATE SET qty = EXCLUDED.qty;

/*
Точечное обновление элемента внутри JSON-массива (jsonb_agg + jsonb_set)
Задача: В таблице orders (id, items jsonb) лежит массив позиций [{"sku": "A-1",
 "status": "pending"}, {"sku": "B-2", "status": "pending"}]. Позиция "A-1" уехала
 на доставку — нужно поменять status на "shipped" только у объекта с sku = 'A-1',
 не затронув остальные элементы массива и сохранив их порядок.
В jsonb_set нельзя напрямую написать условие «где sku = 'A-1'», если индекс элемента
 неизвестен. Распаковка через WITH ORDINALITY, точечный jsonb_set и обратная сборка
 через jsonb_agg(... ORDER BY ord) решают задачу атомарно и сохраняют исходный порядок элементов.
*/
UPDATE orders o
SET items = update.new_items
FROM (
    SELECT
        o2.id,
        jsonb_agg(
        CASE
            WHEN elem->>'sku' = 'A-1'
                THEN jsonb_set(elem, '{status}', '"shipped"'::jsonb)
            ELSE elem
        END
        ORDER BY ord
        ) AS new_items
    FROM orders o2
    CROSS JOIN LATERAL jsonb_array_elements(o2.items) WITH ORDINALITY AS t(elem, ord)
    WHERE o2.id = 1001
    GROUP BY o2.id
) updated
WHERE o.id = updated.id;

/*
Сохранение кастомного порядка из Go (UNNEST ... WITH ORDINALITY)
Поисковый движок (Elasticsearch / векторный поиск) вернул в Go отсортированный по релевантности
 слайс ids := []int64{42, 7, 105, 19}. Обычный SELECT * FROM products WHERE id = ANY($1) вернёт
 строки в произвольном порядке (как лежат на диске или в индексе). Нужно достать товары строго
 в том порядке, в каком они лежали в слайсе $1.
WITH ORDINALITY нумерует элементы входящего слайса (42 -> 1, 7 -> 2, 105 -> 3, 19 -> 4), а ORDER BY
 req.ord ASC отдаёт в Go готовый отсортированный результат без пересортировки мапой в памяти сервиса.
*/
SELECT
    p.id,
    p.title,
    p.price
FROM UNNEST($1::bigint[]) WITH ORDINALITY AS req(id, ord)
JOIN products p ON p.id = req.id
ORDER BY req.ord ASC;

/*
Фильтрация по вложенному массиву объектов через JSONPath (@?)
В таблице orders (id, items jsonb) в каждом заказе лежит массив товаров [{"category": "electronics",
 "price": 85000}, {"category": "cable", "price": 500}]. Найти заказы, в которых есть один и тот же
 товар, который одновременно относится к категории "electronics" и стоит дороже 50000.
На этом ловят постоянно: два отдельных @> проверят условия по разным элементам
массива и дадут ложное срабатывание. Выражение SQL/JSON Path (@?) проверяет оба
 условия внутри одного элемента $[*] и при этом умеет использовать GIN-индекс!
*/
SELECT
    id,
    items
FROM orders
WHERE items @? '$[*] ? (@.category == "electronics" && @.price > 50000)';

/*
Нормализация массива тегов в статистику популярности (UNNEST + GROUP BY)
В таблице posts (id, tags text[], published_at) теги хранятся массивом строк. Найти
 топ-10 самых популярных тегов за последние 30 дней среди постов, у которых указан
 тег 'golang' (при этом сам тег 'golang' из топа исключить — блок «С Go также читают»).
Условие p.tags @> ARRAY['golang']::text[] отсекает нужные посты по GIN-индексу до
 распаковки UNNEST, а tag <> 'golang' убирает исходный тег из итогового рейтинга.
*/
SELECT
    tag,
    COUNT(*) AS posts_count
FROM posts p
CROSS JOIN LATERAL UNNEST(p.tags) AS tag
WHERE p.published_at > NOW() - INTERVAL '30 days'
    AND p.tags @> ARRAY['golang']::text[]
    AND tag <> 'golang'
GROUP BY tag
ORDER BY posts_count DESC
LIMIT 10;