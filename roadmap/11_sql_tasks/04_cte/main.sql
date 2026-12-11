/*
Получение всего поддерева категорий (Вниз по дереву)
Задача: Таблица категорий маркетплейса categories (id, parent_id, name).
Найти саму категорию «Электроника» (id = 5) и все её вложенные подкатегории
любого уровня вложенности (Смартфоны -> iPhone -> Чехлы и т.д.).
Без рекурсии тебе пришлось бы делать LEFT JOIN 5 раз подряд (и всё равно
сломаться на 6-м уровне вложенности) или гонять запросы в цикле из Go.
*/
WITH RECURSIVE subcategories AS (
    SELECT
        id,
        parent_id,
        name,
        0 AS depth
    FROM categories
    WHERE id = 5

    UNION ALL

    SELECT
        c.id,
        c.parent_id,
        c.name,
        s.depth + 1
    FROM categories c
    JOIN subcategories s ON s.id = c.parent_id
    WHERE s.depth < 10
)
SELECT
    id,
    parent_id,
    name,
    depth
FROM subcategories;

/*
Построение «хлебных крошек» (Вверх по дереву)
categories (id, parent_id, name)
Задача: Пользователь открыл конкретный товар в самой глубокой подкатегории id = 42.
Нужно подняться от листа к корню и собрать полный путь для хлебных крошек: Электроника -> Смартфоны -> Apple.
Мы поднимаемся снизу вверх (step = 1 — это «Apple», step = 3 — это «Электроника»),
поэтому в STRING_AGG ставим ORDER BY step DESC, чтобы перевернуть путь от корня к листу.
*/
WITH RECURSIVE breadcrumbs AS (
    SELECT
        id,
        parent_id,
        name,
        1 AS step
    FROM categories
    WHERE id = 42

    UNION ALL

    SELECT
        c.id,
        c.parent_id,
        c.name,
        b.step + 1
    FROM categories c
    JOIN breadcrumbs b ON b.parent_id = c.id
)
SELECT
    STRING_AGG(name, ' -> ', ORDER BY step DESC) AS full_path
FROM breadcrumbs;

/*
Архивация старых логов за один запрос (DELETE ... RETURNING в CTE)
Задача: Таблица audit_logs (id, user_id, action, created_at) разрослась.
Нужно перенести все записи старше 90 дней в архивную таблицу audit_logs_archive
и удалить их из основной таблицы атомарно за один SQL-запрос.
Никаких промежуточных SELECT в память Go-приложения. Если INSERT упадёт
(например, кончится место), откатится и DELETE.
*/
WITH moved_rows AS (
    DELETE FROM audit_logs
    WHERE created_at < NOW()- INTERVAL '90 days'
    RETURNING id, user_id, action, created_at
)
INSERT INTO audit_logs_archive (id, user_id, action, created_at)
SELECT
        id,
        user_id,
        action,
        created_at
FROM moved_rows;

--Вариант 2
LOOP
    WITH moved_rows AS (
        DELETE FROM audit_logs
        WHERE id IN (
            SELECT id
            FROM audit_logs
            WHERE created_at < NOW() - INTERVAL '90 days'
            LIMIT 10000
        )
        RETURNING *
    )
    INSERT INTO audit_logs_archive SELECT * FROM moved_rows;

    IF NOT FOUND THEN EXIT; END IF;
END LOOP;

/*
Генерация календаря без пропусков (generate_series + CTE)
Задача: В таблице заказов orders (id, amount, created_at) в выходные дни продаж
не было (записей за эти даты в таблице нет). Нужно построить отчёт по выручке за
последние 7 дней так, чтобы дни без продаж выводились с суммой 0, а не пропадали из графика.
*/
WITH calendar AS (
    SELECT
        generate_series(
        CURRENT_DATE - INTERVAL '6 days',
        CURRENT_DATE,
        INTERVAL '1 days'
        )::date AS report_date
),
daily_orders AS (
    SELECT
        created_at::date AS order_date,
        SUM(amount) AS total_amount
    FROM orders
    WHERE created_at >= CURRENT_DATE - INTERVAL '6 days'
    ORDER BY created_at::date ASC
)
SELECT
    c.report_date,
    COALESCE(d.total_amount, 0) AS revenue
