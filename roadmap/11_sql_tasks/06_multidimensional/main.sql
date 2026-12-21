/*
Отчёт с иерархическими итогами (ROLLUP)
Таблица продаж sales (id, country, city, amount). Вывести сумму продаж в разрезе
(country, city), подытог по каждой стране и общий итог по всей компании.
• ROLLUP (country, city) сам сгенерирует 3 уровня: (country, city),
(country, NULL) (итог по стране) и (NULL, NULL) (общий итог).
• NULLS LAST в ORDER BY гарантирует, что итоговые строки с NULL
окажутся в самом низу своих блоков, а не наверху.
*/
SELECT
    country,
    city,
    SUM(amount) AS total_seles
FROM sales
GROUP BY ROLLUP (country, city)
ORDER BY country NULLS LAST, city NULLS LAST;

/*
Защита итогов от реальных NULL в данных (GROUPING())
В таблице orders (id, category, amount) у части товаров категория не заполнена (category IS NULL).
Нужно вывести сумму продаж по каждой категории и общий итог в конце, чётко подписав строку с
общим итогом как 'ВСЕГО ПО КОМПАНИИ', а пустые категории — как 'Без категории'.
Без GROUPING(category) = 1 обычный COALESCE склеил бы строку «Без категории» и строку «Всего по
компании» в одну кучу или перепутал подписи. Плюс ORDER BY GROUPING(category) ASC железно
прибивает строчку «ВСЕГО» в самый низ таблицы.
*/
SELECT
    CASE
        WHEN GROUPING(category) = 1 THEN 'ВСЕГО ПО КОМПАНИИ'
        ELSE COALESCE(category, 'Без категории')
    END AS category_title
    COUNT(*) AS order_count,
SUM(amount) AS total_amount
FROM orders
GROUP BY ROLLUP (category)
ORDER BY GROUPING(category) ASC, total_amount DESC;

/*
Точечные срезы без лишних комбинаций (GROUPING SETS)
Таблица транзакций transactions (id, payment_method, currency, amount). Нам не нужен общий
итог по всем деньгам (складывать рубли с долларами бессмысленно), но нам нужно в одном запросе получить:
1. Детализацию по (currency, payment_method).
2. Итог отдельно по каждой валюте (currency).
ROLLUP(currency, payment_method) добавил бы ещё и пустой кортеж (), сложив рубли и
доллары в одну бессмысленную цифру. GROUPING SETS позволяет выкинуть лишний уровень.
*/
SELECT
    currency,
    COALESCE(payment_method, 'all_method') AS method,
    SUM(amount) AS total_volume
FROM transactions
GROUP BY GROUPING SETS (currency, payment_method),(currency)
ORDER BY currency, GROUPING(payment_method) ASC;

/*
Классический Pivot — разворот статусов в столбцы (FILTER (WHERE ...))
Таблица задач tasks (id, assignee_id, status) со статусами 'todo', 'in_progress',
'done'. Развернуть таблицу так, чтобы для каждого сотрудника (assignee_id) была ровно
одна строка, а статусы стали отдельными колонками с количеством задач.
*/
SELECT
    assignee_id,
    COUNT(*) FILTER ( WHERE status = 'todo' ) AS todo_count,
    COUNT(*) FILTER ( WHERE status = 'in_progress' ) AS in_progress_count,
    COUNT(*) FILTER ( WHERE status = 'done' ) AS done_count,
    COUNT(*) AS total_tasks
FROM tasks
GROUP BY assignee_id
ORDER BY assignee_id;

/*
Все независимые срезы аналитики (CUBE + битовая маска GROUPING)
Таблица рекламного трафика ad_stats (platform, country, clicks, spend). Для BI-дашборда
нужно за один проход получить все возможные агрегации: по паре (platform, country), отдельно
по каждой платформе (по всем странам), отдельно по каждой стране (по всем платформам) и
общий тотал. Пометить каждую строку понятным типом уровня (level_type).
Использование битовой маски GROUPING(col1, col2) для маршрутизации уровня отчёта. На бэкенде
по полю level_type легко разложить строки по разным полям JSON-ответа без угадывания по NULL.
*/
SELECT
    COALESCE(platform, 'all_platform') AS platform,
    COALESCE(country, 'all_country') AS country,
    CASE GROUPING(platform, country)
        WHEN 0 THEN 'DETAIL'
        WHEN 1 THEN 'PLATFORM_TOTAL'
        WHEN 2 THEN 'COUNTRY_TOTAL'
        WHEN 3 THEN 'GRAND_TOTAL'
    END AS level_type
    SUM(clicks) AS total_clicks,
    SUM(spend) AS total_spend
