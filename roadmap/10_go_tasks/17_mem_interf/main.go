package main

import "sync"

//Interface nil check (Ловушка типизированного nil)
/*
Почему err != nil возвращает true, когда внутри nil
Зачем: Самый популярный баг . Интерфейс в Go — это коробка из двух полей:(динамический тип,
динамическое значение). Интерфейс равен nil только тогда, когда оба поля равны nil.
Интерфейс равен nil только если и его тип, и его значение равны nil. Когда мы возвращаем
указатель var err *MyError как интерфейс error, Go упаковывает в интерфейс конкретный
тип *MyError и значение nil. Поэтому проверка err != nil срабатывает как true.
Чтобы избежать этого, функции с типом возврата error должны всегда возвращать явный nil
*/
/*
type MyError struct {
	code int
}

func (e *MyError) Error() string {
	return fmt.Sprintf("error code %d", e.code)
}

// Баг: возвращаем конкретный тип *MyError в сигнатуре error
func brokenCheck(fail bool) error {
	var err *MyError
	if fail {
		err = &MyError{code: 500}
	}
	return err
}

func fixedCheck(fail bool) error {
	if fail {
		return &MyError{code: 500}
	}
	return nil
}

func main() {
	err := brokenCheck(false)
	fmt.Println("broken:", err != nil)

	okErr := fixedCheck(false)
	fmt.Println("fixed:", okErr != nil)
}
*/
/*

Устройство eface и iface в рантайме + паника при вызове метода на nil-интерфейсе
Зачем: Чем пустой интерфейс any (interface{}) отличается от интерфейса с методами (например, error
или io.Reader) в памяти и почему иногда вызов метода на nil-указателе работает, а иногда паникует.
В рантайме пустой интерфейс представлен структурой eface (указатель на тип type и указатель на данные data),
а интерфейс с методами — структурой iface (указатель на itab и data). itab кэширует конкретный тип и
таблицу указателей на его методы. Поэтому если положить типизированный nil ((*Bot)(nil)) в интерфейс,
itab заполняется, и метод успешно вызывается с nil-ресивером. Паника происходит только тогда, когда сам itab == nil
*/
/*
type Worker interface{ Work() }

type Bot struct{ Name string }

func (b *Bot) Work() {
	if b == nil {
		fmt.Println("Бот nil, но метод спокойно отработал!")
		return
	}
	fmt.Println("Работает:", b.Name)
}

func main() {
	var b *Bot = nil
	var w Worker = b
	w.Work()

	var emptyWorker Worker = nil
	_ = emptyWorker
}
*/

//Slice underlying array (Общий базовый массив)
/*
Как append в подслайс незаметно портит оригинальный слайс
Зачем: Слайс — это не сам массив, а «окно» (структура из 3 полей: указатель на массив, len, cap). При взятии
среза a[1:3] новый слайс смотрит на тот же самый базовый массив, и его cap тянется до самого конца оригинального массива!
При срезе a[1:3] у нового слайса сохраняется cap до конца исходного массива. Пока хватает cap, append не
аллоцирует новый массив, а пишет поверх соседних элементов оригинала. Чтобы защититься от этого, используют
полный синтаксис среза с тремя индексами a[1:3:3], который жестко ограничивает cap, либо делают явное копирование через copy
*/
/*
func main() {
	orig := []int{10, 20, 30, 40, 50, 60, 70, 80, 90, 100}
	sub := orig[1:3]
	sub = append(sub, 999)
	fmt.Println("sub: ", sub)
	fmt.Println("orig:", orig)

	safeSub := orig[1:3:3]
	safeSub = append(safeSub, 865)
	fmt.Println("safeSub:", safeSub)
	fmt.Println("orig:   ", orig)
}
*/

/*
Утечка памяти через слайс (Subslice Memory Leak) и clear()
Зачем: «Мы прочитали файл на 100 МБ, вырезали из него 10 байт заголовка (header := data[:10])
и положили в кэш. Сколько памяти держит GC?» Ответ: все 100 МБ, пока жив header, потому что
его указатель array держит весь базовый массив от вычистки сборщиком мусора.
Сборщик мусора (GC) не может собрать базовый массив частями — пока на него ссылается хотя бы
один маленький подслайс, в памяти висит весь блок целиком. Плюс, если в слайсе лежат структуры
с указателями, простое уменьшение длины s = s[:len(s)-1] оставляет "мертвые" указатели в хвосте
массива за пределами len. Для таких слайсов перед урезанием длины всегда вызывают
clear(s[newLen:]) (или s[i] = nil), чтобы разорвать ссылки для GC
*/
/*
type Token struct {
	PayLoad *[1024]byte
}

// УТЕЧКА: возвращаем маленький срез от огромного массива
func leakyExtract(data []byte) []byte {
	return data[:4]
}

// ФИКС 1 (для байтов/примитивов): копируем в новый компактный слайс
func safeExtract(data []byte) []byte {
	res := make([]byte, len(data[:4]))
	copy(res, data[:4])
	return res
}

// ФИКС 2 (для слайса указателей/структур при уменьшении len):
func popToken(tokens []Token) []Token {
	lastIndex := len(tokens) - 1

	clear(tokens[lastIndex:])
	return tokens[:lastIndex]
}

func main() {
	data := make([]byte, 10_000_000)
	data[0] = 42
	small := safeExtract(data)
	fmt.Println(small)
}
*/

