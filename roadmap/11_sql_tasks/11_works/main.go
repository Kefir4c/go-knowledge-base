package main

import (
	"context"
	"errors"
	"fmt"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
)

/*
Очередь воркеров на БД (FOR UPDATE SKIP LOCKED) — короткая теория:
1. Обычный FOR UPDATE заставляет соседние воркеры ждать освобождения строк —
   параллельность исчезает. SKIP LOCKED молча пропускает уже заблокированные
   строки и сразу отдаёт следующие свободные задачи.
2. Короткая транзакция захвата (pending -> processing) лучше удержания FOR UPDATE
   на время сетевого вызова: коннект из pgxpool занят микросекунды, а не секунды.
3. Доставка at-least-once: если воркер упал по OOM/SIGKILL или не уложился
   в locked_until, задачу заберёт другой воркер -> обработчик обязан быть идемпотентным.
4. Частичные индексы держат выборку в памяти независимо от числа старых задач:
   CREATE INDEX idx_jobs_pending ON jobs (run_at ASC, id ASC) WHERE status = 'pending';
   CREATE INDEX idx_jobs_stuck   ON jobs (locked_until ASC) WHERE status = 'processing';
*/

var ErrLeaseLost = errors.New("job lease lost")

type Job struct {
	ID       int64
	TenantID int64
	Payload  []byte
	Attempts int32
}
type HandlerFunc func(ctx context.Context, job Job) error

/*
Атомарный захват одной задачи (CTE + FOR UPDATE SKIP LOCKED)
У UPDATE в Postgres нет собственного ORDER BY ... LIMIT 1.
CTE фиксирует ровно одну свободную строку, переводит её в processing и сразу
увеличивает attempts: даже при SIGKILL счётчик попыток не потеряется.
*/
func ClaimOne(ctx context.Context, pool *pgxpool.Pool, workerID string, lease time.Duration) (*Job, error) {
	const query = `
			WITH next_job AS (
					SELECT id
					FROM jobs
					WHERE status = 'pending'
						AND run_at <= NOW()
					ORDER BY id ASC, run_at ASC
                    LIMIT 1
					FOR UPDATE SKIP LOCKED
			)
            UPDATE jobs j
            SET status = 'processing'
                locked_by = $1
				locked_until = NOW() + $2::interval
            	attempts     = j.attempts + 1,
		    	updated_at   = NOW()
			FROM next_job
			WHERE j.id = next_job.id
			RETURNING j.id, j.tenant_id, j.payload, j.attempts
	`
	var job Job
	err := pool.QueryRow(ctx, query, workerID, lease).Scan(
		&job.ID,
		&job.TenantID,
		&job.Payload,
		&job.Attempts,
	)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, fmt.Errorf("claim one job: %w", err)
	}
	return &job, nil
}

/*
Завершение задачи с проверкой владельца аренды (fencing token)
Если старый воркер подвис, аренда истекла и задачу уже взял другой воркер,
проверка locked_by = $2 не даст старому воркеру перезаписать чужой результат.
*/
func CompleteJob(ctx context.Context, pool *pgxpool.Pool, jobID int64, workerID string) error {
	tag, err := pool.Exec(ctx, `
			UPDATE jobs
            SET status = 'done'
				locked_by    = NULL,
		    	locked_until = NULL,
		    	finished_at  = NOW(),
		    	updated_at   = NOW()
            WHERE id = $1
			  AND status = 'processing'
			  AND locked_by = $2
	`, jobID, workerID)
	if err != nil {
		return fmt.Errorf("complete job %d: %w", jobID, err)
	}
	if tag.RowsAffected() == 0 {
		return ErrLeaseLost
	}
	return nil
}

/*
Пакетный захват N задач за один сетевой раунд-трип
Снижает нагрузку на сеть и конкуренцию за верхнюю часть индекса idx_jobs_pending.
UPDATE ... FROM ... RETURNING не гарантирует порядок строк из CTE.
*/
func ClaimBatch(ctx context.Context, pool *pgxpool.Pool, workerID string, batchSize int, lease time.Duration) ([]Job, error) {
	if batchSize < 1 {
		return nil, nil
	}
	const query = `
			WITH picked AS (
					SELECT id
 					FROM jobs
					WHERE status = 'pending'
                  		AND run_at <= NOW()
					ORDER BY id ASC, run_at ASC
					LIMIT $1
                 	FOR UPDATE SKIP LOCKED
			)
			UPDATE jobs j
 			SET status = 'processing'
			 	locked_by    = $2
 				locked_until = NOW() + $3::interval
				attempts     = j.attempts + 1,
				updated_at   = NOW()
			FROM picked
			WHERE j.id = picked.id
			RETURNING j.id, j.tenant_id, j.payload, j.attempts
`

	rows, err := pool.Query(ctx, query, batchSize, workerID, lease)
	if err != nil {
		return nil, fmt.Errorf("claim batch: %w", err)
	}
	defer rows.Close()

	jobs := make([]Job, 0, batchSize)
	for rows.Next() {
		var job Job
		if err := rows.Scan(&job.ID, &job.TenantID, &job.Payload, &job.Attempts); err != nil {
			return nil, fmt.Errorf("scan job: %w", err)
		}
		jobs = append(jobs, job)
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("iterate jobs: %w", err)
	}
	return jobs, nil
}

