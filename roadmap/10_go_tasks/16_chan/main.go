package main

import (
	"context"
	"fmt"
	"sync"
	"time"
)

//Закрытый канал — паника при записи, нулевое значение при чтении. Кто должен закрывать?
/*
Безопасный Fan-Out
Суть: Показать, что close(jobs) завершает for range у всех воркеров.
Если бы я не вызвал close(jobs), воркеры зависли бы в range навсегда.
Закрывать канал должен только отправитель, иначе будет паника send on closed channel.
*/
/*
func worker(id int, jobs <-chan int, wg *sync.WaitGroup) {
	defer wg.Done()
	for job := range jobs {
		fmt.Printf("Воркер %d: обработал %d\n", id, job)
	}
	fmt.Printf("Воркер %d: вышел из цикла\n", id)
}

func main() {
	jobs := make(chan int, 5)
	var wg sync.WaitGroup

	for i := 0; i < 3; i++ {
		wg.Add(1)
		go worker(i, jobs, &wg)
	}

	for i := 1; i <= 5; i++ {
		jobs <- i
	}
	close(jobs)
	wg.Wait()
}
*/

/*
Защита от Double-Close через sync.Once
Суть: Паника при повторном закрытии канала. Решаем через sync.Once.
Если не использовать sync.Once, вторая горутина вызовет close на уже закрытом канале и программа
упадет с panic: close of closed channel. sync.Once гарантирует атомарное выполнение ровно один раз.
*/
/*
type SafeBus struct {
	ch   chan string
	once sync.Once
}

func NewSafeBus() *SafeBus {
	return &SafeBus{ch: make(chan string)}
}

func (b *SafeBus) Close() {
	b.once.Do(func() {
		close(b.ch)
		fmt.Println("Канал закрыт (это сообщение увидим только 1 раз)")
	})
}

func main() {
	bus := NewSafeBus()

	var wg sync.WaitGroup
	for i := 0; i < 3; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			bus.Close()
		}()
	}
	wg.Wait()
}
*/

// Nil-канал — блокировка навсегда при чтении/записи.
/*
Отключение ветки в select
Суть: Показать, что nil-канал в select просто блокируется навсегда и не срабатывает.
Присвоение ch = nil — это идиоматичный способ динамически отключить case в select.
Чтение из nil-канала блокируется навсегда, поэтому select просто перестает его рассматривать."
*/
/*
func main() {
	ch1 := make(chan string)
	ch2 := make(chan string)

	go func() {
		ch1 <- "Данные 1"
		time.Sleep(100 * time.Millisecond)
		ch1 <- "Данные 2" // После этого мы отключим ch1
		time.Sleep(100 * time.Millisecond)
		ch2 <- "Данные 3"
		close(ch2)
	}()

	for {
		select {
		case v, ok := <-ch1:
			if !ok {
				ch1 = nil
				break
			}
			fmt.Println("Из ch1:", v)
			if v == "Данные 2" {
				fmt.Println("Отключаем ch1 (ch1 = nil)")
				ch1 = nil
			}
		case v, ok := <-ch2:
			if !ok {
				ch2 = nil
				break
			}
			fmt.Println("Из ch2:", v)
		}
		if ch1 == nil && ch2 == nil {
			fmt.Println("Оба канала отключены, выход")
			return
		}
	}
}
*/

/*
Graceful Shutdown с отключением каналов
Суть: Комбинация ctx.Done() и зануления каналов, чтобы не читать мусор после отмены.
В состоянии select nil-канал блокируется навсегда. Я использую это для динамического
отключения веток. Когда контекст отменяется, я присваиваю каналам nil, чтобы select
перестал их слушать. Это предотвращает случайное чтение "мусорных" данных из каналов,
которые уже не должны обрабатываться, и гарантирует чистое завершение программы
*/
/*
func main() {
	ch1 := make(chan int)
	ch2 := make(chan int)

	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()

	go func() { ch1 <- 1 }()
	go func() { ch2 <- 2 }()

	for {
		select {
		case <-ctx.Done():
			fmt.Println("Контекст отменен, отключаем каналы")
			ch1 = nil
			ch2 = nil
			time.Sleep(50 * time.Millisecond)
			fmt.Println("Выход")
			return
		case v := <-ch1:
			fmt.Println("ch1:", v)
		case v := <-ch2:
			fmt.Println("ch2:", v)
		}
	}
}
*/

