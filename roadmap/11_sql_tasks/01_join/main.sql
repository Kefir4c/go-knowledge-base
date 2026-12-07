/*
Поиск товаров, которые ни разу не заказывали
Задача: Есть таблицы products (id, title) и order_items
(id, product_id, quantity). Найти все товары, которых нет ни в одном заказе.
Использую NOT EXISTS или LEFT JOIN ... WHERE oi.id IS NULL. NOT IN не использую, потому что при
наличии хотя бы одного NULL в product_id запрос вернет пустой результат из-за троичной логики SQL
*/
-- Способ 1: Через NOT EXISTS (самый надежный и быстрый)
SELECT p.id, p.title
FROM products p
WHERE NOT EXISTS (
    SELECT 1
    FROM order_items oi
    WHERE oi.product_id = p.id
);

-- Способ 2: Через LEFT JOIN (классика)
SELECT p.id, p.title
FROM products p
LEFT JOIN order_items oi ON oi.product_id = p.id
WHERE oi.id IS NULL;

/*
2: Вывести всех сотрудников и количество их закрытых задач за месяц
Задача: Есть employees (id, name) и tasks (id, assignee_id, status, closed_at). Нужно
вывести всех сотрудников (даже тех, кто закрыл 0 задач) и количество задач со статусом 'done'.
Условие фильтрации правой таблицы t.status = 'done' обязательно помещаю в секцию ON, чтобы
сохранить в выборке сотрудников без выполненных задач. А для подсчета использую
COUNT(t.id), а не COUNT(*), так как COUNT(*) посчитал бы строку с NULL справа как 1
*/
--фильтр по правой таблице (t.status = 'done') стоит внутри ON!
SELECT
    e.id,
    e.name,
    COUNT(t.id) AS done_tasks
FROM employees e
LEFT JOIN tasks t
    ON t.assignee_id = e.id
    AND t.status = 'done'
GROUP BY e.id,e.name;

/*
 Поиск «висячих» записей (Orphaned Records) и цепочка из нескольких LEFT JOIN
 В системе есть три таблицы: users (id, name), orders (id, user_id, status) и payments
 (id, order_id, paid_at). Нужно вывести всех пользователей (id, name), количество их
 заказов и количество оплаченных заказов (учитывая, что у одного заказа может быть
 максимум 1 платеж в payments, а у юзера может вообще не быть ни заказов, ни платежей)
 Если в цепочке таблиц первый джойн — LEFT JOIN, то все последующие джойны, зависящие
 от его колонок, тоже обязаны быть LEFT JOIN. Обычный INNER JOIN после LEFT JOIN
 отфильтрует все NULL-строки и превратит всю цепочку во внутреннее соединение
*/
SELECT
    u.id,
    u.name,
    COUNT(o.id) AS total_orders,
    COUNT(p.id) AS paid_orders
FROM users u
LEFT JOIN orders o AS o.user_id = u.id
LEFT JOIN payments p AS p.order_id = o.id
GROUP BY u.id, u.name;

/*

Двусторонняя сверка данных (FULL OUTER JOIN + IS DISTINCT FROM)
Задача: Есть таблица платежей в нашем сервисе payments (tx_id, amount) и выписка из банка
bank_statement (tx_id, amount). Найти за один проход все расхождения: платежи, которые
есть только у нас, только в банке, или где не совпадает сумма (учитывая, что amount может быть NULL
Для двустороннего поиска расхождений между двумя источниками использую FULL OUTER JOIN, а для
сравнения колонок, в которых допускается NULL, применяю IS DISTINCT FROM вместо обычного !=
*/
SELECT
    COALESCE(p.tx_id, b.tx_id) AS tx_id,
    p.amount AS service_amount,
    b.amount AS bank_amount,
    CASE
        WHEN p.tx_id IS NULL THEN 'ONLY_IS_BANK'
        WHEN b.tx_id IS NULL THEN 'ONLY_IS_SERVICE'
        ELSE 'ALWAYS_DIFF'
    END AS status
FROM payments p
FULL OUTER JOIN bank_statement b ON b.tx_id = p.tx_id
WHERE p.tx_id IS NULL
    OR b.tx_id IS NULL
    OR p.amount IS DISTINCT FROM b.amount


/*
Физика выполнения JOIN в PostgreSQL (3 алгоритма планировщика)
Задача: На собесе дают два запроса на таблицах по 50 млн строк и спрашивают,
какой физический алгоритм соединения выберет планировщик Postgres и почему:
Планировщик выбирает между Nested Loop (для точечных выборок по индексу),
Hash Join (для больших несортированных таблиц — здесь критичен параметр
work_mem, чтобы хэш не ушел на диск) и Merge Join (когда оба потока
уже отсортированы по ключу)
*/
-- 1. Nested Loop Join (Вложенный цикл)
-- Выбирается, когда слева мало строк (например, 10 юзеров по фильтру),
-- а справа есть B-Tree индекс на user_id.
-- Сложность: O(N * log M).
SELECT u.name, o.total
FROM users u
         JOIN orders o ON o.user_id = u.id
