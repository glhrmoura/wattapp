package main

import (
	"bufio"
	"encoding/json"
	"os"
	"sync"
)

func runBridge(dbPath string) {
	var mu sync.Mutex
	b, err := openBridge(dbPath, func(e outEvent) {
		data, err := json.Marshal(e)
		if err != nil {
			return
		}
		mu.Lock()
		defer mu.Unlock()
		os.Stdout.Write(append(data, '\n'))
	})
	if err != nil {
		os.Exit(1)
	}
	go readCommands(b)
	if err := b.start(); err != nil {
		os.Exit(1)
	}
	select {}
}

func readCommands(b *bridge) {
	scanner := bufio.NewScanner(os.Stdin)
	scanner.Buffer(make([]byte, 1024*1024), 16*1024*1024)
	for scanner.Scan() {
		var cmd command
		if err := json.Unmarshal(scanner.Bytes(), &cmd); err != nil {
			continue
		}
		b.dispatch(cmd)
	}
	b.client.Disconnect()
	os.Exit(0)
}
