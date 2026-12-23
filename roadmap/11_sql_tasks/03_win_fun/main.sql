/*
Последний статус каждого заказа (ROW_NUMBER)
Есть лог смены статусов заказов order_status_history (id, order_id, status,
 changed_at). Нужно вытащить самый последний (актуальный) статус для каждого order_id.
Обрати внимание на , id DESC в ORDER BY. Если два статуса записались в одну и ту же
 миллисекунду (changed_at совпал), без id DESC база выдаст случайный из них (недетерминированное поведение).
*/
WITH ranked_history AS (
    SELECT
        order_id,
        status,
        changed_at,
        ROW_NUMBER() OVER (
            PARTITION BY order_id
            ORDER BY changed_at DESC , id DESC
        ) AS rn
    FROM order_status_history
)
SELECT
    order_id,
    status AS current_status,
    changed_at
FROM ranked_history
WHERE rn = 1;

SELECT DISTINCT ON (order_id)
    order_id,
    status AS current_status,
    changed_at
FROM order_status_history
ORDER BY order_id, changed_at DESC, id DESC;

/*
Топ-3 самых дорогих товара в каждой категории (DENSE_RANK)
Таблица товаров products (id, category_id, name, price). Вывести товары,
 которые входят в топ-3 по цене внутри каждой категории. Если у двух товаров
 одинаковая топовая цена — вывести оба, не теряя 2-е и 3-е ценовые места.
Если в категории «Смартфоны» два айфона стоят по 150 000 ₽, ROW_NUMBER отсечёт один
 из них, а RANK присвоит им 1, 1 и следующим сразу даст 3 (выкинув вторую по величине
 цену, если таких товаров трое). DENSE_RANK честно отдаст все товары с 1-й, 2-й и 3-й ценой.
*/

WITH runked_products AS(
    SELECT
        id,
        category_id,
        name,
        price,
        DENSE_RANK() OVER (
            PARTITION BY category_id
            ORDER BY  price DESC
        ) AS price_rank
    FROM products
)
SELECT
    category_id,
    name,
    price,
    price_rank
FROM runked_products
WHERE price_rank <= 3;

/*
Удаление дублей из таблицы (ROW_NUMBER + DELETE)
В таблице user_subscriptions (id, user_id, plan_id, created_at) из-за бага на
 бэкенде появились дубликаты подписок (один и тот же user_id + plan_id). Нужно физически
 удалить дубли, оставив только самую первую (самую старую) запись для каждой пары.
Мы партиционируем сразу по двум колонкам (PARTITION BY user_id, plan_id),
 сортируем по возрастанию (ASC), чтобы оригинал получил rn = 1, а все лишние
 копии получили rn = 2, 3..., и удаляем их по первичному ключу id.
*/
WITH duplicates AS (
    SELECT
        id,
        ROW_NUMBER() OVER (
            PARTITION BY user_id, plan_id
            ORDER BY created_at DESC, id ASC
            ) AS rn
    FROM user_subscriptions
)
DELETE FROM user_subscriptions
WHERE id IN (
    SELECT id
    FROM duplicates
    WHERE rn > 1
);

/*
Процент вклада сотрудника в зарплатный фонд отдела (SUM() OVER)
Таблица employees (id, name, department_id, salary). Для каждого сотрудника вывести его
 зарплату, общую сумму зарплат его отдела и долю (в процентах), которую он занимает в бюджете своего отдела.
Никаких GROUP BY и лишних JOIN таблицы самой на себя! SUM(salary) OVER (PARTITION BY department_id)
 считает сумму по отделу, но сохраняет каждую строку сотрудника нетронутой.
*/
SELECT
    id,
    name,
    department_id,
    salary,
    SUM(salary) OVER (PARTITION BY department_id) AS dept_total_salary,
    ROUND(
    100 * salary / NULLIF( SUM(salary) OVER (PARTITION BY department_id),0),2
    )
FROM employees;

