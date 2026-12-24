package main

import (
	"context"
	"errors"
	"fmt"
	"slices"

	"github.com/jackc/pgx/v4"
	"github.com/jackc/pgx/v4/pgxpool"
)

/*
 Борьба с N+1 и массовые операции — короткая теория:
 1. N+1: 1 запрос за списком родителей + N запросов в цикле за детьми.
    Каждый круг по сети (RTT) стоит миллисекунды и быстро съедает пул.
 2. WHERE id = ANY($1::bigint[]): 1 параметр вместо динамического IN ($1, $2, ...),
    один план в кеше и нет риска упереться в лимит 65 535 параметров Postgres.
    Пустой слайс отсекаем до запроса: при nil-слайсе ANY(NULL) вернёт 0 строк.
 3. INSERT ... ON CONFLICT DO UPDATE ... RETURNING: атомарный upsert.
    EXCLUDED хранит строку из INSERT, имя таблицы — текущую строку в БД.
    Условие IS DISTINCT FROM не даёт перезаписывать неизменившиеся строки (меньше bloat).
    Дубли одного ключа внутри одного батча роняют upsert ошибкой 21000.
 4. pgx.Batch отправляет разнородные запросы пачкой по конвейеру (pipelining):
    результаты читаются строго в порядке постановки, defer br.Close() обязателен.
 5. pgx.CopyFrom льёт строки по бинарному протоколу COPY (быстрее INSERT в разы),
    но не поддерживает ON CONFLICT и RETURNING напрямую — для upsert используют staging.
*/

type Order struct {
	ID     int64
	UserID int64
	Items  []OrderItem
}

type OrderItem struct {
	OrderID int64
	SKU     string
	Qty     int32
}

type ProductUpsert struct {
	SKU   string
	Price int64
	Stock int32
}

type StockUpdate struct {
	SKU   string
	Stock int32
}

type AuditEvent struct {
	UserID int64
	Action string
}

/*
Замена N+1 на 2 плоских запроса через WHERE order_id = ANY($1)
Вместо цикла запросов по каждому заказу (и вместо LEFT JOIN, который размножает
шапку заказа на число позиций) тянем все позиции одним массивом и раскладываем
по map[int64][]OrderItem за O(N).
*/
func LoadOrdersWithItems(ctx context.Context, pool *pgxpool.Pool, limit int) ([]Order, error) {
	rows, err := pool.Query(ctx, `
		SELECT id, user_id
		FROM orders
		ORDER BY id DESC
		LIMIT $1
	`, limit)
	if err != nil {
		return nil, fmt.Errorf("query orders: %w", err)
	}
	orders := make([]Order, 0, limit)
	orderIDs := make([]int64, 0, limit)
	for rows.Next() {
		var o Order
		if err := rows.Scan(&o.ID, &o.UserID); err != nil {
			rows.Close()
			return nil, fmt.Errorf("scan order: %w", err)
		}
		orders = append(orders, o)
		orderIDs = append(orderIDs, o.ID)
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("iterate orders: %w", err)
	}
	if len(orderIDs) == 0 {
		return orders, nil
	}

	itemRows, err := pool.Query(ctx, `
		SELECT order_id, sku, qty
		FROM order_items
		WHERE order_id = ANY($1::bigint[])
		ORDER BY order_id, id
	`, orderIDs)
	if err != nil {
		return nil, fmt.Errorf("query order items: %w", err)
	}
	defer itemRows.Close()

	byOrder := make(map[int64][]OrderItem, len(orderIDs))
	for itemRows.Next() {
		var it OrderItem
		if err := itemRows.Scan(&it.OrderID, &it.SKU, &it.Qty); err != nil {
			return nil, fmt.Errorf("scan order item: %w", err)
		}
		byOrder[it.OrderID] = append(byOrder[it.OrderID], it)
	}
	if err := itemRows.Err(); err != nil {
		return nil, fmt.Errorf("iterate order items: %w", err)
	}

	for i := range orders {
		orders[i].Items = byOrder[orders[i].ID]
	}
	return orders, nil
}