FROM ad_stats
GROUP BY CUBE (platform, country)
ORDER BY GROUPING(platform, country) ASC, platform,country;

/*
Финансовый отчёт по месяцам с Pivot по кварталам и общим итогом (ROLLUP + FILTER)
Таблица платежей payments (id, department, amount, paid_at) за 2026 год. Вывести по
каждому отделу (department) выручку с разбивкой по 4 кварталам (q1, q2, q3, q4),
годовую сумму по отделу, а последней строкой — общие итоги по каждому кварталу и
за весь год по всей компании.
Комбинация Pivot (горизонтальный разворот кварталов через FILTER) и ROLLUP
(вертикальный подсчёт тотала по всем отделам) за один проход по таблице.
*/
SELECT
    CASE
        WHEN GROUPING(department) = 1 THEN 'total_company'
        ELSE department
    END AS department,
    COALESCE(SUM(amount) FILTER ( WHERE EXTRACT(QUARTER FROM paid_at) = 1 ) ,0) AS q1,
    COALESCE(SUM(amount) FILTER ( WHERE EXTRACT(QUARTER FROM paid_at) = 1 ) ,0) AS q2,
    COALESCE(SUM(amount) FILTER ( WHERE EXTRACT(QUARTER FROM paid_at) = 1 ) ,0) AS q3,
    COALESCE(SUM(amount) FILTER ( WHERE EXTRACT(QUARTER FROM paid_at) = 1 ) ,0) AS q4,
    COALESCE(SUM(amount), 0) AS yers_total
FROM payments
WHERE paid_at >= '2026-01-01' AND paid_at < '2027-01-01'
GROUP BY ROLLUP (department)
ORDER BY GROUPING(department) ASC, yers_total DESC;

/*
Частичный ROLLUP (Фиксированный ключ + иерархические подытоги)
В системе много арендаторов (мультитенантность), таблица invoices (tenant_id, manager_id, status, amount).
Смешивать данные разных tenant_id между собой категорически нельзя! Нужно для каждого tenant_id вывести
выручку по его менеджерам и итог по самому tenant_id (но без общего итога по всем тенантам сразу).
Вынесение tenant_id за скобки ROLLUP (GROUP BY tenant_id, ROLLUP(manager_id)) фиксирует первый уровень
и не даёт планировщику строить пустой кортеж (). Это безопасный и производительный паттерн для SaaS-систем.
*/
SELECT
    tenant_id,
    CASE
        WHEN GROUPING(manager_id) = 1 THEN 'tenat_subtotal'
        ELSE manager_id::text
    END AS manager,
    SUM(amount) AS total_invoiced
FROM invoices
WHERE status = 'paid'
GROUP BY tenant_id, ROLLUP (manager_id)
ORDER BY tenant_id, GROUPING(manager_id) ASC;

/*
Уникальные пользователи (COUNT(DISTINCT)) внутри ROLLUP (Осторожно: производительность!)
(на архитектуру и производительность): Таблица посещений page_views (region,device_type,
user_id). Посчитать количество уникальных пользователей (COUNT(DISTINCT user_id))
по паре (region, device_type), по каждому региону и в целом по сайту. Почему на больших
данных ROLLUP с COUNT(DISTINCT) может тормозить и как его оптимизировать?
• В отличие от SUM(), уникальных пользователей нельзя просто сложить по подытогам
(юзер мог зайти и с iOS, и с Web — в подытоге по региону он должен посчитаться 1 раз, а не 2!).
• Из-за этого Postgres не может использовать быстрый HashAggregate для ROLLUP с
COUNT(DISTINCT) и делает несколько узлов Sort + GroupAggregate по всей таблице.
Если таблица весит сотни гигабайт, на собесе нужно предложить замену точного
COUNT(DISTINCT) на приближённый алгоритм HyperLogLog (расширение postgresql-hll)
или предварительную дедупликацию.
*/
SELECT
    COALESCE(region, 'ALL_REGIONS') AS region,
    COALESCE(device_type, 'ALL_DEVICES') AS device_type,
    COUNT(DISTINCT user_id) AS unique_users
FROM page_views
GROUP BY ROLLUP (region, device_type)
ORDER BY GROUPING(region, device_type) ASC;