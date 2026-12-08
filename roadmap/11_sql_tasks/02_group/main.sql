/*
Поиск «проблемных» клиентов (GROUP BY + HAVING)
Задача: Есть таблица заказов orders (id, user_id, status, amount, created_at).
Найти user_id клиентов, у которых за последний месяц было больше 3 отменённых
заказов (status = 'cancelled'), и общая сумма этих отмен превысила 10 000.
• Фильтрацию по статусу и дате мы делаем в WHERE до группировки — так Postgres
сразу отбрасывает 90% лишних строк (и может использовать индекс по (status, created_at)).
• В HAVING мы выносим только то, что нельзя посчитать до группировки — результаты агрегатных функций.
*/
SELECT
    user_id,
    COUNT(*) AS cancelled_count,
    SUM(amount) AS cancelled_amount
FROM orders
WHERE status = 'cancelled'
    AND created_at >= NOW() - INTERVAL '1 month'
GROUP BY user_id
HAVING COUNT(*) > 3
    AND SUM(amount) > 10000;

/*
Воронка платежей за один проход (FILTER (WHERE ...))
Задача: Таблица транзакций transactions (id, merchant_id, status, amount).
Для каждого мерчанта за один проход по таблице вывести: общее число транзакций,
число успешных ('success'), число упавших ('failed') и сумму только успешных платежей.
• Мы не пишем WHERE status IN ('success', 'failed'), иначе
потеряем транзакции в статусе 'pending' при подсчёте total_tx.
• COALESCE(..., 0) нужен потому, что если у мерчанта 0 успешных транзакций,
SUM(...) FILTER (...) вернёт NULL, а в Go удобнее сканировать 0 в int64.
*/
SELECT
    merchant_id,
    COUNT(*) AS total_tx,
    COUNT(*) FILTER (WHERE status = 'success') AS success_tx,
    COUNT(*) FILTER (WHERE stauts = 'failed') AS failed_tx,
    COALESCE(SUM(amount) FILTER (WHERE status = success),0) AS success_amount
FROM transactions
GROUP BY merchant_id;

/*
Поиск дублей с защитой от регистра (GROUP BY + HAVING)
Задача: Перед тем как повесить уникальный индекс на email в таблице users (id, email),
нужно найти все дубликаты почт (учитывая, что 'Test@mail.ru' и 'test@mail.ru' — это
один и тот же email) и вывести их список с количеством повторений.
• Группировка идёт по выражению LOWER(TRIM(email)), чтобы склеить пробелы и разный регистр.
• ARRAY_AGG(id ORDER BY id) сразу собирает все конфликтующие id в массив Postgres
([]int64 в pgx), чтобы бэкенд-скрипт мог решить, какой аккаунт оставить, а какие смержить.
*/
SELECT
    LOWER(TRIM(email)) AS normalize_total,
    COUNT(*) AS duplicates_count,
    ARRAY_AGG(id ORDER BY id) AS user_ids
FROM users
GROUP BY LOWER(TRIM(email))
HAVING COUNT(*) > 1;

/*
Поиск «двуличных» аккаунтов (HAVING + COUNT(DISTINCT))
Задача: Таблица логов авторизации auth_logs (user_id, ip_address, country_code,
created_at). Найти пользователей, которые за последние 24 часа заходили в
аккаунт более чем из 2 разных стран, но при этом ни разу не входили из России ('RU').
• Новички часто пытаются написать WHERE country_code != 'RU'. Это
грубая ошибка: если юзер заходил из RU, US, DE и FR, фильтр WHERE
просто вырежет строку с RU, и юзер ошибочно попадёт в отчёт!
• Проверка COUNT(*) FILTER (WHERE country_code = 'RU') = 0
внутри HAVING оценивает всю группу целиком: если был хоть
один заход из 'RU', счётчик даст >= 1 и отсеет пользователя.
*/
SELECT
    user_id,
    COUNT(DISTINCT country_code) AS contries_count,
    ARRAY_AGG(DISTINCT country_code) AS contries
FROM auth_logs
WHERE created_at >= NOW() - INTERVAL '24 hours'
GROUP BY user_id
HAVING COUNT(DISTINCT country_code) > 2
    AND COUNT(*) FILTER (WHERE country_code = 'RU' ) = 0

/*
Конверсия по когортам без деления на ноль (NULLIF + FILTER)
Задача: Таблица событий funnel_events (user_id, event_name, platform). Посчитать для
каждой платформы (iOS, Android, Web) конверсию из просмотра товара ('view_item')
в покупку ('purchase') в процентах (с точностью до 2 знаков). Учесть, что
покупок или просмотров может быть 0, а один юзер может смотреть товар 10 раз.
1. COUNT(DISTINCT user_id) — считаем уникальных людей, а не клики.
2. 100.0 * ... — умножаем на число с точкой (или кастуем в ::numeric),
чтобы избежать целочисленного деления в Postgres (где 1 / 3 = 0).
3. NULLIF(..., 0) — классическая защита продакшна от ERROR:
division by zero. Если просмотров 0, NULLIF превратит 0 в NULL,
деление на NULL безопасно вернёт NULL, и запрос не упадёт с 500-й ошибкой.
*/
SELECT
    platform,
    COUNT(DISTINCT user_id) FILTER (WHERE event_name = 'view_item') AS viewers,
    COUNT(DISTINCT user_id) FILTER (WHERE event_name = 'purchase') AS buyers,
    ROUND(
        100.0 * COUNT(DISTINCT user_id) FILTER (WHERE event_name = 'purchase')
        / NULLIF(COUNT(DISTINCT user_id) FILTER (WHERE event_name = 'view_item'),0),2
    ) AS conversion_rate_pct