/*
Дедупликация при JOIN 1-ко-многим без GROUP BY (Бизнес-логика приоритетов)
Есть пользователи users (id, email) и их адреса доставки user_addresses (id, user_id, city,
 is_default, updated_at). У юзера может быть 5 адресов, может быть 0, а может быть 2 адреса с
 is_default = true (из-за бага). Нужно вывести всех пользователей и ровно один самый актуальный адрес:
 приоритет у is_default = true, а если таких несколько или нет вовсе — берём самый свежий по updated_at.
В PostgreSQL TRUE > FALSE, поэтому ORDER BY is_default DESC ставит записи с true на самый верх, а false (и NULL) вниз.
Условие AND pa.rn = 1 стоит внутри ON, а не в WHERE, чтобы не потерять пользователей, у которых вообще нет адресов!
*/
WITH prioritized_addresses AS (
    SELECT
        user_id,
        city,
        row_number() OVER (
            PARTITION BY user_id
            ORDER BY is_default DESC, updated_at DESC, id DESC
            ) AS rn
    FROM user_addresses
)
SELECT
    u.id
    u.email,
    pa.city AS primary_city
FROM users u
LEFT JOIN prioritized_addresses pa ON pa.user_id = u.id AND pa.rn = 1

/*
Фильтрация «шумных» кликов (Дедупликация событий в окне 5 минут / Логика сессий)
Таблица кликов button_clicks (id, user_id, button_id, clicked_at). Юзеры нервно
 жмут на кнопку оплаты по 5 раз подряд за пару секунд. Нужно отфильтровать дубли и
 оставить только «валидные» клики: клик считается валидным, если с момента предыдущего
клика этого же юзера по этой же кнопке прошло больше 5 минут (или это был самый первый клик).
Оконная функция LAG() заглядывает на 1 строку назад внутри окна (user_id, button_id).
Для самого первого клика LAG() вернёт NULL, поэтому условие prev_clicked_at IS NULL
 гарантирует, что первый клик мы точно сохраним.
*/
WITH clicks_with_prev AS (
    SELECT
        id,
        user_id,
        button_id,
        clicked_at,
        LAG(clicked_at) OVER (
            PARTITION BY user_id, button_id
            ORDER BY clicked_at ASC
        ) AS prev_clicked_at
    FROM button_clicks
)
SELECT
    id,
    user_id,
    button_id,
    clicked_at
FROM clicks_with_prev
WHERE  prev_clicked_at IS NULL
    OR clicked_at - prev_clicked_at > INTERVAL '5 minutes';

/*
Агрегация + Оконная функция в одном запросе (Топ-2 клиента в каждой стране по выручке)
Таблица заказов orders (id, user_id, country_code, amount, status). Посчитать общую выручку
 каждого клиента по успешным заказам в разрезе стран и вывести топ-2 самых платящих клиентов в каждой стране.
Многие лепят две CTE: в первой делают GROUP BY, во второй — окно. Но знание порядка выполнения SQL
 позволяет написать ORDER BY SUM(amount) DESC прямо внутри окна в том же SELECT, потому что GROUP BY
 уже отработал! Минус один лишний проход.
*/
WITH user_country_revenue AS (
    SELECT
        country_code,
        user_id,
        SUM(amount) AS total_revenue,
        DENSE_RANK() OVER (
            PARTITION BY country_code
            ORDER BY SUM(amount) DESC
            ) AS rnk
    FROM orders
    WHERE status = 'paid'
    GROUP BY country_code, user_id
)
SELECT
    country_code,
    user_id,
    total_revenue,
    rnk
FROM user_country_revenue
WHERE rnk <= 2
ORDER BY country_code, rnk;