/*
Retry с экспоненциальной задержкой и Dead Letter Queue ('dead')
При достижении max_attempts "отравленная" задача уходит в 'dead', чтобы
не крутиться в очереди бесконечно. Проверка locked_by защищает от гонки.
*/
func FailJob(ctx context.Context, pool *pgxpool.Pool, jobID int64, workerID string, cause error) error {
	tag, err := pool.Exec(ctx, `
			UPDATE jobs
            SET status = CASE
            				WHEN attempts > max_attempts THEN 'dead'
			                ELSE 'pending'
						 END,
                run_at = CASE
                 			WHEN attempts > max_attempts THEN run_at
			                ELSE NOW() + (INTERVAL '5 seconds' * POWER(2, LEAST(attempts, 10)))
						 END,
                locked_by    = NULL,
		    	locked_until = NULL,
		    	last_error   = $3,
		    	updated_at   = NOW()
			WHERE id = $1
				AND status = 'processing'
			    AND locked_by = $2
`, jobID, workerID, cause.Error())
	if err != nil {
		return fmt.Errorf("fail job %d: %w", jobID, err)
	}
	if tag.RowsAffected() == 0 {
		return ErrLeaseLost
	}
	return nil
}

/*
Возврат просроченных задач (Reaper после падения пода)
SKIP LOCKED нужен и здесь: несколько реплик сервиса могут запустить Reaper
одновременно и не будут мешать друг другу
*/
func RequeueExpired(ctx context.Context, pool *pgxpool.Pool, limit int) (int64, error) {
	tag, err := pool.Exec(ctx, `
			WITH expired AS (
				SELECT id
				FROM jobs
				WHERE status = 'processing'
					AND locked_until < NOW()
                ORDER BY locked_until ASC
				LIMIT $1
 				FOR UPDATE SKIP LOCKED
			)
			UPDATE jobs j
            SET status = CASE
							WHEN j.attempts >= j.max_attempts THEN 'dead'
                            ELSE 'pending'
						 END,
				run_at       = NOW(),
		    	locked_by    = NULL,
		    	locked_until = NULL,
		    	updated_at   = NOW()
			FROM expired
			WHERE j.id = expired.id
`)
	if err != nil {
		return 0, fmt.Errorf("requeue expired jobs: %w", err)
	}
	return tag.RowsAffected(), nil
}

/*
Продление аренды (lease) для долгой задачи + ручной перезапуск DLQ.
 1. Если задача обрабатывается дольше базового lease (например, генерация отчёта),
    воркер вызывает ExtendJobLease раз в lease/2. Проверка locked_by = $2
    гарантирует, что задачу не продлит воркер, который уже потерял владение.
 2. Когда разработчик починил баг, из-за которого задачи улетели в 'dead',
    RetryDeadJob безопасно возвращает их в 'pending' со сброшенным счётчиком attempts.
*/
func ExtendJobLease(ctx context.Context, pool *pgxpool.Pool, jobID int64, workerID string, extra time.Duration) error {
	tag, err := pool.Exec(ctx, `
		UPDATE jobs
		SET locked_until = NOW() + $3::interval,
		    updated_at   = NOW()
		WHERE id = $1
		  AND status = 'processing'
		  AND locked_by = $2
	`, jobID, workerID, extra)
	if err != nil {
		return fmt.Errorf("extend lease for job %d: %w", jobID, err)
	}
	if tag.RowsAffected() == 0 {
		return ErrLeaseLost
	}
	return nil
}
func RetryDeadJobs(ctx context.Context, pool *pgxpool.Pool, jobIDs []int64) (int64, error) {
	if len(jobIDs) == 0 {
		return 0, nil
	}

	tag, err := pool.Exec(ctx, `
		UPDATE jobs
		SET status       = 'pending',
		    attempts     = 0,
		    run_at       = NOW(),
		    locked_by    = NULL,
		    locked_until = NULL,
		    last_error   = NULL,
		    updated_at   = NOW()
		WHERE id = ANY($1::bigint[])
		  AND status = 'dead'
	`, jobIDs)
	if err != nil {
		return 0, fmt.Errorf("retry dead jobs: %w", err)
	}
	return tag.RowsAffected(), nil
}
