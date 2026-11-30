package main

import (
	"context"
	"errors"
	"fmt"
	"time"

	"golang.org/x/sync/errgroup"
)

/*
Обобщенный Map и Filter (Функциональный Go)
Зачем: Это самые частые функции в любом проекте. Обычно их пишут через
циклы, но с дженериками мы пишем один раз и используем для любых типов.
*/
/*
// Map: принимает []T, функцию-преобразователь в U, возвращает []U
func Map[T any, U any](slice []T, f func(T) U) []U {
	result := make([]U, len(slice))
	for i, v := range slice {
		result[i] = f(v)
	}
	return result
}

// Filter: принимает []T, предикат (условие), возвращает []T
func Filter[T any](slice []T, fn func(T) bool) []T {
	var result []T
	for _, v := range slice {
		if fn(v) {
			result = append(result, v)
		}
	}
	return result
}
*/
/*
Обобщенная Priority Queue (Куча)
Зачем: В Go дженерики не позволяют делать параметризованные методы, а container/heap
требует реализации интерфейса. Написать type-safe кучу для любых типов — это классика.
Задача: Написать PriorityQueue[T], где можно задать кастомную функцию сравнения (например, Min-Heap или Max-Heap).
*/
/*
type Item[T any] struct {
	value    T
	priority int
	index    int
}

type PriorityQueue[T any] struct {
	items    []*Item[T]
	lessFunc func(a, b *Item[T]) bool
}

func (pq PriorityQueue[T]) Len() int { return len(pq.items) }

func (pq *PriorityQueue[T]) Less(i, j int) bool {
	return pq.lessFunc(pq.items[i], pq.items[j])
}

func (pq *PriorityQueue[T]) Swap(i, j int) {
	pq.items[i], pq.items[j] = pq.items[j], pq.items[i]
	pq.items[i].index = i
	pq.items[j].index = j
}

func (pq *PriorityQueue[T]) Push(x any) {
	item := x.(*Item[T])
	item.index = len(pq.items)
	pq.items = append(pq.items, item)
}

func (pq *PriorityQueue[T]) Pop() any {
	old := pq.items
	n := len(old)
	item := old[n-1]
	old[n-1] = nil
	pq.items = old[0 : n-1]
	return item
}

func main() {
	pq := &PriorityQueue[string]{
		items: []*Item[string]{},
		lessFunc: func(a, b *Item[string]) bool {
			return a.priority > b.priority
		},
	}

	heap.Init(pq)

	heap.Push(pq, &Item[string]{value: "Low", priority: 1})
	heap.Push(pq, &Item[string]{value: "High", priority: 10})
	heap.Push(pq, &Item[string]{value: "Medium", priority: 5})

	for pq.Len() > 0 {
		item := heap.Pop(pq).(*Item[string])
		fmt.Printf("Value: %s (Priority: %d)\n", item.value, item.priority)
	}
}
*/

/*
Type-Safe Event Bus (Шина событий)
Зачем: В архитектуре микросервисов (или модульного монолита) модули должны общаться
через события. Обычно это делают через interface{} и получают паники. С дженериками мы делаем это безопасно.
Задача: Написать EventBus, который позволяет подписываться на события конкретного типа T.
*/
/*
type EventBus struct {
	mu          sync.RWMutex
	subscribers map[string][]func(any)
}

func NewEventBus() *EventBus {
	return &EventBus{
		subscribers: make(map[string][]func(any)),
	}
}

func Publish[T any](bus *EventBus, event string, payload T) {
	bus.mu.RLock()
	handlers := bus.subscribers[event]
	bus.mu.RUnlock()

	for _, handler := range handlers {
		handler(payload)
	}
}

func Subscribe[T any](bus *EventBus, event string, handler func(T)) {
	bus.mu.Lock()
	defer bus.mu.Unlock()

	wrapper := func(payload any) {
		if val, ok := payload.(T); ok {
			handler(val)
		}
	}
	bus.subscribers[event] = append(bus.subscribers[event], wrapper)
}

type UserCreated struct {
	ID   int
	Name string
}

func main() {
	bus := NewEventBus()

	Subscribe(bus, "user.created", func(u UserCreated) {
		fmt.Printf("User %v created with ID %v\n", u.Name, u.ID)
	})

	Publish(bus, "user.created", UserCreated{ID: 1, Name: "John"})

	Publish(bus, "user.created", "I am a string")
}
*/