FROM calendar
LEFT JOIN daily_orders d ON d.order_rate = c.report_date
ORDER BY c.report_date ASC;

/*
Реферальная пирамида с начислением бонусов и защитой от циклов
Задача: Таблица пользователей users (id, referrer_id, username) и таблица покупок purchases
(id, user_id, amount). Пользователь id = 1 получает 10% от покупок рефералов 1-го уровня
(кого пригласил лично), 5% от 2-го уровня и 2% от 3-го уровня. Посчитать общий бонус
пользователя id = 1 (учесть, что в базе из-за бага могут быть циклические ссылки A -> B -> A).
Массив visited_path (ARRAY[1, id], далее rt.visited_path || u.id) и проверка NOT u.id = ANY(rt.visited_path)
гарантируют, что если кто-то пригласил сам себя или своего реферера, запрос не зависнет и не начислит бонусы дважды.
*/
WITH RECURSIVE referral_tree AS (
    SELECT
        id AS user_id,
        1 AS lvl,
        ARRAY[1, id] AS visited_path
    FROM users
    WHERE referrer_id = 1

    UNION ALL

    SELECT
        u.id AS user_id,
        rt.lvl + 1,
        rt.visited_path || u.id
    FROM users u
             JOIN referral_tree rt ON u.referrer_id = rt.user_id
    WHERE rt.lvl < 3
      AND NOT u.id = ANY(rt.visited_path)
)
SELECT
    COALESCE(SUM(
        p.amount * CASE rt.lvl
            WHEN 1 THEN 0.10
            WHEN 2 THEN 0.05
            WHEN 3 THEN 0.02
        END
    ), 0) AS total_bonus
FROM referral_tree rt
JOIN purchases p ON p.user_id = rt.user_id;

/*
Двухшаговый пайплайн через CTE (Средний чек выше среднего по рынку)
Есть таблица заказов orders (id, user_id, amount, status).
Найти всех пользователей (user_id), у которых личный средний чек по оплаченным заказам
(status = 'paid') строго выше, чем средний чек по всем оплаченным заказам в системе.
Вывести user_id и его user_avg_amount (округлённый до 2 знаков).
Чтобы сравнить средний чек каждого юзера с общим средним по всей таблице, нужно
сначала посчитать эти два показателя на разном уровне группировки, а потом соединить.
*/
WITH global_avg AS (
    SELECT
        AVG(amount) AS avg_amount
    FROM orders
    WHERE status = 'paid'
),
user_stats AS (
    SELECT
        user_id,
        AVG(amount) AS user_avg
    FROM orders
    WHERE status = 'paid'
    ORDER BY user_id
)
SELECT
    us.user_id,
    ROUND(us.user_avg, 2) AS user_avg_amount
FROM user_stats us
CROSS JOIN global_avg ga
WHERE us.user_avg > ga.avg_amount
ORDER BY user_avg_amount DESC;

/*
Дерево комментариев (Вниз по рекурсии)
Есть таблица комментариев под постом comments (id, parent_id, author_name, body).
У корневых комментариев parent_id IS NULL. У ответов на
комментарий в parent_id записан id родительского комментария.
Нужно для конкретного корневого комментария с id = 15 вытащить
сам этот комментарий и всю ветку ответов на него (любой вложенности),
указав уровень вложенности level (0 для самого комментария 15, 1 для
прямых ответов, 2 для ответов на ответы и т.д.).
*/
WITH RECURSIVE commit_thread AS (
    SELECT
        id,
        parent_id,
        author_name,
        body,
        0 AS lvl
    FROM comments
    WHERE id = 15

    UNION ALL

    SELECT
        c.id,
        c.parent_id,
        c.author_name,
        c.body,
        ct.lvl + 1
    FROM comments c
    JOIN commit_thread ct ON ct.id = c.parent_id
)
SELECT
    id,
    parent_id,
    author_name,
    body,
    level
