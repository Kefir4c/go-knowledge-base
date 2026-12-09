/*
Последний статус каждого заказа (ROW_NUMBER)
Задача: Есть лог смены статусов заказов order_status_history (id, order_id, status,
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
FROM order_status_history
WHERE rn = 1;

/*
Топ-3 самых дорогих товара в каждой категории (DENSE_RANK)
Задача: Таблица товаров products (id, category_id, name, price). Вывести товары,
которые входят в топ-3 по цене внутри каждой категории. Если у двух товаров
одинаковая топовая цена — вывести оба, не теряя 2-е и 3-е ценовые места.
• Если в категории «Смартфоны» два айфона стоят по 150 000 ₽, ROW_NUMBER отсечёт один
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
Задача: В таблице user_subscriptions (id, user_id, plan_id, created_at) из-за бага на
бэкенде появились дубликаты подписок (один и тот же user_id + plan_id). Нужно физически
удалить дубли, оставив только самую первую (самую старую) запись для каждой пары.
• Мы партиционируем сразу по двум колонкам (PARTITION BY user_id, plan_id),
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
Задача: Таблица employees (id, name, department_id, salary). Для каждого сотрудника вывести его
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
Задача: Есть пользователи users (id, email) и их адреса доставки user_addresses (id, user_id, city,
is_default, updated_at). У юзера может быть 5 адресов, может быть 0, а может быть 2 адреса с
is_default = true (из-за бага). Нужно вывести всех пользователей и ровно один самый актуальный адрес:
приоритет у is_default = true, а если таких несколько или нет вовсе — берём самый свежий по updated_at.
1. В PostgreSQL TRUE > FALSE, поэтому ORDER BY is_default DESC ставит записи с true на самый верх, а false (и NULL) вниз.
2. Условие AND pa.rn = 1 стоит внутри ON, а не в WHERE, чтобы не потерять пользователей, у которых вообще нет адресов!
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
Задача: Таблица кликов button_clicks (id, user_id, button_id, clicked_at). Юзеры нервно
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
Задача: Таблица заказов orders (id, user_id, country_code, amount, status). Посчитать общую выручку
каждого клиента по успешным заказам в разрезе стран и вывести топ-2 самых платящих клиентов в каждой стране.
• Многие лепят две CTE: в первой делают GROUP BY, во второй — окно. Но знание порядка выполнения SQL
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
Задача (на архитектуру и оптимизацию): У тебя 500 пользователей и 50 миллионов транзакций в
transactions (id, user_id, amount, created_at). Обычный ROW_NUMBER() OVER (PARTITION BY user_id
ORDER BY created_at DESC) WHERE rn = 1 сканирует и сортирует все 50 млн строк. Как забрать
последнюю транзакцию каждого пользователя за 5 миллисекунд с помощью LATERAL и индекса?
• Когда уникальных user_id мало (например, 500), а строк на каждого юзера сотни тысяч, ROW_NUMBER()
вынужден пересортировать всю гигантскую таблицу (Full Scan / Index Scan всей таблицы).
• LEFT JOIN LATERAL работает как цикл for в Go: для каждого из 500 юзеров база делает точечный прыжок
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