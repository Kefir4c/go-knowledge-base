package main

import (
	"context"
	"errors"
	"fmt"
	"runtime/debug"
	"time"

	"golang.org/x/sync/errgroup"
)

/*
(Concurrency + Память)
Посмотри на этот код. Разработчик хотел запустить 5 параллельных запросов
к внешнему API с общим таймаутом 100 мс и забрать первый пришедший ответ.
*/
/*
func fetchFastest(ctx context.Context, urls []string) string {
	ctx, cancel := context.WithTimeout(ctx, 100*time.Millisecond)
	defer cancel()

	ch := make(chan string, len(urls))

	for _, url := range urls {
		go func() {
			select {
			case <-ctx.Done():
				return
			case <-time.After(200 * time.Millisecond):
				ch <- "response from " + url
			}
		}()
	}
	select {
	case res := <-ch:
		return res
	case <-ctx.Done():
		return "timeout"
	}
}
*/

/*
(Каналы + Concurrency)
Разработчик пишет объединение двух каналов (Fan-in) и запускает его на 8-ядерном сервере:
*/
/*
func merge(ch1, ch2 <-chan int) <-chan int {
	out := make(chan int)

	go func() {
		defer close(out)
		for ch1 != nil || ch2 != nil {
			select {
			case v, ok := <-ch1:
				if !ok {
					ch1 = nil
					continue
				}
				out <- v
			case v, ok := <-ch2:
				if !ok {
					ch2 = nil
					continue
				}
				out <- v
			}
		}
	}()
	return out
}
*/

/*
(Concurrency + Примитивы sync / Memory Model)
Половина пути пройдена! Посмотри на этот код:
*/
/*
type paddedCounter struct {
	val atomic.Int64
	_   [56]byte
}

type FastStats struct {
	shards []paddedCounter
}

func NewFastStats() *FastStats {
	n := runtime.GOMAXPROCS(0)
	return &FastStats{
		shards: make([]paddedCounter, n),
	}
}

func (f *FastStats) Inc(workerID int) {
	f.shards[workerID].val.Add(1)
}

func (s *FastStats) Value() int64 {
	var total int64
	for i := range s.shards {
		total += s.shards[i].val.Load()
	}
	return total
}

func main() {
	stats := NewFastStats()
	workers := runtime.GOMAXPROCS(0)
	totalTasks := 100_000_000
	tasksPerWorker := totalTasks / workers

	var wg sync.WaitGroup
	for w := range workers {
		wg.Go(func() {
			for range tasksPerWorker {
				stats.Inc(w)
			}
		})
	}

	wg.Wait()
	fmt.Println("Total:", stats.Value())
}
*/

/*
(defer + Замыкания + Именованный возврат)
Посмотри на этот код:
*/
/*
func calc() (result int) {
	result = 1

	defer func(x int) {
		result += x
	}(result)

	result = 5
	return result * 2
}
*/

/*
(map + Память + Конкурентность)
Двигаемся дальше! Посмотри на этот фрагмент кода:
*/
/*
type User struct {
	Name string
}

func main() {
	m := make(map[string]User)
	m["alex"] = User{Name: "Alex"}

	// Строка A:
	m["alex"].Name = "Bob"

	// Строка B:
	ptr := &m["alex"]
}
*/

/*

(sync.Pool + Оптимизация памяти)
Двигаемся дальше! Представь, что на код-ревью junior-разработчик
принес такой код для оптимизации HTTP-сервера:
*/
/*
var bufPool = sync.Pool{
	New: func() any {
		return new(bytes.Buffer)
	},
}

func BuildResponse(data []byte) string {
	buf := bufPool.Get().(*bytes.Buffer)
	buf.Write(data)
	res := buf.String()
	bufPool.Put(buf)
	return res
}
*/

/*
(HTTP + Graceful Shutdown + Ошибки)
Почти на финише! Посмотри на этот фрагмент запуска HTTP-сервера при деплое в Kubernetes:
*/
/*
func main() {
	srv := &http.Server{Addr: ":8080", Handler: myMux()}

	go func() {
		if err := srv.ListenAndServe(); err != nil {
			log.Fatalf("server failed: %v", err)
		}
	}()

	quit := make(chan os.Signal, 1)
	signal.Notify(quit, syscall.SIGTERM, syscall.SIGINT)
	<-quit

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	srv.Shutdown(ctx)
	db.Close()
}
*/

/*
Задача: Напиши функцию ProcessAll(ctx context.Context, urls []string) error,
которая скачивает список urls, но соблюдает три жестких условия:
1. Одновременно в сети может идти не больше 5 запросов (ограничение параллелизма).
2. Если хотя бы один запрос вернул ошибку, все остальные активные запросы
должны немедленно отмениться, а функция должна вернуть эту ошибку.
3. Если отменился внешний ctx, всё так же корректно сворачивается без утечек горутин.
*/
/*
func ProcessAll(ctx context.Context, urls []string) error {
	g, gCtx := errgroup.WithContext(ctx)

	g.SetLimit(5)

	for _, url := range urls {
		g.Go(func() error {
			return download(gCtx, url)
		})
	}

	g.Wait()
}
*/

/*
Вот эталонный продакшн Worker Pool на Go 1.27
*/
func RunPool[In any, Out any](
	ctx context.Context,
	workers int,
	jobs <-chan In,
	processFn func(context.Context, In) (Out, error),
) ([]Out, error) {
	if workers <= 0 {
		workers = 1
	}
	g, gCtx := errgroup.WithContext(ctx)

	results := make(chan Out, workers)

	for range workers {
		g.Go(func() error {
			return runWorker(gCtx, jobs, results, processFn)
		})
	}

	doneCh := make(chan struct{})
	go func() {
		defer close(results)
		defer close(doneCh)
		_ = g.Wait()
	}()

	var collected []Out
	for res := range results {
		collected = append(collected, res)
	}

	if err := g.Wait(); err != nil {
		return nil, err
	}

	return collected, nil
}

func runWorker[In any, Out any](
	ctx context.Context,
	jobs <-chan In,
	results chan<- Out,
	processFn func(context.Context, In) (Out, error),
) (err error) {
	defer func() {
		if r := recover(); r != nil {
			err = fmt.Errorf("worker panic: %v\n%s", r, debug.Stack())
		}
	}()

	for {
		select {
		case <-ctx.Done():
			return ctx.Err()
		default:
		}

		select {
		case <-ctx.Done():
			return ctx.Err()

		case job, ok := <-jobs:
			if !ok {
				return nil
			}

			res, err := processFn(ctx, job)
			if err != nil {
				return err
			}

			select {
			case results <- res:
			case <-ctx.Done():
				return ctx.Err()
			}
		}
	}
}

func main() {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()

	jobs := make(chan int, 10)
	go func() {
		defer close(jobs)
		for i := 1; i <= 10; i++ {
			select {
			case jobs <- i:
			case <-ctx.Done():
				return
			}
		}
	}()

	out, err := RunPool(ctx, 3, jobs, func(ctx context.Context, n int) (string, error) {
		time.Sleep(50 * time.Millisecond)
		if n == 99 {
			return "", errors.New("bad number")
		}
		return fmt.Sprintf("task-%d-done", n), nil
	})

	if err != nil {
		fmt.Println("Ошибка пула:", err)
		return
	}
	fmt.Printf("Успешно обработано %d задач: %v\n", len(out), out)
}
