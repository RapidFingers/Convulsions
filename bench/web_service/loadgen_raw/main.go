// Лёгкий HTTP/1.1 нагрузчик для bench/web_service: те же флаги и метрики, что
// у loadgen/main.go, но без net/http-клиента — сырой TCP, заранее собранный
// запрос и разбор Content-Length вручную. Нужен, чтобы проверить, не упирается
// ли потолок стенда в клиентскую часть Go net/http.
//
// Метрики (key=value): conns= msgs= path= errors= elapsed_us= qps= p50_us=
// p99_us= max_us= ok=
package main

import (
	"bytes"
	"errors"
	"flag"
	"fmt"
	"net"
	"net/url"
	"os"
	"sort"
	"sync"
	"sync/atomic"
	"time"
)

var crlfcrlf = []byte("\r\n\r\n")
var clPrefix = []byte("Content-Length: ")

func contentLength(head []byte) int {
	k := bytes.Index(head, clPrefix)
	if k < 0 {
		return 0
	}
	v := 0
	for i := k + len(clPrefix); i < len(head); i++ {
		c := head[i]
		if c < '0' || c > '9' {
			break
		}
		v = v*10 + int(c-'0')
	}
	return v
}

// oneRequest отправляет один запрос и читает ровно один ответ.
func oneRequest(conn net.Conn, buf, req []byte) (int, error) {
	if _, err := conn.Write(req); err != nil {
		return 0, err
	}
	used := 0
	for {
		n, err := conn.Read(buf[used:])
		if err != nil {
			return 0, err
		}
		used += n
		idx := bytes.Index(buf[:used], crlfcrlf)
		if idx >= 0 {
			cl := contentLength(buf[:idx])
			if used >= idx+4+cl {
				return used, nil
			}
		}
		if used >= len(buf) {
			return 0, errors.New("response too big")
		}
	}
}

func main() {
	rawURL := flag.String("url", "http://127.0.0.1:8080/ping", "URL для нагрузочного теста")
	conns := flag.Int("c", 64, "число параллельных соединений")
	msgs := flag.Int("n", 200, "запросов на соединение")
	flag.Parse()

	if *conns < 1 || *msgs < 1 {
		fmt.Println("conns=0\nmsgs=0\nerrors=1\nok=0")
		os.Exit(1)
	}
	u, err := url.Parse(*rawURL)
	if err != nil || u.Host == "" {
		fmt.Println("errors=1\nok=0")
		os.Exit(1)
	}
	host := u.Hostname()
	port := u.Port()
	if port == "" {
		port = "80"
	}
	addr := net.JoinHostPort(host, port)
	path := u.RequestURI()
	req := []byte("GET " + path + " HTTP/1.1\r\nHost: " + u.Host +
		"\r\nUser-Agent: loadgen-raw/1\r\n\r\n")

	lat := make([][]int64, *conns)
	var connected, ready int32
	var startNs int64
	var errorsCount, total int64

	var wg sync.WaitGroup
	for i := 0; i < *conns; i++ {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			row := make([]int64, 0, *msgs)
			lat[idx] = row
			conn, derr := net.Dial("tcp", addr)
			if derr != nil {
				atomic.AddInt64(&errorsCount, 1)
				atomic.AddInt32(&connected, 1)
				return
			}
			defer conn.Close()
			if tc, ok := conn.(*net.TCPConn); ok {
				_ = tc.SetNoDelay(true)
			}
			buf := make([]byte, 8192)
			if _, werr := oneRequest(conn, buf, req); werr != nil {
				atomic.AddInt64(&errorsCount, 1)
				atomic.AddInt32(&connected, 1)
				return
			}
			if atomic.AddInt32(&connected, 1) == int32(*conns) {
				atomic.StoreInt64(&startNs, time.Now().UnixNano())
				atomic.StoreInt32(&ready, 1)
			}
			deadline := time.Now().Add(30 * time.Second)
			for atomic.LoadInt32(&ready) == 0 {
				if time.Now().After(deadline) {
					atomic.AddInt64(&errorsCount, 1)
					return
				}
				time.Sleep(time.Millisecond)
			}
			for k := 0; k < *msgs; k++ {
				t0 := time.Now()
				if _, werr := oneRequest(conn, buf, req); werr != nil {
					atomic.AddInt64(&errorsCount, 1)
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
	var p50, p99, mx int64
	if len(all) > 0 {
		p50 = all[len(all)/2]
		p99 = all[int(float64(len(all))*0.99)]
		mx = all[len(all)-1]
	}
	errCount := atomic.LoadInt64(&errorsCount)
	ok := 1
	if errCount != 0 || total == 0 {
		ok = 0
	}

	fmt.Printf("conns=%d\n", *conns)
	fmt.Printf("msgs=%d\n", total)
	fmt.Printf("path=%s\n", *rawURL)
	fmt.Printf("errors=%d\n", errCount)
	fmt.Printf("elapsed_us=%d\n", elapsedNs/1000)
	fmt.Printf("qps=%.2f\n", qps)
	fmt.Printf("p50_us=%d\n", p50)
	fmt.Printf("p99_us=%d\n", p99)
	fmt.Printf("max_us=%d\n", mx)
	fmt.Printf("ok=%d\n", ok)
	if ok == 0 {
		os.Exit(1)
	}
}