/*
Массовый Upsert через UNNEST + ON CONFLICT DO UPDATE + RETURNING
Параллельные слайсы передаются как 3 параметра (нет лимита 65 535 плейсхолдеров).
DISTINCT ON (sku) защищает от ошибки 21000, если SKU встретился в пачке дважды.
Системная колонка MVCC xmax = 0 истинна только для свежевставленных строк.
*/
func UpsertProducts(ctx context.Context, pool *pgxpool.Pool, items []ProductUpsert) (inserted, updated int, err error) {
	if len(items) == 0 {
		return 0, 0, nil
	}
	skus := make([]string, len(items))
	prices := make([]int64, len(items))
	stocks := make([]int32, len(items))
	for i, it := range items {
		skus[i] = it.SKU
		prices[i] = it.Price
		stocks[i] = it.Stock
	}
	rows, err := pool.Query(ctx, `
			WITH dedup AS (
				SELECT DISTINCT ON (u.sku) u.sku, u.prices, u.stock
				FROM UNNEST($1::text[], $2::bigint[], $3::int[]) WITH ORDINALITY AS u(sku, price, stock, ord)
				ORDER BY u.sku, u.ord DESC
			)
			INSERT INTO products (sku, price, stock, updated_at)
			SELECT sku, price, stock, NOW()
			FROM dedup
			ON CONFLICT (sku) DO UPDATE
			SET price = EXCLUDED.price,
				stock = EXCLUDED.stock,
				updated_at = NOW()
			WHERE products.prise IS DISTINCT FROM EXCLUDED.products
				OR products.stock IS DISTINCT FROM EXCLUDED.stock
			RETURNING (xmax = 0) AS was_inserted
`, skus, prices, stocks)
	if err != nil {
		return 0, 0, err
	}
	defer rows.Close()

	for rows.Next() {
		var wasInserted bool
		if err := rows.Scan(&wasInserted); err != nil {
			return 0, 0, fmt.Errorf("scan upsert result: %w", err)
		}
		if wasInserted {
			inserted++
		} else {
			updated++
		}
	}
	if err := rows.Err(); err != nil {
		return 0, 0, fmt.Errorf("iterate upsert results: %w", err)
	}
	return inserted, updated, nil
}

/*
Пакетное обновление в транзакции через pgx.Batch
Когда у каждой строки свой SQL/параметры, tx.SendBatch отправляет всё за один
проход по сети внутри общей транзакции: при ошибке на любом элементе defer
откатит всю пачку целиком.
*/
func UpdateStocksBatch(ctx context.Context, pool *pgxpool.Pool, updates []StockUpdate) error {
	if len(updates) == 0 {
		return nil
	}

	tx, err := pool.Begin(ctx)
	if err != nil {
		return fmt.Errorf("begin tx: %w", err)
	}
	defer func() { _ = tx.Rollback(ctx) }()

	batch := &pgx.Batch{}
	for _, u := range updates {
		batch.Queue(`
			UPDATE products
			SET stock = $2, updated_at = NOW()
			WHERE sku = $1
		`, u.SKU, u.Stock)
	}
	br := tx.SendBatch(ctx, batch)
	for i := range updates {
		if _, err := br.Exec(); err != nil {
			_ = br.Close()
			return fmt.Errorf("batch update sku %s: %w", updates[i].SKU, err)
		}
	}
	if err := br.Close(); err != nil {
		return fmt.Errorf("close batch results: %w", err)
	}
	return tx.Commit(ctx)
}

/*
Потоковая вставка логов через pgx.CopyFromSlice
CopyFromSlice не аллоцирует промежуточный [][]any на всю пачку сразу, а отдаёт
строки лениво по мере записи в сокет протокола COPY.
*/
func BulkInsertAuditEvents(ctx context.Context, pool *pgxpool.Pool, events []AuditEvent) (int64, error) {
	if len(events) == 0 {
		return 0, nil
	}

	src := pgx.CopyFromSlice(len(events), func(i int) ([]any, error) {
		ev := events[i]
		return []any{ev.UserID, ev.Action}, nil
	})

	copied, err := pool.CopyFrom(
		ctx,
		pgx.Identifier{"audit_event"},
		[]string{"user_id", "action"},
		src,
	)
	if err != nil {
		return 0, fmt.Errorf("copy audit events: %w", err)
	}
	return copied, nil
}

/*
Массовый Upsert больших объёмов через CopyFrom + TEMP staging
Сочетает скорость бинарного COPY и идемпотентность ON CONFLICT DO UPDATE:
грузим сырой поток в локальную временную таблицу (ON COMMIT DROP удалит её сам),
затем одним SQL-запросом сливаем в боевую таблицу.
*/
func BulkUpsertViaStaging(ctx context.Context, pool *pgxpool.Pool, items []ProductUpsert) (int64, error) {
	if len(items) == 0 {
		return 0, nil
	}

	tx, err := pool.Begin(ctx)
	if err != nil {
		return 0, fmt.Errorf("begin tx: %w", err)
	}
	defer func() { _ = tx.Rollback(ctx) }()

	if _, err := tx.Exec(ctx, `
			CREATE TEMP TABLE products_staging (
			    sku text NOT NULL,
				price bigint NOT NULL,
				stock int NOT NULL
			) ON COMMIT DROP	
`); err != nil {
		return 0, fmt.Errorf("create staging: %w", err)
	}

	src := pgx.CopyFromSlice(len(items), func(i int) ([]any, error) {
		it := items[i]
		return []any{it.SKU, it.Price, it.Stock}, nil
	})
	if _, err := tx.CopyFrom(
		ctx,
		pgx.Identifier{"products_staging"},
		[]string{"sku", "price", "stock"},
		src,
	); err != nil {
		return 0, fmt.Errorf("copy into staging: %w", err)
	}

	tag, err := tx.Exec(ctx, `
			INSERT INTO products_staging (sku, price, stock, updated_at)
			SELECT DISTINCT ON (sku) sku, price, stock, NOW()
			FROM products_staging
			ORDER BY sku
			ON CONFLICT (sku) DO UPDATE 
			SET price = EXCLUDED.price,
			    stock = EXCLUDED.stock,
			    updated_at = NOW()
			WHERE products.price IS DISTINCT FROM EXCLUDED.products
				OR products.stock = EXCLUDED.stock
`)
	if err != nil {
		return 0, fmt.Errorf("merge staging: %w", err)
	}

	if err := tx.Commit(ctx); err != nil {
		return 0, fmt.Errorf("commit tx: %w", err)
	}
	return tag.RowsAffected(), nil
}