/*
Ускорение ROW_NUMBER через LATERAL JOIN (Производительность на больших таблицах)
У тебя 500 пользователей и 50 миллионов транзакций в transactions (id, user_id,
 amount, created_at). Обычный ROW_NUMBER() OVER (PARTITION BY user_id
 ORDER BY created_at DESC) WHERE rn = 1 сканирует и сортирует все 50 млн строк. Как забрать
 последнюю транзакцию каждого пользователя за 5 миллисекунд с помощью LATERAL и индекса?
Когда уникальных user_id мало (например, 500), а строк на каждого юзера сотни тысяч, ROW_NUMBER()
 вынужден пересортировать всю гигантскую таблицу (Full Scan / Index Scan всей таблицы).
LEFT JOIN LATERAL работает как цикл for в Go: для каждого из 500 юзеров база делает точечный прыжок
 в B-Tree индекс (user_id, created_at DESC), забирает первую же верхнюю запись (LIMIT 1) и идёт дальше.
Это работает в 100–1000 раз быстрее оконной функции!
*/
SELECT
    u.id AS user_id,
    u.email,
    last_tx.id AS last_tx_id,
    last_tx.amount,
    last_tx.created_at
FROM users u
LEFT JOIN LATERAL (
    SELECT id, amount, created_at
    FROM transactions t
    WHERE t.user_id = u.id
    ORDER BY t.created_at DESC
    LIMIT 1
) last_tx ON TRUE;

--Оконные функции (Динамика)** — `LAG()` / `LEAD()`, нарастающий итог `SUM() OVER (...)`, скользящее среднее и поиск разрывов (Gaps & Islands)

/*
Месячная динамика выручки (LAG + процент роста)
Таблица заказов orders (id, amount, status, created_at). Посчитать выручку по месяцам для оплаченных
 заказов и вывести для каждого месяца выручку прошлого месяца и процент роста/падения (MoM — Month-over-Month).
Сначала сжимаем сырые заказы до уровня месяцев в CTE, а потом
 накладываем LAG(revenue) поверх уже сгруппированных месяцев.
*/
WITH monthly_sales  AS (
    SELECT
        DATE_TRUNC('month', created_at)::date AS sales_month,
        SUM(amount) AS revenue
    FROM orders
    WHERE status = 'paid'
    ORDER BY  DATE_TRUNC('month', created_at)
)
SELECT
    sales_month,
    revenue,
    LAG(revenue), OVER(ORDER BY sales_month ASC) AS prev_month_revenue,
    ROUND(
    100 * (revenue - LAG(revenue), OVER(ORDER BY sales_month ASC))
    / NULLIF(LAG(revenue), OVER(ORDER BY sales_month ASC),0),2
    )
FROM monthly_sales
ORDER BY sales_month;

/*
Выписка по счёту с нарастающим балансом (SUM() OVER + ROWS)
Таблица транзакций кошелька wallet_tx (id, user_id, amount, created_at),
 где пополнение — положительное число (+500), а списание — отрицательное (-200).
Вывести историю операций пользователя с остатком на балансе после каждой конкретной транзакции.
Добавление , id ASC и ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW защищает от
 ситуации, когда две транзакции прошли в одну миллисекунду: без ROWS база посчитала
 бы их общую сумму сразу для обеих строк, а с ROWS покажет честный пошаговый баланс.
*/
SELECT
    id,
    user_id,
    created_at,
    amount,
    SUM(amount) OVER (
        PARTITION BY user_id
        ORDER BY created_at ASC, id ASC
        ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
    ) AS run_balance
FROM  wallet_tx
WHERE id = 42
ORDER BY created_at ASC, id ASC;

/*
Скользящее среднее за 7 дней (AVG() OVER + ROWS BETWEEN)
Задача: Таблица ежедневных регистраций daily_registrations (reg_date, users_count).
Сгладить пики выходных дней и посчитать для каждого дня скользящее среднее
 (Moving Average) за последние 7 дней (текущий день + 6 предыдущих).
6 PRECEDING AND CURRENT ROW берёт ровно 7 строк (сегодняшнюю и 6 до неё). Для первых
6 дней в таблице Postgres автоматически посчитает среднее по тем строкам, которые уже успели накопиться.
*/
SELECT
    reg_date,
    user_count,
    ROUND(
        AVG(user_count) OVER (
            ORDER BY reg_date ASC
            ROWS BETWEEN 6 PRECEDING AND CURRENT ROW
        ),
        2
    ) AS moving_avg_7d
FROM daily_registrations
ORDER BY reg_date;