/*
Generic Stream Pipeline (Fan-out / Fan-in)
Зачем: Проверка того, как ты миксуешь дженерики и горутины.
Это реальный паттерн для ETL-пайплайнов (Extract, Transform, Load).
Задача: Написать пайплайн, который читает данные типа A, трансформирует их в тип B, и сохраняет.
*/
/*
func Generator[A any](ctx context.Context, items ...A) <-chan A {
	out := make(chan A)
	go func() {
		defer close(out)
		for _, item := range items {
			select {
			case <-ctx.Done():
				return
			case out <- item:
			}
		}
	}()
	return out
}

func Transformer[A any, B any](ctx context.Context, in <-chan A, fn func(A) B) <-chan B {
	out := make(chan B)
	go func() {
		defer close(out)
		for item := range in {
			select {
			case <-ctx.Done():
				return
			case out <- fn(item):
			}
		}
	}()
	return out
}

func Consumer[B any](ctx context.Context, in <-chan B) []B {
	var results []B
	for {
		select {
		case <-ctx.Done():
			return results
		case item, ok := <-in:
			if !ok {
				return results
			}
			results = append(results, item)
		}
	}
}

func main() {
	ctx := context.Background()

	genChan := Generator(ctx, 1, 2, 3, 4, 5)

	transChan := Transformer(ctx, genChan, func(n int) string {
		return fmt.Sprintf("Result: %d", n*n)
	})

	results := Consumer(ctx, transChan)
	fmt.Println(results)
}
*/

/*
Type-Safe Parallel Map (Параллельный обработчик с ошибками)
Ситуация: Тебе нужно обработать массив данных (например, сходить в базу или по HTTP за каждым элементом).
Ты хочешь делать это параллельно, но с ограничением горутин и мгновенной отменой при первой же ошибке.
Проблема без дженериков: Пришлось бы писать func(input []interface{}) ([]interface{}, error), делать
внутри кучу type assertion и молиться, чтобы клиент передал правильные типы.
Решение с дженериками: Мы напишем структуру ParallelProcessor[T, U], которая берет
[]T, превращает их в []U с помощью функции, и делает это безопасно.
*/

type ParallelProcessor[T any, U any] struct {
	concurrency int
}

func NewParallelProcessor[T any, U any](concurrency int) *ParallelProcessor[T, U] {
	return &ParallelProcessor[T, U]{concurrency: concurrency}
}

func (p *ParallelProcessor[T, U]) Process(ctx context.Context, items []T, fn func(context.Context, T) (U, error)) ([]U, error) {
	g, ctx := errgroup.WithContext(ctx)
	g.SetLimit(p.concurrency)

	result := make([]U, len(items))
	for i, item := range items {
		i, item := i, item
		g.Go(func() error {
			select {
			case <-ctx.Done():
				return ctx.Err()
			default:
			}

			res, err := fn(ctx, item)
			if err != nil {
				return fmt.Errorf("ошибка обработки элемента %v: %w", item, err)
			}
			result[i] = res
			return nil
		})
	}

	if err := g.Wait(); err != nil {
		return nil, err
	}
	return result, nil
}

type User struct {
	ID   int
	Name string
}

type Email struct {
	To      string
	Subject string
}

func main() {
	users := []User{
		{ID: 1, Name: "Alice"},
		{ID: 2, Name: "Bob"},
		{ID: 3, Name: "Charlie"},
	}

	process := NewParallelProcessor[User, Email](2)

	sendEmail := func(ctx context.Context, u User) (Email, error) {
		time.Sleep(100 * time.Millisecond)

		if u.Name == "Bob" {
			return Email{}, errors.New("Боб заблокировал рассылку")
		}

		return Email{
			To:      u.Name + "@example.com",
			Subject: "Привет, " + u.Name,
		}, nil
	}

	email, err := process.Process(context.Background(), users, sendEmail)
	if err != nil {
		fmt.Printf("Пайплайн упал с ошибкой: %v\n", err)
		return
	}
	fmt.Printf("Успешно отправлено писем: %d\n", len(email))
	for _, e := range email {
		fmt.Printf("To: %s\n", e.To)
	}
}
