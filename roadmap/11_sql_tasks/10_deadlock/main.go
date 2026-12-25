package main

import (
	"context"
	"errors"
	"fmt"
	"slices"
	"time"

	"github.com/jackc/pgconn"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
)

/*
Безопасное списание баланса и Deadlock — короткая теория:
1. На дефолтном Read Committed схема "SELECT balance -> if >= amount -> UPDATE"
   ломается под гонкой (Lost Update): оба запроса видят старый баланс и списывают дважды.
2. Пессимистичная блокировка (SELECT ... FOR UPDATE): вешает строчную блокировку
   до COMMIT/ROLLBACK. Хороша при высокой конкуренции и нескольких шагах (ledger, статусы).
3. Оптимистичная блокировка (version = version + 1): не держит блокировку во время
   расчётов/походов во внешний API. Если RowsAffected() == 0 — кто-то обновил строку раньше.
4. Deadlock (код Postgres 40P01): цикл ожидания (T1 держит A и ждёт B; T2 держит B и ждёт A).
   Лечится единым порядком блокировки строк (сортировка ID по возрастанию) и retry на 40P01.
5. Деньги храним в bigint (копейки/центы), не во float64.
*/

var (
	ErrInsufficientFunds = errors.New("insufficient funds")
	ErrConcurrentUpdate  = errors.New("concurrent balance update")
	ErrAccountNotFound   = errors.New("account not found")
)

type TransferLeg struct {
	AccountID int64
	Delta     int64
}

/*
Атомарное списание с одного счёта одним UPDATE
Самый быстрый вариант, если не нужно писать в соседние таблицы:
Postgres сам берёт строчную блокировку и перепроверяет balance >= $2
уже по актуальной закоммиченной версии строки (EvalPlanQual).
*/
func DebitAtomic(ctx context.Context, pool *pgxpool.Pool, accountID, amount int64) (int64, error) {
	if amount < 0 {
		return 0, errors.New("amount must be positive")
	}

	var NewBalance int64
	err := pool.QueryRow(ctx, `
		UPDATE accounts
		SET balance = balance - $2,
		 	updated_at = NOW()
		WHERE id = $1
			AND balance >= $2
		RETURNING balance
`, accountID, amount).Scan(&NewBalance)
	if errors.Is(err, pgx.ErrNoRows) {
		return 0, ErrInsufficientFunds
	}
	if err != nil {
		return 0, fmt.Errorf("debit atomic: %w", err)
	}
	return NewBalance, nil
}

/*
Пессимистичное списание (SELECT ... FOR UPDATE) + проводка в ledger
Когда нужно атомарно изменить баланс и записать историю в ledger_entries,
блокируем строку счёта до конца транзакции.
*/
func DebitWithLedger(ctx context.Context, pool *pgxpool.Pool, accountID, amount int64, ref string) error {
	if amount < 0 {
		return errors.New("amount must be positive")
	}

	tx,err:= pool.Begin(ctx)
	if err != nil {
		return fmt.Errorf("debit with ledger: %w", err)
	}
	defer func() {_ = tx.Rollback(ctx)}()

	var balance int64
	err = tx.QueryRow(ctx, `
			SELECT balance
 			FROM accounts
			WHERE id = $1
			FOR UPDATE
`, accountID).Scan($balance)
	if errors.Is(err, pgx.ErrNoRows) {
		return ErrAccountNotFound
	}
	if err != nil {
		return fmt.Errorf("lock account: %w", err)
	}
	if balance < amount {
		return ErrInsufficientFunds
	}

	if _, err := tx.Exec(ctx, `
			UPDATE account
			SET balance = balance - $2
				updated_at = NOW()
			WHERE id = $1
`, accountID, amount); err != nil {
		return fmt.Errorf("update account: %w", err)
	}

	if _, err:= tx.Exec(ctx, `
			INSERT INTO ledger_entries (account_id, delta, ref)
			VALUES ($1, $2, $3)
`, accountID, amount, ref); err != nil {
		return fmt.Errorf("insert ledger: %w", err)
	}
	return tx.Commit(ctx)
}

