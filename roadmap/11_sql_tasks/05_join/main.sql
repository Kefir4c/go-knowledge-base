/*
Сотрудники, зарабатывающие больше своего начальника (SELF JOIN)
Таблица employees (id, name, manager_id, salary). Найти имена сотрудников,
 чья зарплата строго выше зарплаты их непосредственного руководителя.
Мы присоединяем таблицу employees саму к себе, сопоставляя manager_id
 подчинённого с id его начальника. У генерального директора manager_id IS NULL,
 поэтому обычный INNER JOIN автоматически отсечёт его.
*/
SELECT
    emp.id AS employee_id,
    emp.name AS employee_name,
    emp.salary AS employee_salary,
    mgr.name AS manager_name,
    mgr.salary AS manager_salary
FROM employees emp
JOIN employees mgr ON mgr.id = emp.manager_id
WHERE emp.salary > mgr.salary;

/*
Поиск пар пользователей из одного города без дублей (SELF JOIN + <)
Таблица users (id, username, city). Нужно составить список всех уникальных
 пар пользователей, живущих в одном городе, чтобы предложить им познакомиться.
Пары (Иван, Олег) и (Олег, Иван) считаются одинаковыми и не должны дублироваться.
u1.id < u2.id: Это гарантирует, что человек не попадёт в пару сам с собой
(1 < 1 — ложь) и пара (1, 5) попадёт в выборку, а зеркальная (5, 1) — нет.
*/
SELECT
    u1.city,
    u1.username AS user_1,
    u2.username As user_2
FROM users u1
JOIN users u2 ON u2.city = u1.city
WHERE u1.id < u2.id;

/*
Топ-3 последних заказа для каждого активного клиента (LEFT JOIN LATERAL)
Есть таблица users (id, email, is_active) и огромная таблица orders (id, user_id, amount,
 created_at) с индексом (user_id, created_at DESC). Для всех активных пользователей вывести
 до 3 их  самых свежих заказов. Если заказов у юзера нет — он всё равно должен остаться в списке.
Вместо громоздкой CTE с ROW_NUMBER() WHERE rn <= 3, Postgres просто пробегает по индексу
 для каждого активного юзера и берёт 3 верхние записи.
*/
SELECT
    u.id AS user_id,
    u.email,
    recent.id AS order_id,
    recent.amount,
    recent.created_at
FROM users u
LEFT JOIN LATERAL (
    SELECT
        id,
        amount,
        created_at
    FROM orders o
    WHERE o.user_id = u.id
    ORDER BY o.created_at DESC
    LIMIT 3
) recent ON TRUE
WHERE u.is_active = TRUE

/*
Товар с максимальной ценой в каждой категории через индекс (LATERAL)
Таблица категорий categories (id, title) и таблица товаров products (id, category_id,
name, price, is_available) (есть составной индекс (category_id, price DESC)). Вывести
каждую категорию и название самого дорогого товара из тех, что сейчас в наличии (is_available = true).
*/
SELECT
    c.id AS category_id,
    c.title AS category_title,
    top_prod.name AS most_expensive_product,
    top_prod.price
FROM categories c
LEFT JOIN LATERAL (
SELECT
    name,
    price
FROM products p
WHERE p.category_id = c.id
    AND p.is_available = TRUE
ORDER BY p.price DESC
LIMIT 1
) top_prod ON TRUE

/*
Поиск пересекающихся бронирований переговорных комнат (SELF JOIN на интервалах)
Таблица бронирований room_bookings (id, room_id, start_time, end_time). Из-за
 сбоя проверки в коде в базу попали пересекающиеся по времени брони для одной
 и той же комнаты. Найти все конфликтующие пары бронирований без дублей.
Два временных отрезка [A_start, A_end) и [B_start, B_end) пересекаются тогда
 и только тогда, когда начало первого строго меньше конца второго И конец
 первого строго больше начала второго. Строгие знаки < и > гарантируют,
 что стык в стык (10:00–11:00 и 11:00–12:00) конфликтом не считается!
*/
SELECT
    b1.room_id,
    b1.id AS booking_1_id,
    b1.start_time AS booking_1_start,
    b1.end_time AS booking_1_end,
    b2.id AS booking_2_id,
    b2.start_time AS booking_2_start,
    b2.end_time AS booking_2_end
