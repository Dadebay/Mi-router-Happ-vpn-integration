//go:build !windows

package main

import "fmt"

// The app is Windows-only; this lets `go test` run the parsers on the Mac that builds it.
func main() { fmt.Println("Happ VPN for Windows: build with GOOS=windows") }
