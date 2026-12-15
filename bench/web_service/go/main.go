// Веб-сервис на Go для сравнения производительности с Convulsions.
// Эндпоинты идентичны bench/web_service/convulsions/web_service.conv:
//
//	GET /ping -> 200 text/plain "pong"
//	GET /json -> 200 application/json {"message":"pong"}
package main

import (
	"fmt"
	"net/http"
	"os"
)

func main() {
	port := os.Getenv("BENCH_PORT")
	if port == "" {
		port = "8080"
	}

	mux := http.NewServeMux()
	mux.HandleFunc("/ping", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/plain")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("pong"))
	})
	mux.HandleFunc("/json", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(`{"message":"pong"}`))
	})

	addr := "127.0.0.1:" + port
	fmt.Printf("ready=1 %s\n", addr)
	if err := http.ListenAndServe(addr, mux); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