/*
Время между соседними заказами клиента (LEAD)
Таблица заказов orders (id, user_id, created_at). Для каждого заказа
 вывести дату следующего заказа этого же пользователя и количество дней,
 которое прошло между ними (если заказ был последним — вывести NULL).
LEAD() смотрит вперёд на следующую строку в рамках PARTITION BY user_id.
 Вычитание двух TIMESTAMP в Postgres даёт тип INTERVAL, из которого через
EXTRACT(EPOCH FROM ...) легко получить точные секунды и перевести в дни (/ 86400.0).
*/
SELECT
    id AS order_id,
    user_id,
    created_at AS current_order_at,
    LEAD(created_at) OVER (
        PARTITION BY user_id
        ORDER BY created_at ASC
        ) AS next_order_at,
    EXTRACT(EPOCH FROM (
                LEAD(created_at) OVER (PARTITION BY user_id ORDER BY created_at ASC) - created_at
        )) / 86400.0 AS days_until_next
FROM orders;

/*
Поиск самого длинного стрика активности юзера (Классика «Gaps & Islands»)
Таблица входов user_logins (user_id, login_date) (в один день юзер
 может заходить несколько раз). Найти для каждого пользователя максимальное
 количество дней подряд, когда он заходил в приложение без перерывов.
В PostgreSQL из типа date можно напрямую вычесть integer ('2026-12-10'::date - 1 = '2026-12-09').
Если юзер заходил 10, 11 и 12 декабря, а ROW_NUMBER дал 1, 2, 3, то разница для всех трёх строк
 будет равна '2026-12-09'. Как только он пропустит день и зайдёт 14 декабря (ROW_NUMBER = 4),
 разница станет '2026-12-10' — начнётся новый остров.
*/
WITH distinct_logins AS (
    SELECT DISTINCT user_id, login_date::date AS dt
    FROM user_logins
),
islands AS (
    SELECT
        user_id,
        dt,
        dt - (ROW_NUMBER() OVER (PARTITION BY user_id ORDER BY bt ASC))::int AS island_group
    FROM distinct_logins
),
streaks AS (
    SELECT
        user_id,
        MIN(dt) AS streak_start,
        MAX(dt) AS streak_end,
        COUNT(*) AS streak_length
    FROM islands
    ORDER BY user_id, island_group
)
SELECT
    user_id,
    MAX(streak_length) AS max_streak_days
FROM streaks
GROUP BY user_id;

/*
Разбиение кликов на пользовательские сессии (Sessionization)
Таблица событий events (id, user_id, created_at). Новая сессия пользователя
 начинается, если с момента его предыдущего действия прошло больше 30 минут (или это
 его самое первое действие). Нужно присвоить каждому событию номер сессии пользователя (1, 2, 3...).
Это комбинация LAG + SUM() OVER (флаг-аккумулятор). Всякий раз, когда таймаут в 30
 минут превышен, мы ставим флаг 1, иначе 0. Затем нарастающий итог SUM(is_new_session)
 превращает последовательность 1, 0, 0, 1, 0 в готовые номера сессий 1, 1, 1, 2, 2!
*/
WITH flagged_events AS (
    SELECT
        id,
        user_id,
        created_at,
        CASE
            WHEN created_at - LAG(created_at) OVER (PARTITION BY user_id ORDER BY created_at) > INTERVAL '30 minutes'
            OR LAG(created_at) OVER (PARTITION BY user_id ORDER BY created_at) IS NULL
            THEN 1
            ELSE 0
        END AS is_new_session
    FROM events
)
SELECT
    id,
    user_id,
    created_at,
    SUM(is_new_session) OVER (
        PARTITION BY user_id
        ORDER BY created_at ASC
        ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
        ) AS session_number
FROM flagged_events