/*
Почему конкурентная запись в map вызывает фатальный краш (не recover)
Зачем: В отличие от обычных гонок данных (data race), которые портят значения молча,
одновременная запись в map в Go вызывает fatal error: concurrent map writes (или concurrent
map read and map write). Эту ошибку нельзя перехватить через recover() — процесс падает намертво.
Встроенная map в Go не потокобезопасна ради скорости однопоточного кода. Внутри структуры hmap есть
битовый флаг hashWriting. Если горутина начинает запись и видит, что этот флаг уже взведен другой
горутиной, рантайм вызывает fatal(), который убивает весь процесс без возможности спастись через
recover(). Для защиты используют sync.RWMutex (когда чтений сильно больше, чем записей) или sync.Map
*/
/*
type SafeStore struct {
	mu sync.RWMutex
	m  map[string]int
}

func (s *SafeStore) Set(k string, v int) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.m[k] = v
}

func (s *SafeStore) Get(k string) (int, bool) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	v, ok := s.m[k]
	return v, ok
}

func main() {
	store := &SafeStore{m: make(map[string]int)}
	var wg sync.WaitGroup

	for i := 0; i < 10; i++ {
		wg.Add(1)
		go func(val int) {
			defer wg.Done()
			store.Set(fmt.Sprintf("key-%d", val), val)
		}(i)
	}
	wg.Wait()
	v, _ := store.Get("key-5")
	fmt.Println("Result:", v)
}
*/
/*

Когда sync.RWMutex тормозит на 32+ ядрах и как работает sync.Map / Шардирование
Зачем:«У нас 64 ядра CPU, 99% запросов — это Get из кэша. Почему
sync.RWMutex начинает дико тормозить под нагрузкой, и чем его заменить?»
Даже RLock() делает атомарную запись в счетчик читателей (atomic.AddInt32) в одной и той же кэш-линии
процессора. На 32–64 ядрах возникает cache line bouncing (инвалидация кэша L1/L2 между ядрами), и
RWMutex упирается в железо. Для чтения стабильных ключей (append-only / read-heavy) берут sync.Map
(у нее есть lock-free read мапа на atomic.Pointer), а для частых обновлений разных ключей делают
шардирование мапы на 32/64 бакета с отдельным мьютексом на каждый шард
*/
/*
type Shard struct {
	sync.RWMutex
	items map[string]any
}

type ShardedMap []*Shard

func newShardedMap(shardCount int) ShardedMap {
	m := make(ShardedMap, shardCount)
	for i := 0; i < shardCount; i++ {
		m[i] = &Shard{items: make(map[string]any)}
	}
	return m
}

func (m ShardedMap) getShard(key string) *Shard {
	h := fnv.New32a()
	h.Write([]byte(key))
	return m[uint(h.Sum32())%uint(len(m))]
}

func (m ShardedMap) Set(key string, value any) {
	shard := m.getShard(key)
	shard.Lock()
	shard.items[key] = value
	shard.Unlock()
}

func (m ShardedMap) Get(key string) (any, bool) {
	shard := m.getShard(key)
	shard.RLock()
	val, ok := shard.items[key]
	shard.RUnlock()
	return val, ok
}

func main() {
	cache := newShardedMap(32)
	cache.Set("session_1", "user_42")
	fmt.Println(cache.Get("session_1"))
}
*/

//Копирование мьютекса (sync.Mutex by value)
/*
Почему передача структуры с мьютексом по значению ломает защиту
Зачем: В Go всё передается по значению (копируется). sync.Mutex — это обычная структура с
двумя полями state int32 и sema uint32. Если передать структуру с мьютексом по значению,
скопируется и сам мьютекс — у каждой горутины окажется свой личный замок, и гонка данных гарантирована.
sync.Mutex хранит свое состояние блокировки в полях структуры. Если скопировать структуру с мьютексом
(передать в функцию или использовать value receiver), мы получим два независимых замка, которые больше
не защищают общие данные. Более того, если скопировать уже залоченный мьютекс, новая копия навсегда
останется заблокированной и вызовет deadlock. Структуры с примитивами из пакета sync всегда
передаются только по указателю *T
*/
/*
type Counter struct {
	mu    sync.Mutex
	value int
}

// БАГ: ресивер по значению `(c Counter)`
func (c Counter) BrokenInc() {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.value++
}

// ФИКС: всегда используем pointer receiver `(c *Counter)`
func (c *Counter) SafeInc() {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.value++
}

func main() {
	c := &Counter{}
	c.SafeInc()
	fmt.Println("Value:", c.value)
}
*/
/*
Как go vet находит копирование локов и трюк noCopy в своих структурах
Зачем: «Почему в исходниках стандартной библиотеки внутри sync.Mutex, sync.WaitGroup и strings.Builder
лежит пустое поле noCopy noCopy? Как статический анализатор go vet понимает, что структуру нельзя копировать?
В документации sync.Mutex сказано: A Mutex must not be copied after first use. Чтобы защитить разработчиков,
команда Go встроила в go vet проверку copylocks: она отслеживает передачу по значению любого типа, реализующего
интерфейс sync.Locker (методы Lock() и Unlock()). Внутри sync.Mutex есть специальная пустая структура noCopy
(занимает 0 байт) с пустыми методами Lock/Unlock. Мы можем точно так же встраивать noCopy в свои собственные
структуры, чтобы go vet на CI запрещал их копирование
*/
type noCopy struct{}

func (*noCopy) Lock()   {}
func (*noCopy) Unlock() {}

type CriticalService struct {
	noCopy noCopy
	mu     sync.Mutex
	id     int
}

func main() {
	s1 := CriticalService{id: 1}
	_ = s1
}