WHERE u.id = ANY(ARRAY[1, 2, 3, 4, 5]);

-- 2. Hash Join (Хэш-соединение)
-- Выбирается при соединении больших несортированных выборок.
-- Postgres строит в RAM (work_mem) хэш-таблицу по меньшей
-- таблице и прогоняет по ней большую за 1 проход.
-- Сложность: O(N + M). Важно: если хэш-таблица не влезает в work_mem, она
-- сбрасывается во временные файлы на диск (Batches > 1) и запрос резко замедляется!
SELECT u.city, SUM(o.total)
FROM users u
         JOIN orders o ON o.user_id = u.id
GROUP BY u.city;

-- 3. Merge Join (Соединение слиянием)
-- Выбирается, если обе таблицы уже отсортированы по ключу соединения (например, читаются из B-Tree индексов).
-- Идет двумя указателями параллельно, не тратя память на хэш-таблицу.

/*
Ловушка «Умножения строк» (Cartesian Explosion) при JOIN двух таблиц «один-ко-многим»
Задача: Классический сеньорский баг на собесах и в проде. У пользователя (users) есть 2 заказа
(orders) по 1000 руб. каждый, и 3 обращения в поддержку (tickets). Junior написал один запрос
с двумя LEFT JOIN, чтобы посчитать сумму заказов и число тикетов за раз — и сумма заказов
внезапно утроилась (6000 вместо 2000)! Почему так вышло и как исправить?
Нельзя напрямую джойнить две независимые таблицы со связью 1:N к одной родительской таблице
и делать по ним SUM или COUNT — возникает декартово размножение строк (N × M), которое
завышает агрегаты. Решение — сначала сгруппировать каждую дочернюю таблицу по внешнему
ключу в отдельных CTE, приведя их к связи 1:1, а затем безопасно сджойнить
*/

-- БАГ: из-за двух независимых связей "1 ко многим" (2 заказа × 3 тикета)
-- промежуточная таблица размножается до 6 строк, и SUM(o.amount) считается 3 раза!
SELECT u.id, SUM(o.amount), COUNT(t.id)
FROM users u
LEFT JOIN orders o AS o.user_id = u.id
LEFT JOIN tickets t AS t.user_id = u.id
GROUP BY u.id;

-- ПРАВИЛЬНО: предварительно агрегируем каждую таблицу в CTE (или подзапросе)
-- до уровня 1 строка = 1 user_id, и только потом склеиваем!
WITH user_orders AS (
    SELECT user_id, SUM(amount) AS total_amount
    FROM orders
    GROUP BY user_id
),
user_tickets AS (
    SELECT user_id, COUNT(*) AS tickets_count
    FROM tickets
    GROUP BY user_id
)
SELECT
    u.id,
    COALESCE(uo.total_amount, 0) AS total_amount
    COALESCE(ut.tickets_count, 0) AS tickets_count
FROM user u
LEFT JOIN user_orders uo AS uo.user_id = u.id
LEFT JOIN user_tickets ut AS ut.user_id = u.id

/*

Отчет по складам и зависшим товарам

Схема таблиц:
• warehouses (id BIGINT PRIMARY KEY, city TEXT, is_active BOOLEAN)
• shipments (id BIGINT PRIMARY KEY, warehouse_id BIGINT NULL, status TEXT, created_at TIMESTAMPTZ)
(Статусы отгрузок status: 'delivered', 'in_transit', 'canceled'. Поле
warehouse_id может быть NULL, если отгрузка еще не привязана к складу).

Условие задачи:
Напиши один SQL-запрос, который вернет id и city всех активных складов (is_active = true), у которых:
1. В декабре 2026 года (created_at >= '2026-12-01') не было ни одной доставленной отгрузки (status = 'delivered').
2. При этом выведи третьей колонкой общее количество отмененных отгрузок (status =
'canceled') по этому складу за всё время (если их не было — должен вывестись 0).
*/
SELECT
    w.id,
    w.city,
    COUNT(*) FILTER (WHERE s.status = 'canceled') AS canceled_all_time,
    COUNT(*) FILTER (WHERE s.status = 'in_transit') AS in_transit_now
FROM warehouses w
LEFT JOIN shipments s ON s.warehouse_id = w.id
WHERE is_active = true
    AND NOT EXISTS(
        SELECT 1
        FROM shipments s2
        WHERE s2.warehouse_id = w.id
            AND s2.status = 'delivered'
            AND s2.created_at >= '2026-12-01'
)
GROUP BY w.id, w.city;