// select + default — неблокирующее чтение.
/*
TryPop
Суть: Функция, которая не блокируется, если канал пуст.
Конструкция select с default позволяет реализовать неблокирующий вызов. Это критически
важно в высоконагруженных системах: если канал пуст, горутина не усыпляется планировщиком
Go, а сразу продолжает работу. Это экономит ресурсы процессора при опросе очередей
*/
/*
func TryPop(ch chan int) (int, bool) {
	select {
	case val := <-ch:
		return val, true
	default:
		// 🔥 Если канал пуст, мы не блокируемся, а сразу идем сюда
		return 0, false
	}
}

func main() {
	ch := make(chan int, 1)

	// Канал пуст
	val, ok := TryPop(ch)
	fmt.Printf("Попытка 1: val=%d, ok=%v\n", val, ok) // 0, false

	// Кладем данные
	ch <- 42

	// Канал полон
	val, ok = TryPop(ch)
	fmt.Printf("Попытка 2: val=%d, ok=%v\n", val, ok) // 42, true
	time.Sleep(10 * time.Millisecond)
}
*/

/*
Неблокирующий батчинг (Drain)
Суть: Забрать всё, что есть в канале прямо сейчас, не блокируясь.
Паттерн "Drain" (осушение) используется для пакетной обработки (batching). Мы читаем
канал в цикле, но как только он пустеет, default прерывает цикл. Это позволяет
эффективно забирать все накопленные данные за один проход, не блокируясь, если данных
нет. Это часто используют при записи в БД или отправке в Kafka, чтобы делать bulk-insert
*/
/*
func ReadBatch(ch chan int, max int) []int {
	var res []int
	for len(res) < max {
		select {
		case v := <-ch:
			res = append(res, v)
		default:
			return res
		}
	}
	return res
}

func main() {
	ch := make(chan int, 10)
	go func() {
		defer close(ch)
		for i := 1; i <= 15; i++ {
			ch <- i
		}
	}()
	for {
		batch := ReadBatch(ch, 5)
		if len(batch) == 0 {
			break
		}
		fmt.Println("Батч:", batch)
	}
}
*/

// select при отмене — продюсер пишет в канал через `select { case <-ctx.Done() ... }` против дедлока.
/*
Продюсер, который не вешает сервер
Суть: Отправка в канал с проверкой контекста.
Я никогда не пишу ch <- val без select, если получатель может уйти (например, при закрытии клиентом
вкладки браузера). Если канал небуферизованный, а получателя нет, горутина зависнет навсегда.
Конструкция select { case ch <- val: case <-ctx.Done(): } гарантирует, что продюсер завершится,
как только контекст отменится. Это защищает от goroutine leak
*/
/*
func main() {
	ch := make(chan int) // Небуферизованный!
	ctx, cancel := context.WithTimeout(context.Background(), 1*time.Second)
	defer cancel()

	select {
	case ch <- 42:
		fmt.Println("Отправили 42")
	case <-ctx.Done():
		fmt.Println("Таймаут! Получатель не пришел, отменяем отправку")
	}
}
*/

/*
Безопасный Fan-In (Merge)
Суть: Слияние нескольких каналов в один с возможностью отмены.
В функции MergeChannels я использую вложенный select. Внешний слушает данные из
входного канала и отмену контекста. Внутренний select защищает от дедлока при
записи в общий выходной канал out (если читатель out ушел, мы не зависнем).
Завершающая горутина с wg.Wait() и close(out) — это единственный способ
безопасно закрыть выходной канал, чтобы for range у клиента завершился корректно
*/
func MergeChannels(ctx context.Context, channels ...<-chan int) <-chan int {
	out := make(chan int)
	var wg sync.WaitGroup

	for _, ch := range channels {
		wg.Add(1)
		go func(c <-chan int) {
			defer wg.Done()
			select {
			case v, ok := <-c:
				if !ok {
					return
				}
				select {
				case out <- v:
				case <-ctx.Done():
					return
				}
			case <-ctx.Done():
				return
			}
		}(ch)
	}

	go func() {
		wg.Wait()
		close(out)
	}()
	return out
}

func main() {
	ctx, cancel := context.WithTimeout(context.Background(), 500*time.Millisecond)
	defer cancel()

	ch1 := make(chan int)
	ch2 := make(chan int)

	go func() {
		for i := 1; i <= 3; i++ {
			ch1 <- i
		}
	}()
	go func() {
		for i := 10; i <= 12; i++ {
			ch2 <- i
		}
	}()

	merged := MergeChannels(ctx, ch1, ch2)

	for v := range merged {
		fmt.Println("Получили:", v)
	}
	fmt.Println("Готово")
}