/*
Перевод между двумя счетами с защитой от Deadlock (сортировка ID)
Встречные переводы (1 -> 2 и 2 -> 1) всегда блокируют сначала min(id), потом max(id),
поэтому цикл ожидания не возникает. FOR NO KEY UPDATE слабее FOR UPDATE:
не мешает вставкам в дочерние таблицы, ссылающиеся на accounts(id) по FK.
*/
func TransferDeadlock(ctx context.Context, pool *pgxpool.Pool, fromID, toID, amount int64) error {
	if fromID == toID || amount < 0 {
		return errors.New("invalid transfer params")
	}

	ids:= []int64{fromID, toID}
	slices.Sort(ids)

	tx,err:= pool.Begin(ctx)
	if err != nil {
		return fmt.Errorf("begin tx: %w", err)
	}
	defer func(){_ = tx.Rollback(ctx)}()

	rows,err:= tx.Query(ctx, `
			SELECT balance
			FROM accounts
			WHERE id = ANY($1::bigint[])
			ORDER BY id ASC
			FOR NO KEY UPDATE
`, ids)
	if err != nil {
		return fmt.Errorf("lock accounts: %w", err)
	}

	balances:= make(map[int64]int64,len(ids))
	for rows.Next() {
		var id, bal int64
		if err := rows.Scan(&bal); err != nil {
			rows.Close()
			return fmt.Errorf("scan account: %w", err)
		}
		balances[id] = bal
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return fmt.Errorf("iterate accounts: %w", err)
	}
	if len(balances) != len(ids) {
		return ErrConcurrentUpdate
	}
	if balances[fromID] < amount {
		return ErrInsufficientFunds
	}

	if _, err:= tx.Exec(ctx, `
			UPDATE accounts
		    SET balance = CASE
				WHEN id = $1 THEN balance - $3
				WHEN id = $2 THEN balance + $3
			    END,
		    	updated_at = NOW()
		    WHERE id IN ($1, $2)			
`, fromID, toID, amount); err != nil {
		return fmt.Errorf("apply transfer: %w", err)
	}
	return tx.Commit(ctx)
}

/*
Оптимистичная блокировка (version = version + 1) с retry в Go
Удобна, когда конфликты редки и между чтением и записью есть расчёты/валидация,
на время которых не хочется держать открытую транзакцию и строчную блокировку.
*/
func DebitOptimistic(ctx context.Context, pool *pgxpool.Pool, accountID, amount int64, maxRetries int) error {
	if amount < 0 {
		return errors.New("amount must be positive")
	}
	if maxRetries <= 0 {
		maxRetries = 3
	}
	for attempt:= 0; attempt < maxRetries; attempt++{
		var balance,version int64
		err:= pool.QueryRow(ctx, `
				SELECT balance, version
 				FROM accounts
				WHERE id = $1
	`, accountID).Scan(&balance, &version)
	if errors.Is(err, pgx.ErrNoRows) {
		return ErrAccountNotFound
	}
	if err != nil {
		return fmt.Errorf("read account: %w", err)
	}
	if balance < amount {
		return ErrInsufficientFunds
	}

	tag,err:= pool.Exec(ctx, `
			UPDATE accounts
 			SET balance = balance - $2
				version = version + 1
 			    updated_at = NOW()
 			WHERE id = $1
			  AND version = $3
			  AND balance >= $2
	`, accountID, amount,version)
	if err != nil {
		return fmt.Errorf("optimistic debit: %w", err)
	}
	if tag.RowsAffected() == 1{
		return nil
	}
	}
	return ErrConcurrentUpdate
}

/*
Ограничение ожидания блокировки (SET LOCAL lock_timeout)
Если горячий счёт (например, системный кошелёк мерчанта) уже заблокирован,
без lock_timeout запрос может висеть минутами и выжрать весь pgxpool.
SET LOCAL действует строго до конца текущей транзакции и не портит коннект в пуле.
*/
func DebitFailFast(ctx context.Context, pool *pgxpool.Pool, accountID, amount int64) error {
	tx, err:= pool.Begin(ctx)
	if err != nil {
		return fmt.Errorf("begin tx: %w", err)
	}
	defer func(){_ = tx.Rollback(ctx)}()

	if _, err:= tx.Exec(ctx, `SET LOCAL lock_timeout = '500ms'`); err != nil {
		return fmt.Errorf("set lock_timeout: %w", err)
	}

	var balance int64
	err := tx.QueryRow(ctx, `
				SELECT balance
				FROM accounts
				WHERE id = $1
				FOR NO KEY UPDATE
	`, accountID).Scan(&balance)
	if err != nil {
		var pgErr *pgconn.PgError
		if errors.As(err, &pgErr) && pgErr.Code == "55P03" {
			return ErrConcurrentUpdate
		}
		return fmt.Errorf("lock account: %w", err)
	}

	if balance < amount {
		return ErrInsufficientFunds
	}

	if _, err := tx.Exec(ctx, `
		UPDATE accounts
		SET balance    = balance - $2,
		    updated_at = NOW()
		WHERE id = $1
	`, accountID, amount); err != nil {
		return fmt.Errorf("update balance: %w", err)
	}
	return tx.Commit(ctx)
}