FROM room_bookings b1
JOIN room_bookings b2 ON b2.room_id = b1.room_id
    AND b1.id < b2.id
    AND b1.start_time < b2.end_time
    AND b1.end_time > b2.start_time;

/*
Поиск товаров, которые чаще всего покупают вместе (SELF JOIN + агрегация)
Таблица позиций чека order_items (order_id, product_id). Найти топ-5 пар товаров, которые
чаще всего оказываются вместе в одном заказе (классический блок «С этим товаром покупают»).
Условие oi1.product_id < oi2.product_id снова спасает нас от двух багов: не даёт товару
сгруппироваться с самим собой и не считает корзину {Хлеб, Молоко} дважды как (Хлеб, Молоко) и (Молоко, Хлеб).
*/
SELECT
    oi1.product_id AS product_a,
    oi2.product_id AS product_b,
    COUNT(*) AS times_bought_together
FROM order_items oi1
JOIN order_items oi2 ON oi2.product_id = oi1.product_id
    AND oi1.product_id < oi2.product_id
GROUP BY oi1.product_id, oi2.product_id
ORDER BY times_bought_together DESC
LIMIT 5;

/*
Агрегация внутри LATERAL вместо GROUP BY по гигантской таблице
Есть 200 партнёров partners (id, name) и 100 млн кликов ad_clicks (id, partner_id, cost, created_at)
 (индекс (partner_id, created_at)). Нужно посчитать для каждого партнёра количество кликов и сумму
 расходов строго за последние 7 дней, не сканируя всю 100-миллионную таблицу через GROUP BY.
Обрати внимание: здесь использован CROSS JOIN LATERAL, а не LEFT JOIN, потому что внутри
 подзапроса стоят агрегатные функции COUNT(*) и SUM() без GROUP BY — такой подзапрос всегда
 возвращает ровно 1 строку (даже если кликов 0, он вернёт 0 и 0).
По производительности Postgres сделает 200 узких Index Only Scan по маленькому кусочку
 за 7 дней вместо тяжёлого HashAggregate по всей таблице.
*/

SELECT
    p.id,
    p.name,
    stats.clics_7d,
    stats.total_cost_7d
FROM partners p
CROSS JOIN LATERAL (
    SELECT
        COUNT(*) AS clics_7d
        COALESCE(SUM(cost), 0) AS total_cost_7d
    FROM ad_clicks ac
    WHERE ac.partner_id = p.id
      AND created_at >= NOW() - INTERVAL '7 days'
) stats;

/*
Цепочка LATERAL для пошаговых вычислений (Алиасы в одном SELECT)
В SQL нельзя переиспользовать алиас колонки из SELECT в соседней колонке того же SELECT
 (приходится копипастить длинные формулы или плодить вложенные подзапросы). Как с помощью
 цепочки CROSS JOIN LATERAL красиво посчитать выручку, вычесть налог 20%, вычесть комиссию
 шлюза 2.5% от суммы после налога и получить чистую прибыль?
Второй LATERAL (calc2) спокойно обращается к результату первого LATERAL (calc1.after_tax).
В Go-бэкенде и сложных финансовых расчётах этот паттерн заменяет три этажа подзапросов и
 полностью исключает копипасту формул.
*/
SELECT
    o.id AS order_id,
    o.gross_amount,
    calc1.after_tax,
    calc2.net_profit
FROM orders o
CROSS JOIN LATERAL (
    SELECT
        o.gross_amount * 0.80 AS after_tax
) calc1
CROSS JOIN LATERAL (
    SELECT
        ROUND(calc1.after_tax * 0.975, 2) AS net_profit
) calc2