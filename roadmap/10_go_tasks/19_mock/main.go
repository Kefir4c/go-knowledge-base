package main

import (
	"fmt"
	"runtime"
	"sync"
	"sync/atomic"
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
