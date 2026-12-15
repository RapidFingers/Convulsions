// Универсальный HTTP-нагрузчик для bench/web_service (один и тот же бинарник
// для сервиса на Convulsions и на Go).
//
// Модель: N параллельных соединений (keep-alive), на каждое — K запросов.
// Перед общим стартом все соединения устанавливаются и прогреваются одним
// запросом, чтобы установка TCP-соединения не попадала в замер.
//
// Метрики (key=value):
//
//	conns= msgs= path= errors= elapsed_us= qps= p50_us= p99_us= max_us= ok=
package main

import (
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"sort"
	"sync"
	"sync/atomic"
	"time"
)

func main() {
	url := flag.String("url", "http://127.0.0.1:8080/ping", "URL для нагрузочного теста")
	conns := flag.Int("c", 64, "число параллельных соединений")
	msgs := flag.Int("n", 200, "запросов на соединение")
	flag.Parse()

	if *conns < 1 || *msgs < 1 {
		fmt.Println("conns=0\nmsgs=0\nerrors=1\nok=0")
		os.Exit(1)
	}

	lat := make([][]int64, *conns)
	var connected int32
	var ready int32
	var startNs int64
	var errors int64
	var total int64

	var wg sync.WaitGroup
	for i := 0; i < *conns; i++ {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			row := make([]int64, 0, *msgs)
			lat[idx] = row

			tr := &http.Transport{
				MaxIdleConnsPerHost: *conns,
				DisableCompression:  true,
			}
			client := &http.Client{Transport: tr}
			defer tr.CloseIdleConnections()

			// Прогрев: устанавливаем соединение и проверяем ответ до замера.
			resp, err := client.Get(*url)
			if err != nil {
				atomic.AddInt64(&errors, 1)
				atomic.AddInt32(&connected, 1)
				return
			}
			_, _ = io.Copy(io.Discard, resp.Body)
			resp.Body.Close()
			if resp.StatusCode != http.StatusOK {
				atomic.AddInt64(&errors, 1)
				atomic.AddInt32(&connected, 1)
				return
			}

			if atomic.AddInt32(&connected, 1) == int32(*conns) {
				atomic.StoreInt64(&startNs, time.Now().UnixNano())
				atomic.StoreInt32(&ready, 1)
			}
			// старт замера: общий барьер после прогрева всех соединений
			deadline := time.Now().Add(30 * time.Second)
			for atomic.LoadInt32(&ready) == 0 {
				if time.Now().After(deadline) {
					atomic.AddInt64(&errors, 1)
					return
				}
				time.Sleep(time.Millisecond)
			}

			for k := 0; k < *msgs; k++ {
				t0 := time.Now()
				resp, err := client.Get(*url)
				if err != nil {
					atomic.AddInt64(&errors, 1)
					return
				}
				_, _ = io.Copy(io.Discard, resp.Body)
				resp.Body.Close()
				if resp.StatusCode != http.StatusOK {
					atomic.AddInt64(&errors, 1)
					return
				}
				row = append(row, time.Since(t0).Microseconds())
				atomic.AddInt64(&total, 1)
			}
			lat[idx] = row
		}(i)
	}
	wg.Wait()

	endNs := time.Now().UnixNano()
	start := atomic.LoadInt64(&startNs)
	elapsedNs := endNs - start
	if elapsedNs <= 0 {
		elapsedNs = 1
	}
	all := make([]int64, 0, *conns**msgs)
	for i := range lat {
		all = append(all, lat[i]...)
	}
	sort.Slice(all, func(a, b int) bool { return all[a] < all[b] })

	qps := float64(total) * 1e9 / float64(elapsedNs)
	var p50, p99, max int64
	if len(all) > 0 {
		p50 = all[len(all)/2]
		p99 = all[int(float64(len(all))*0.99)]
		max = all[len(all)-1]
	}
	errCount := atomic.LoadInt64(&errors)
	ok := 1
	if errCount != 0 || total == 0 {
		ok = 0
	}

	fmt.Printf("conns=%d\n", *conns)
	fmt.Printf("msgs=%d\n", total)
	fmt.Printf("path=%s\n", *url)
	fmt.Printf("errors=%d\n", errCount)
	fmt.Printf("elapsed_us=%d\n", elapsedNs/1000)
	fmt.Printf("qps=%.2f\n", qps)
	fmt.Printf("p50_us=%d\n", p50)
	fmt.Printf("p99_us=%d\n", p99)
	fmt.Printf("max_us=%d\n", max)
	fmt.Printf("ok=%d\n", ok)
	if ok == 0 {
		os.Exit(1)
	}
}