/*
Мульти-проводка (сплит-платёж на N счетов) + retry на 40P01/40001
1. Схлопываем повторяющиеся AccountID и сортируем уникальные ID по возрастанию.
2. Блокируем все счета одним запросом ORDER BY id ASC FOR NO KEY UPDATE.
3. Оборачиваем выполнение в retry-хелпер на случай внешнего deadlock (40P01)
   или serialization_failure (40001) с учётом отмены ctx.
*/
func ExecuteSplitTransfer(ctx context.Context, pool *pgxpool.Pool, legs []TransferLeg) error {
	if len(legs) == 0 {
		return errors.New("empty legs")
	}

	deltaByAccount := make(map[int64]int64, len(legs))
	ids := make([]int64, 0, len(legs))
	var sum int64
	for _, leg := range legs {
		if _, ok := deltaByAccount[leg.AccountID]; !ok {
			ids = append(ids, leg.AccountID)
		}
		deltaByAccount[leg.AccountID] += leg.Delta
		sum += leg.Delta
	}
	if sum != 0 {
		return errors.New("split transfer must balance to zero")
	}
	slices.Sort(ids)

	deltas := make([]int64, len(ids))
	for i, id := range ids {
		deltas[i] = deltaByAccount[id]
	}

	return retryTx(ctx, pool, 3, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `
			SELECT id, balance
			FROM accounts
			WHERE id = ANY($1::bigint[])
			ORDER BY id ASC
			FOR NO KEY UPDATE
		`, ids)
		if err != nil {
			return fmt.Errorf("lock split accounts: %w", err)
		}

		found := 0
		for rows.Next() {
			var id, bal int64
			if err := rows.Scan(&id, &bal); err != nil {
				rows.Close()
				return fmt.Errorf("scan split account: %w", err)
			}
			found++
			if bal+deltaByAccount[id] < 0 {
				rows.Close()
				return fmt.Errorf("%w: account=%d", ErrInsufficientFunds, id)
			}
		}
		rows.Close()
		if err := rows.Err(); err != nil {
			return fmt.Errorf("iterate split accounts: %w", err)
		}
		if found != len(ids) {
			return ErrAccountNotFound
		}
		_, err = tx.Exec(ctx, `UPDATE accounts a SET balance = a.balance + u.delta, updated_at = NOW() FROM UNNEST($1::bigint[], $2::bigint[]) AS u(id, delta) WHERE a.id = u.id, ids, deltas`)
		return err
	})
}
func retryTx(ctx context.Context, pool *pgxpool.Pool, maxAttempts int, fn func(pgx.Tx) error) error {
	for attempt := 0; attempt < maxAttempts; attempt++ {
		tx, err := pool.Begin(ctx)
		if err != nil {
			return fmt.Errorf("begin tx: %w", err)
		}
		err = fn(tx)
		if err == nil {
			err = tx.Commit(ctx)
		}
		if err != nil {
			_ = tx.Rollback(ctx)
		}
		if err == nil {
			return nil
		}
		var pgErr *pgconn.PgError
		retryable := errors.As(err, &pgErr) && (pgErr.Code == "40P01" || pgErr.Code == "40001")
		if !retryable || attempt == maxAttempts-1 {
			return err
		}
		timer := time.NewTimer(time.Duration(attempt+1) * 20 * time.Millisecond)
		select {
		case <-ctx.Done():
			timer.Stop()
			return ctx.Err()
		case <-timer.C:
		}
	}
	return nil
}