FROM comment_thread
ORDER BY lvl ASC, id ASC;

/*
Управленческая цепочка вверх до CEO (Вверх по рекурсии)
Задача:
Есть таблица сотрудников employees (id, manager_id, name, position).
У генерального директора (CEO) manager_id IS NULL.
Сотрудник с id = 77 накосячил в продакшне. Нужно вывести всю цепочку его
руководителей снизу вверх до самого генерального директора (включая самого
сотрудника id = 77), чтобы знать, кого звать на разбор полётов.
*/
WITH RECURSIVE manager_chain AS (
    SELECT
        id,
        manager_id,
        name,
        position,
        0 AS step
    FROM employees
    WHERE id = 77

    UNION ALL

    SELECT
        e.id,
        e.manager_id,
        e.name,
        e.position,
        mc.step + 1
    FROM employees e
    JOIN manager_chain mc ON mc.manager_id = e.id
)
SELECT
    step,
    id,
    name,
    position
FROM manager_chain
ORDER BY step ASC

/*
Поиск «заброшенных» подкатегорий без активных товаров (WITH RECURSIVE + NOT EXISTS)
Есть таблица категорий categories (id, parent_id, name) и
таблица товаров products (id, category_id, is_active).
Нужно взять корневой раздел «Спорт» (id = 8), обойти все его дочерние категории любого
уровня вложенности и найти среди них те, в которых нет ни одного активного товара (is_active = true).
Здесь совмещаются две техники: рекурсивный обход поддерева вниз и правильная
фильтрация отсутствующих записей (NOT EXISTS, без ловушек NOT IN с NULL).
*/
WITH RECURSIVE sport_categories AS (
    SELECT
        id,
        name
    FROM categories
    WHERE id = 8

    UNION ALL

    SELECT
        c.id,
        c.name
    FROM categories c
    JOIN sport_categories sc ON sc.id = c.parent_id
)
SELECT
    sc.id AS category_id,
    sc.name AS category_name
FROM sport_categories sc
WHERE NOT EXISTS (
    SELECT 1
    FROM products p
    WHERE p.category_id = sc.id
      AND p.is_active = TRUE
);

/*
Конверсия «Регистрация -> Первая покупка за 7 дней» (Поэтапный пайплайн WITH ... AS)
Есть таблица пользователей users (id, registered_at) и
таблица заказов orders (id, user_id, status, created_at).
Нужно посчитать, сколько пользователей зарегистрировалось в ноябре
2026 года и какая доля из них (в процентах) успела оформить свой
первый оплаченный заказ (status = 'paid') в течение 7 дней после регистрации.
Нельзя просто сджойнить users и orders, иначе один юзер с 5 заказами
попадёт в подсчёт 5 раз. В одном CTE мы находим дату самой первой
покупки каждого юзера, а в следующем — сводим всё в итоговую метрику.
*/
WITH november_users AS (
    SELECT id, registered_at
    FROM users
    WHERE registered_at >= '2026-11-01'
      AND registered_at < '2026-12-01'
),
first_purchases AS (
    SELECT
        user_id,
        MIN(created_at) AS first_paid_at
    FROM orders
    WHERE status = 'paid'
    GROUP BY user_id
     )
SELECT
    COUNT(nu.id) AS registered_count,
    COUNT(fp.user_id) FILTER (
        WHERE fp.first_paid_at <= nu.registered_at + INTERVAL '7 days'
    ) AS converted_7d_count,
    ROUND(
        100.0 * COUNT(fp.user_id) FILTER (
            WHERE fp.first_paid_at <= nu.registered_at + INTERVAL '7 days'
        ) / NULLIF(COUNT(nu.id), 0),
        2
    ) AS conversion_7d_pct
FROM november_users nu
LEFT JOIN first_purchases fp ON fp.user_id = nu.id;