FROM funnel_events
WHERE event_name IN ('view_item','purchase')
GROUP BY platform;

/*
Дедупликация при JOIN перед агрегацией (Fan-out trap)
Задача: Есть таблицы orders (id, user_id, amount) и order_items (id, order_id,
product_id) (в одном заказе много товаров). Нужно вывести по каждому user_id
общую сумму его заказов и общее количество купленных позиций (товаров).
• Это главная ловушка агрегации при джойнах («размножение строк» / fan-out).
Если у заказа на 1000 ₽ есть 5 товаров, обычный LEFT JOIN продублирует строку
заказа 5 раз, и SUM(o.amount) выдаст 5000 ₽ вместо 1000 ₽. Предварительная
агрегация в CTE полностью решает эту проблему.
*/
WITH item_per_order AS (
    SELECT
        order_id,
        COUNT(*) AS items_cnt
    FROM order_items
    GROUP BY order_id
)
SELECT
    user_id,
    SUM(o.amount) AS total_amount,
    COALESCE(SUM(ipo.items_cnt),0) AS total_cnt
FROM orders o
LEFT JOIN item_per_order ipo ON ipo.order_id = o.id
GROUP BY o.user_id

/*
Статистика постов (Лайки + Комментарии)
Условие:
Есть 3 таблицы:
• posts (id, author_id, title) — посты пользователей.
• post_likes (id, post_id, user_id) — лайки к постам.
• post_comments (id, post_id, user_id, text) — комментарии к постам.
Что нужно сделать:
Вывести для каждого поста (post_id, title) точное количество лайков и
точное количество комментариев (если лайков или комментов нет — должен быть 0).
Почему сломается обычный LEFT JOIN:
Если к посту поставили 10 лайков и написали 5 комментариев, обычный двойной
LEFT JOIN создаст 10 × 5 = 50 строк для этого поста, и обе метрики покажут 50.
*/

WITH likes_agg AS(
    SELECT
        post_id,
        COUNT(*) AS likes_cnt
    FROM post_likes
    GROUP BY post_id
),
comments_agg AS (
    SELECT
        post_id,
        COUNT(*) AS comments_cnt
    FROM post_comments
    GROUP BY post_id
)
SELECT
    p.id,
    p.title,
    COALESCE(l.likes_cnt,0) AS total_likes,
    COALESCE(c.comments_cnt) AS total_comments
FROM posts
LEFT JOIN likes_agg l ON l.post_id = p.id
LEFT JOIN comments_agg c ON c.post_id = p.id;

/*
Финансовый баланс клиента (Пополнения vs Списания)
Условие:
Есть 3 таблицы:
• users (id, name) — клиенты.
• deposits (id, user_id, amount) — пополнения баланса (у одного юзера много пополнений).
• withdrawals (id, user_id, amount) — выводы средств (у одного юзера много выводов).
Что нужно сделать:
Посчитать для каждого пользователя: общую сумму пополнений (total_deposited),
общую сумму выводов (total_withdrawn) и чистый остаток (net_balance = пополнения
- выводы). Вывести только тех, у кого остаток отрицательный или равен нулю (<= 0).
*/
WITH user_deposits AS (
    SELECT
        user_id,
        SUM(amount) AS total_dep
    FROM deposits
    GROUP BY user_id
),
user_withdrawals AS (
    SELECT
        user_id,
        SUM(amount) AS total_with
    FROM withdrawals
    GROUP BY user_id
)
SELECT
    u.id,
    u.name,
    COALESCE(d.total_dep, 0) AS total_deposited,
    COALESCE(w.total_with, 0) AS total_withdrawn,
    COALESCE(d.total_dep, 0) - COALESCE(w.total_with, 0) AS net_balance
FROM users u
LEFT JOIN user_deposits d ON d.user_id = u.id
LEFT JOIN user_withdrawals w ON w.user_id = u.id
WHERE COALESCE(d.total_dep, 0) - COALESCE(w.total_with, 0) <= 0;

/*
Многоступенчатая воронка + Расчёт доли от общего (CTE как конвейер + CROSS JOIN)
Условие:
Есть таблица событий events (id, user_id, event_type, created_at).
Нужно за последний месяц посчитать по каждому типу события (event_type):
1. Сколько уникальных пользователей совершили это событие (unique_users).
2. Какой процент это составляет от общего числа активных пользователей
за месяц (тех, кто совершил хотя бы одно любое событие).
3. Оставить только те события, которые затронули больше 15% аудитории.
Почему нельзя сделать без CTE:
Тебе нужно одновременно сгруппировать данные по event_type (чтобы
получить числитель) и посчитать общее COUNT(DISTINCT user_id)
по всей таблице (знаменатель). В одном GROUP BY это сделать невозможно.
*/
WITH monthly_events AS (
    SELECT user_id, event_type
    FROM events
    WHERE created_at >= NOW() - INTERVAL '1 month'
),
     total_audience AS (
         SELECT COUNT(DISTINCT user_id) AS total_users
         FROM monthly_events
     ),
     event_stats AS (
         SELECT
             event_type,
             COUNT(DISTINCT user_id) AS unique_users
         FROM monthly_events
         GROUP BY event_type
     )
SELECT
    es.event_type,
    es.unique_users,
    ROUND(100.0 * es.unique_users / NULLIF(ta.total_users, 0), 2) AS audience_pct
FROM event_stats es
         CROSS JOIN total_audience ta
WHERE 100.0 * es.unique_users / NULLIF(ta.total_users, 0) > 15.0
ORDER BY audience_pct DESC;