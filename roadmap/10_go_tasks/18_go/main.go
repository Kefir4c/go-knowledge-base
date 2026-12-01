package main

import (
	"fmt"
	"runtime/debug"
	"time"
)

// panic / recover (Когда использовать и почему только в defer)
/*

Правильный Recovery Middleware и почему recover() должен быть вызван напрямую в defer

Зачем: В Go паника используется только для фатальных ошибок программиста (выход за границы массива,
разыменование nil, двойное закрытие канала) или при старте сервиса, когда невозможно подняться
(нет конфига/БД). Для бизнес-ошибок всегда возвращают error. Но в HTTP-сервере паника в одном
запросе убьет весь процесс, поэтому на верхнем уровне ставят middleware с recover().
Когда возникает паника, текущая горутина прекращает обычное выполнение и начинает раскручивать стек
(unwinding), по очереди вызывая все отложенные defer. Именно в момент раскрутки стека рантайм проверяет,
был ли вызван recover() напрямую внутри выполняемого defer (на один фрейм стека глубже). Если вызвать
recover() в обычном коде или через вложенную функцию-обертку, счетчик глубины паники не совпадет, и recover() вернет nil
*/
/*
func RecoveryMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		defer func() {
			if err := recover(); err != nil {
				fmt.Printf("PANIC RECOVERED: %v\nStack:\n%s\n", err, debug.Stack())
				http.Error(w, http.StatusText(500), http.StatusInternalServerError)
			}
		}()
		next.ServeHTTP(w, r)
	})
}

func main() {
	mux := http.NewServeMux()
	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		var ptr *int
		*ptr = 42
	})
	http.ListenAndServe(":8080", nil)
}
*/
/*
Ловушка panic(nil) (Go 1.21+) и runtime.Goexit() (почему его не поймать через recover)
Зачем: Что вернет recover(), если кто-то вызвал panic(nil)? и Что произойдет в defer,
если внутри функции вызвали runtime.Goexit() (как это делает t.FailNow() в тестах)?
Раньше panic(nil) была дырой в безопасности, потому что recover() возвращал nil и нельзя было отличить
нормальный выход от паники. Начиная с Go 1.21 рантайм оборачивает nil в *runtime.PanicNilError. А вот
runtime.Goexit() (который под капотом использует testing.T.FailNow()) раскручивает стек и выполняет
все defer, но не является паникой — recover() при нем вернет nil, и остановить завершение горутины нельзя
*/
/*
func main() {
	func() {
		defer func() {
			r := recover()
			var nilErr *runtime.PanicNilError
			if errors.As(r.(error), &nilErr) {
				fmt.Println("Поймали panic(nil) как:", r)
			}
		}()
		panic(nil)
	}()

	var wg sync.WaitGroup
	wg.Add(1)
	go func() {
		defer wg.Done()
		defer func() {
			fmt.Println("recover при Goexit:", recover())
		}()
		runtime.Goexit()
	}()
	wg.Wait()
}
*/

/*
Паника в дочерней горутине (почему recover() в main не спасет) и паттерн SafeGo
Зачем: На сеньоре проверяют понимание изоляции стеков: «У нас есть HTTP-сервер с RecoveryMiddleware.
Внутри хендлера мы запустили фоновую горутину go sendAnalytics(), и там случился выход за
границы слайса. Поймает ли это наш middleware?» Ответ: НЕТ, упадет весь сервер насмерть.
В Go у каждой горутины свой собственный независимый стек. Раскрутка стека при панике доходит только до
самого низа стека текущей горутины; если там нет recover(), рантайм вызывает fatalpanic и убивает весь
процесс целиком. Поэтому любые фоновые горутины (go func()) в продакшене обязательно оборачивают в
хелпер с собственным defer recover()
*/
func SafeGo(fn func()) {
	go func() {
		defer func() {
			if r := recover(); r != nil {
				fmt.Printf("[CRITICAL] Background goroutine panic: %v\n%s\n", r, debug.Stack())
			}
		}()
		fn()
	}()
}

func main() {
	SafeGo(func() {
		panic("ошибка парсинга в фоновой задаче")
	})

	time.Sleep(100 * time.Millisecond)
	fmt.Println("Основной сервер продолжает спокойно жить!")
}