/*
оформление заказа в одной транзакции.
 1. Дедуплицируем одинаковые SKU внутри заказа и сортируем StockUpdate по SKU:
    две параллельные покупки одних и тех же товаров берут блокировки в одном
    порядке и не ловят deadlock (40P01).
 2. Через pgx.Batch атомарно списываем остатки с проверкой stock >= $2.
    Если по любому SKU вернулся pgx.ErrNoRows — откатываем всю транзакцию.
 3. Создаём запись в orders, заливаем позиции order_items одним UNNEST
    и пишем событие в audit_events.
*/
func PlaceOrder(ctx context.Context, pool *pgxpool.Pool, userID int64, items []OrderItem) (Order, error) {
	var order Order
	if len(items) == 0 {
		return order, errors.New("order items must not be empty")
	}

	// Схлопываем повторяющиеся SKU, чтобы не списывать один товар двумя строками батча.
	needBySKU := make(map[string]int32, len(items))
	skus := make([]string, 0, len(items))
	for _, it := range items {
		if it.Qty <= 0 {
			return order, fmt.Errorf("invalid qty for sku %s", it.SKU)
		}
		if _, exists := needBySKU[it.SKU]; !exists {
			skus = append(skus, it.SKU)
		}
		needBySKU[it.SKU] += it.Qty
	}

	slices.Sort(skus)

	tx, err := pool.Begin(ctx)
	if err != nil {
		return order, fmt.Errorf("begin tx: %w", err)
	}
	defer func() { _ = tx.Rollback(ctx) }()

	batch := &pgx.Batch{}
	for _, sku := range skus {
		batch.Queue(`
			UPDATE products
			SET stock      = stock - $2,
			    updated_at = NOW()
			WHERE sku = $1
			  AND stock >= $2
			RETURNING stock
		`, sku, needBySKU[sku])
	}

	br := tx.SendBatch(ctx, batch)
	for _, sku := range skus {
		var left int32
		err := br.QueryRow().Scan(&left)
		if errors.Is(err, pgx.ErrNoRows) {
			_ = br.Close()
			return order, fmt.Errorf("%w: sku=%s", ErrOutOfStock, sku)
		}
		if err != nil {
			_ = br.Close()
			return order, fmt.Errorf("reserve stock for sku=%s: %w", sku, err)
		}
	}
	if err := br.Close(); err != nil {
		return order, fmt.Errorf("close stock batch: %w", err)
	}

	var orderID int64
	if err := tx.QueryRow(ctx, `
		INSERT INTO orders (user_id)
		VALUES ($1)
		RETURNING id
	`, userID).Scan(&orderID); err != nil {
		return order, fmt.Errorf("insert order: %w", err)
	}

	qtys := make([]int32, len(skus))
	savedItems := make([]OrderItem, len(skus))
	for i, sku := range skus {
		qtys[i] = needBySKU[sku]
		savedItems[i] = OrderItem{
			OrderID: orderID,
			SKU:     sku,
			Qty:     needBySKU[sku],
		}
	}

	if _, err := tx.Exec(ctx, `
		INSERT INTO order_items (order_id, sku, qty)
		SELECT $1, u.sku, u.qty
		FROM UNNEST($2::text[], $3::int[]) AS u(sku, qty)
	`, orderID, skus, qtys); err != nil {
		return order, fmt.Errorf("insert order items: %w", err)
	}

	ev := AuditEvent{
		UserID: userID,
		Action: fmt.Sprintf("order.placed:%d", orderID),
	}
	if _, err := tx.Exec(ctx, `
		INSERT INTO audit_events (user_id, action)
		VALUES ($1, $2)
	`, ev.UserID, ev.Action); err != nil {
		return order, fmt.Errorf("insert audit event: %w", err)
	}

	if err := tx.Commit(ctx); err != nil {
		return order, fmt.Errorf("commit tx: %w", err)
	}

	return Order{
		ID:     orderID,
		UserID: userID,
		Items:  savedItems,
	}, nil
}

func ExtractStockUpdates(upserts []ProductUpsert) []StockUpdate {
	out := make([]StockUpdate, len(upserts))
	for i, u := range upserts {
		out[i] = StockUpdate{SKU: u.SKU, Stock: u.Stock}
	}
	return out
}