/*
Когда клиент достиг порога VIP-статуса (Поиск точки пересечения нарастающего итога)
Таблица покупок orders (id, user_id, amount, created_at). Клиент получает статус VIP
 в тот момент, когда его накопительная сумма покупок впервые достигает или превышает 50 000.
Вывести для каждого VIP-клиента ID и дату того самого заказа, который сделал его VIP.
После того как нарастающий итог перевалил за 50 000, все последующие заказы юзера тоже будут
 иметь running_total >= 50000. Поэтому мы отсекаем всё, что меньше 50 000, и берём самую
 первую строку (rn = 1) — это и есть точка пробоя порога.
*/
WITH cumulative_orders AS (
    SELECT
        id AS order_id,
        user_id,
        created_at,
        amount,
        SUM(amount) OVER (
            PARTITION BY user_id
            ORDER BY created_at ASC, id ASC
            ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
        ) AS run_total
    FROM orders
),
vip_crossed AS (
    SELECT
        user_id,
        order_id,
        created_at,
        run_total,
        ROW_NUMBER() OVER (
            PARTITION BY user_id
            ORDER BY created_at ASC, id ASC
        ) AS rn
    FROM cumulative_orders
    WHERE run_total > 50000
)
SELECT
    user_id,
    order_id AS vip_trigger_order_id,
    created_at AS vip_achieved_at,
    run_total
FROM vip_crossed
WHERE rn = 1;

/*
Поиск дыр (пропущенных ID) в последовательности чеков (LEAD + сравнение с разрывом)
По закону номера фискальных чеков receipts (receipt_num, created_at) должны идти строго
 подряд (1, 2, 3, 4...). Из-за сбоя часть чеков пропала. Найти все диапазоны пропущенных номеров
 (например, если есть чеки 1, 2, 6, 7, 10, вывести разрывы: от 3 до 5 и от 8 до 9).
Вместо генерации миллионов строк через generate_series и поиска через LEFT JOIN, мы просто
 сравниваем текущий номер со следующим через LEAD() за один линейный проход по индексу! Если
 разница больше 1 — мы мгновенно знаем точные границы дыры (current_num + 1 и next_num - 1).
*/
WITH next_receipts AS (
    SELECT
        receipt_num AS current_num,
        LEAD(receipt_num) OVER (ORDER BY receipt_num ASC) AS nex_num
    FROM receipts
)
SELECT
    current_num + 1 AS gap_start,
    nex_num - 1 AS gap_end,
    (nex_num - current_num - 1) AS missing_count
FROM next_receipts
WHERE nex_num - current_num > 1;

/*
Есть таблица курсов валют exchange_rates (currency_code, rate_date, rate_to_rub).
Напиши один SQL-запрос, который для каждой валюты (currency_code) найдёт дни, когда
 курс вырос более чем на 5% по сравнению с предыдущим днём торгов этой же валюты.
*/

WITH prev_rates AS (
    SELECT
        currency_code,
        rate_date,
        rate_to_rub AS current_rate,
        LAG(rate_to_rub) OVER (
            PARTITION BY currency_code
            ORDER BY rate_date ASC
            ) AS prev_rate
    FROM exchange_rates
)
SELECT
    currency_code,
    rate_date,
    prev_rate,
    current_rate,
    ROUND(
    100 * (current_rate - prev_rate) / NULLIF(prev_rate,0),2
    ) AS growth_pct
FROM prev_rates
WHERE prev_rate IS NOT NULL
 AND 100 * (current_rate - prev_rate) / NULLIF(prev_rate,0) > 5;

/*
Есть таблица списаний по банковским картам card_transactions (id, card_id, amount, created_at).
Для каждой карты действует жёсткое правило: накопительная сумма трат
 за один календарный день не должна превышать 100 000 рублей.
Напиши один SQL-запрос, который вернёт все транзакции, после которых
 дневной лимит по карте был превышен (то есть накопительная сумма трат
 по этой карте за этот конкретный день стала строго больше 100 000).
*/

WITH cumulative_transactions AS (
    SELECT
        id,
        card_id,
        amount,
        created_at,
        SUM(amount) OVER(
            PARTITION BY card_id, created_at::date
            ORDER BY created_at ASC, id ASC
            ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
            ) AS daily_spent
    FROM card_transactions
)
SELECT
    id,
    card_id,
    amount,
    created_at,
    daily_spent
FROM cumulative_transactions
WHERE daily_spent > 100000;
